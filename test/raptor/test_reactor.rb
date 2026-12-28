# frozen_string_literal: true

require "test_helper"

require "raptor/reactor"

module Raptor
  class TestReactor < TestCase
    def test_http1_connection_reset
      reactor, reactor_thread, reader, socket = build_running_http1_reactor(nil)
      socket.define_singleton_method(:read_nonblock) { |*| raise Errno::ECONNRESET }

      reactor.add(id: 1, socket: socket, remote_addr: "127.0.0.1", url_scheme: "http")

      assert_predicate socket, :closed?
      assert_nil reactor.socket_for(1)
    ensure
      reactor&.shutdown
      with_timeout(1) { reactor_thread&.join }
      reader&.close
      socket&.close
    end

    def test_http1_detached_body_writes
      callbacks = Queue.new
      reactor, reactor_thread, reader, socket = build_running_http1_reactor(callbacks)
      body = DetachedBody.new
      9.times { body.try_write("x") }
      body.close(trailers: { "x-status" => "complete" })

      assert reactor.attach_http1_body(socket, 1, body, http1_state, proc {})
      response = with_timeout(1) { reader.read }

      assert_equal(("1\r\nx\r\n" * 9) + "0\r\nx-status: complete\r\n\r\n", response)
      assert_predicate body, :closed?
    ensure
      reactor&.shutdown
      with_timeout(1) { reactor_thread&.join }
      reader&.close
      socket&.close
    end

    def test_http1_detached_body_cancellation
      callbacks = Queue.new
      reactor, reactor_thread, reader, socket = build_running_http1_reactor(callbacks)
      reason = nil
      body = DetachedBody.new
      body.on_close { |closed| reason = closed }

      assert reactor.attach_http1_body(socket, 1, body, http1_state, proc {})
      reader.close
      with_timeout(1) { callbacks.pop.call }

      assert_equal :connection_closed, reason
      assert_predicate body, :closed?
    ensure
      reactor&.shutdown
      with_timeout(1) { reactor_thread&.join }
      reader&.close
      socket&.close
    end

    def test_http1_detached_body_open_failure_closes_connection_on_reactor_thread
      callbacks = Queue.new
      reactor, reactor_thread, reader, socket = build_running_http1_reactor(callbacks)
      closed_by = Queue.new
      socket.define_singleton_method(:close) do
        closed_by << Thread.current
        super()
      end
      body = DetachedBody.new
      body.on_open { raise ArgumentError }

      assert_raises(ArgumentError) do
        with_timeout(1) { reactor.attach_http1_body(socket, 1, body, http1_state, proc {}) }
      end

      assert_same reactor_thread, with_timeout(1) { closed_by.pop }
      assert_predicate body, :closed?
    ensure
      reactor&.shutdown
      with_timeout(1) { reactor_thread&.join }
      reader&.close
      socket&.close
    end

    def test_http1_detached_body_shutdown
      callbacks = Queue.new
      reactor, reactor_thread, reader, socket = build_running_http1_reactor(callbacks)
      reason = nil
      body = DetachedBody.new
      body.on_close { |closed| reason = closed }

      assert reactor.attach_http1_body(socket, 1, body, http1_state, proc {})
      with_timeout(1) { reactor.drain_detached_bodies(Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.01) }
      with_timeout(1) { callbacks.pop.call }

      assert_equal :shutdown, reason
      assert_predicate body, :closed?
    ensure
      reactor&.shutdown
      with_timeout(1) { reactor_thread&.join }
      reader&.close
      socket&.close
    end

    def test_http2_initial_timeout
      reactor, socket, writer, = build_http2_reactor
      reactor.instance_variable_get(:@socket_to_state)[socket][:http2_preface_received] = false
      before = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      reactor.send(:register, socket)
      client = reactor.instance_variable_get(:@id_to_timeout)[1]

      after = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_includes before + 30..after + 30, client.timeout_at

      reactor.send(:handle_timeout, client, client.timeout_at)

      assert_empty writer.frames
      assert_predicate socket, :closed?
    end

    def test_http2_keepalive
      reactor, socket, writer, flow_control = build_http2_reactor
      before = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      reactor.send(:register, socket)
      client = reactor.instance_variable_get(:@id_to_timeout).delete(1)
      reactor.instance_variable_get(:@timeouts).delete!(client)

      after = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_includes before + 10..after + 10, client.timeout_at

      ping_at = client.timeout_at
      reactor.send(:handle_timeout, client, ping_at)

      assert_equal ["ping"], writer.frames

      client = reactor.instance_variable_get(:@id_to_timeout).delete(1)
      reactor.instance_variable_get(:@timeouts).delete!(client)

      assert_equal ping_at + 5, client.timeout_at

      reactor.send(:handle_timeout, client, client.timeout_at)

      assert_predicate socket, :closed?
      assert_predicate flow_control, :closed?
    end

    def test_http2_keepalive_acknowledgement
      reactor, = build_http2_reactor
      keepalive = reactor.instance_variable_get(:@id_to_http2_keepalive)[1]
      keepalive[:deadline] = 105.0

      reactor.acknowledge_http2_ping(1, ["different"])

      assert_equal 105.0, keepalive[:deadline]

      reactor.acknowledge_http2_ping(1, ["payload"])

      refute_includes keepalive, :deadline
    end

    def test_http2_response_writes
      reader, socket = Socket.pair(:UNIX, :STREAM)
      write_thread = nil
      scheduler = :unset
      socket.define_singleton_method(:write_nonblock) do |*arguments|
        write_thread = Thread.current
        scheduler = Fiber.scheduler
        super(*arguments)
      end
      reactor = build_reactor
      writer = Http2::Writer.new(write_timeout: 5)
      flow_control = Http2::FlowControl.new
      reactor.attach_http2(
        id: 1,
        socket: socket,
        state: { id: 1, protocol: :http2, http2_preface_received: true },
        writer: writer,
        flow_control: flow_control,
        ping_frame: "ping",
        ping_payload: "payload"
      )

      writer.write_frames(socket, ["hello"])
      reactor_thread = reactor.run
      writer.write_frames(socket, [" world"])
      reactor.close_connection(1)

      assert_equal "hello world", with_timeout(1) { reader.read(11) }
      assert_nil with_timeout(1) { reader.read(1) }
      assert_same reactor_thread, write_thread
      assert_nil scheduler
    ensure
      reactor&.shutdown
      with_timeout(1) { reactor_thread&.join }
      reader&.close
      socket&.close
    end

    def test_http2_partial_response_writes
      reactor, reactor_thread, reader, socket = build_running_http2_reactor(nil)
      writer = reactor.writer_for(1)
      attempts = 0
      socket.define_singleton_method(:write_nonblock) do |data|
        attempts += 1
        case attempts
        when 1
          super(data.byteslice(0, 3))
        when 2
          raise IO::EAGAINWaitReadable
        when 3
          read_nonblock(1)
          super(data.byteslice(0, 2))
        when 4
          raise IO::EAGAINWaitWritable
        else
          super(data)
        end
      end

      writer.write_frames(socket, ["response"])

      assert_equal "res", with_timeout(1) { reader.read(3) }
      refute reader.wait_readable(0.05)
      reader.write("x")
      reactor.close_connection(1)

      assert_equal "ponse", with_timeout(1) { reader.read }
    ensure
      reactor&.shutdown
      with_timeout(1) { reactor_thread&.join }
      reader&.close
      socket&.close
    end

    def test_http2_detached_body_writes
      callbacks = Queue.new
      reactor, reactor_thread, reader, socket = build_running_http2_reactor(callbacks)
      body = DetachedBody.new
      9.times { body.try_write("x") }
      body.close

      assert reactor.attach_http2_body(1, 3, body, proc {})
      parser = Http2Parser.new
      expected = (parser.build_frame(:data, 0, 3, "x") * 9) +
        parser.build_frame(:data, Http2::FLAG_END_STREAM, 3, nil)

      assert_equal expected, with_timeout(1) { reader.read(expected.bytesize) }
      wait_until { body.closed? }
    ensure
      reactor&.shutdown
      with_timeout(1) { reactor_thread&.join }
      reader&.close
      socket&.close
    end

    def test_http2_detached_body_cancellation
      callbacks = Queue.new
      reactor, reactor_thread, reader, socket = build_running_http2_reactor(callbacks)
      reason = nil
      body = DetachedBody.new
      body.on_close { |closed| reason = closed }

      assert reactor.attach_http2_body(1, 3, body, proc {})
      reactor.cancel_http2_body(1, 3)
      with_timeout(1) { callbacks.pop.call }

      assert_equal :cancelled, reason
      assert_predicate body, :closed?
    ensure
      reactor&.shutdown
      with_timeout(1) { reactor_thread&.join }
      reader&.close
      socket&.close
    end

    def test_http2_detached_body_shutdown_after_deadline
      callbacks = Queue.new
      reactor, reactor_thread, reader, socket = build_running_http2_reactor(callbacks)
      reason = nil
      body = DetachedBody.new
      body.on_close { |closed| reason = closed }
      input = Tempfile.new("raptor-body")
      path = input.path

      assert reactor.attach_http2_body(1, 3, body, proc {}, input: input)
      refute_predicate input, :closed?
      with_timeout(1) { reactor.drain_detached_bodies(Process.clock_gettime(Process::CLOCK_MONOTONIC)) }

      assert_predicate input, :closed?
      refute File.exist?(path)
      with_timeout(1) { callbacks.pop.call }

      assert_equal :shutdown, reason
      assert_predicate body, :closed?
    ensure
      input&.close!
      reactor&.shutdown
      with_timeout(1) { reactor_thread&.join }
      reader&.close
      socket&.close
    end

    def test_http2_stream_dispatch_during_drain
      frames = []
      writer = Object.new
      writer.define_singleton_method(:write_frames) { |_socket, outgoing| frames.concat(outgoing) }
      reactor = Reactor.allocate
      reactor.instance_variable_set(:@id_to_socket, { 1 => Object.new })
      reactor.instance_variable_set(:@id_to_writer, { 1 => writer })
      reactor.instance_variable_set(:@id_to_flow_control, { 1 => Object.new })
      reactor.instance_variable_set(:@id_to_http2_last_stream, {})
      reactor.instance_variable_set(:@id_to_http2_drain_stream, {})

      assert reactor.dispatch_http2_stream(1, 3)
      reactor.drain_http2 { |stream_id| "goaway-#{stream_id}" }

      assert_equal ["goaway-3"], frames
      assert reactor.dispatch_http2_stream(1, 3)
      refute reactor.dispatch_http2_stream(1, 5)
    end

    def test_http2_drain_tolerates_connections_attaching_meanwhile
      frames = []
      writer = Object.new
      writer.define_singleton_method(:write_frames) { |_socket, outgoing| frames.concat(outgoing) }
      flow_controls = { 1 => Object.new }
      reactor = Reactor.allocate
      reactor.instance_variable_set(:@id_to_socket, { 1 => Object.new })
      reactor.instance_variable_set(:@id_to_writer, { 1 => writer })
      reactor.instance_variable_set(:@id_to_flow_control, flow_controls)
      reactor.instance_variable_set(:@id_to_http2_last_stream, {})
      reactor.instance_variable_set(:@id_to_http2_drain_stream, {})

      reactor.drain_http2 do |stream_id|
        flow_controls[2] = Object.new
        "goaway-#{stream_id}"
      end

      assert_equal ["goaway-0"], frames
    end

    private

    def build_reactor(thread_pool = nil)
      Reactor.new(
        nil,
        nil,
        nil,
        thread_pool,
        connection_options: { first_data_timeout: 30, chunk_data_timeout: 10, write_timeout: 5 },
        http1_options: { persistent_data_timeout: 65 },
        http2_options: { keepalive_interval: 10, keepalive_timeout: 5 }
      )
    end

    def build_running_http1_reactor(thread_pool)
      reader, socket = Socket.pair(:UNIX, :STREAM)
      reactor = build_reactor(thread_pool)
      [reactor, reactor.run, reader, socket]
    end

    def http1_state
      {
        chunked: true,
        keep_alive: false,
        request_count: 1,
        remote_addr: "127.0.0.1",
        url_scheme: "http"
      }
    end

    def build_running_http2_reactor(thread_pool)
      reader, socket = Socket.pair(:UNIX, :STREAM)
      reactor = build_reactor(thread_pool)
      reactor.attach_http2(
        id: 1,
        socket: socket,
        state: { id: 1, protocol: :http2, http2_preface_received: true },
        writer: Http2::Writer.new(write_timeout: 5),
        flow_control: Http2::FlowControl.new,
        ping_frame: "ping",
        ping_payload: "payload"
      )
      [reactor, reactor.run, reader, socket]
    end

    def build_http2_reactor
      reactor = build_reactor
      reactor.define_singleton_method(:wait_for_io) { |_socket, _events| }

      socket = Object.new
      socket.define_singleton_method(:close) { @closed = true }
      socket.define_singleton_method(:closed?) { @closed || false }

      writer = Object.new
      writer.define_singleton_method(:frames) { @frames ||= [] }
      writer.define_singleton_method(:attach) { |_reactor, _id| }
      writer.define_singleton_method(:write_frames) { |_socket, frames| self.frames.concat(frames) }

      flow_control = Object.new
      flow_control.define_singleton_method(:close) { @closed = true }
      flow_control.define_singleton_method(:closed?) { @closed || false }

      reactor.attach_http2(
        id: 1,
        socket: socket,
        state: { id: 1, protocol: :http2, http2_preface_received: true },
        writer: writer,
        flow_control: flow_control,
        ping_frame: "ping",
        ping_payload: "payload"
      )

      [reactor, socket, writer, flow_control]
    end
  end
end
