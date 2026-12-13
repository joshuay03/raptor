# frozen_string_literal: true

require "test_helper"

require "digest"
require "openssl"

require "http/2"

module Raptor
  class TestIntegrationHttp2 < IntegrationTestCase
    parallelize_me!

    def setup
      super
      generate_test_certs
      @options[:binds] = ["ssl://127.0.0.1:0?cert=#{@cert_path}&key=#{@key_path}"]
    end

    def teardown
      @cert_file&.unlink
      @key_file&.unlink
      super
    end

    def test_basic_http2_get_request
      with_http2_server do |port|
        responses = http2_get(port, "/")

        assert_equal 1, responses.size
        assert_equal "200", responses[0][:status]
        assert_equal "Hello, World!", responses[0][:body]
        assert_in_delta Time.now.to_i, Time.httpdate(responses[0][:headers]["date"]).to_i, 5
      end
    end

    def test_array_responses_across_frame_boundaries
      bodies = { "/empty" => "", "/small" => "abcde", "/frame" => "a" * 16_384, "/large" => "b" * 16_385 }
      @options[:app] = proc { |env| [200, {}, [bodies.fetch(env[Rack::PATH_INFO])]] }

      with_http2_server do |port|
        bodies.each do |path, body|
          responses = http2_get(port, path)

          assert_equal 1, responses.size
          assert_equal "200", responses.first[:status]
          assert_equal body, responses.first[:body]
        end
      end
    end

    def test_reset_content_has_zero_length_and_no_data
      @options[:app] = proc { |_env| [205, { "content-length" => "5" }, ["hello"]] }

      with_http2_server do |port|
        response = http2_get(port, "/").first

        assert_equal "205", response[:status]
        assert_equal "0", response[:headers]["content-length"]
        assert_equal "", response[:body]
      end
    end

    def test_protocol_switching_is_rejected
      @options[:on_error] = proc { |_env, _error| }
      @options[:app] = proc { |_env| [101, {}, []] }

      with_http2_server do |port|
        response = http2_get(port, "/").first

        assert_equal "500", response[:status]
      end
    end

    def test_preserves_application_date_header
      date = "Wed, 02 Dec 2026 01:02:03 GMT"
      @options[:app] = proc { |_env| [200, { "date" => date }, ["hello"]] }

      with_http2_server do |port|
        response = http2_get(port, "/").first

        assert_equal date, response[:headers]["date"]
      end
    end

    def test_cleartext_http2_get_request
      @options[:binds] = ["h2c://127.0.0.1:0"]

      with_http2_server do |port|
        responses = http2_get(port, "/", ssl: false)

        assert_equal 1, responses.size
        assert_equal "200", responses[0][:status]
        assert_equal "Hello, World!", responses[0][:body]
      end
    end

    def test_server_port_is_independent_of_request_authority
      @options[:app] = proc do |env|
        [200, {}, ["#{env[Rack::SERVER_PORT]}|#{Rack::Request.new(env).url}"]]
      end

      with_http2_server do |port|
        ["example.com", "example.com:1234"].each do |authority|
          response = http2_request(port, "GET", "/", headers: { ":authority" => authority }).first

          assert_equal "200", response[:status]
          assert_equal "#{port}|https://#{authority}/", response[:body]
        end
      end
    end

    def test_slow_ssl_handshake_does_not_block_other_connections
      with_http2_server do |port|
        slow_client = TCPSocket.new("127.0.0.1", port)

        responses = Timeout.timeout(10) { http2_get(port, "/") }

        assert_equal 1, responses.size
        assert_equal "200", responses[0][:status]
      ensure
        slow_client&.close
      end
    end

    def test_hyphenated_headers_win_over_underscore_aliases
      @options[:app] = proc { |env| [200, {}, [env["HTTP_X_AUTH_TOKEN"]]] }
      with_http2_server do |port|
        headers = { "x_auth_token" => "untrusted", "x-auth-token" => "trusted" }
        [headers, headers.to_a.reverse.to_h].each do |fields|
          response = http2_request(port, "GET", "/", headers: fields).first

          assert_equal "200", response[:status]
          assert_equal "trusted", response[:body]
        end
      end
    end

    def test_request_method
      with_http2_server("request_method.ru") do |port|
        responses = http2_request(port, "POST", "/", body: "data")

        assert_equal 1, responses.size
        assert_equal "200", responses[0][:status]
        assert_equal "POST", responses[0][:body]
      end
    end

    def test_path_info
      with_http2_server("path_info.ru") do |port|
        responses = http2_get(port, "/foo/bar")

        assert_equal 1, responses.size
        assert_equal "200", responses[0][:status]
        assert_equal "/foo/bar", responses[0][:body]
      end
    end

    def test_query_string
      with_http2_server("query_string.ru") do |port|
        responses = http2_get(port, "/?foo=bar&baz=qux")

        assert_equal 1, responses.size
        assert_equal "200", responses[0][:status]
        assert_equal "foo=bar&baz=qux", responses[0][:body]
      end
    end

    def test_version_header_is_independent_of_server_protocol
      with_http2_server("http_version.ru") do |port|
        [{ "version" => "8.1.1" }, {}].each do |headers|
          response = http2_request(port, "GET", "/", headers: headers).first

          assert_equal "200", response[:status]
          assert_equal "HTTP/2|#{headers.fetch("version", "absent")}", response[:body]
        end
      end
    end

    def test_rack_input_with_post_body
      with_http2_server("rack_input.ru") do |port|
        responses = http2_request(port, "POST", "/", body: "request body content")

        assert_equal 1, responses.size
        assert_equal "200", responses[0][:status]
        assert_equal "request body content", responses[0][:body]
      end
    end

    def test_max_body_size_rejects_uploads_without_closing_the_connection
      @options[:connection] = @options[:connection].merge(max_body_size: 5)
      @options[:error_response] = proc { [599, {}, ["replacement"]] }

      with_http2_server("rack_input.ru") do |port|
        socket = connect_http2(port)
        conn = HTTP2::Client.new
        conn.on(:frame) { |bytes| socket.write(bytes) }

        [
          ["abcde", true, "200"],
          ["abcdef", false, "413"],
          ["abcdef", true, "413"],
          ["xyz", true, "200"]
        ].each do |body, end_stream, status|
          stream = conn.new_stream
          response = { body: +"" }
          stream.on(:headers) { |headers| response[:status] = headers.to_h[":status"] }
          stream.on(:data) { |chunk| response[:body] << chunk }
          stream.on(:close) { response[:closed] = true }
          stream.headers({
            ":method" => "POST",
            ":path" => "/",
            ":scheme" => "https",
            ":authority" => "localhost"
          }, end_stream: false)
          stream.data(body.byteslice(0, 3), end_stream: false)
          stream.data(body.byteslice(3..), end_stream: end_stream)

          Timeout.timeout(5) { conn << socket.readpartial(65_536) until response[:status] }

          assert_equal status, response[:status]

          stream.data("", end_stream: true) unless end_stream
          Timeout.timeout(5) { conn << socket.readpartial(65_536) until response[:closed] }

          assert_equal status == "200" ? body : "", response[:body]
        end
      ensure
        socket&.close
      end
    end

    def test_uploads_spool_and_rewind_with_data_or_trailing_headers
      @options[:connection] = @options[:connection].merge(body_spool_threshold: 65_536)
      @options[:app] = proc do |env|
        input = env[Rack::RACK_INPUT]
        value = input.read
        input.rewind
        [200, {}, ["#{input.class}|#{value.bytesize}|#{input.read == value}|#{Digest::SHA256.hexdigest(value)}|#{env['CONTENT_LENGTH']}"]]
      end

      with_http2_server do |port|
        socket = nil
        [65_535, 65_536, 65_537, 524_288].each do |size|
          body = ("0123456789abcdefghijklmnopqrstuvwxyz" * (size / 36 + 1)).byteslice(0, size)
          [false, true].each do |trailers|
            socket = connect_http2(port)
            conn = HTTP2::Client.new
            conn.on(:frame) { |bytes| socket.write(bytes) }
            stream = conn.new_stream
            response = +""
            closed = false
            stream.on(:data) { |bytes| response << bytes }
            stream.on(:close) { closed = true }
            stream.headers({ ":method" => "POST", ":path" => "/", ":scheme" => "https", ":authority" => "localhost" }, end_stream: false)
            stream.data(body, end_stream: !trailers)
            if trailers
              Timeout.timeout(5) { conn << socket.readpartial(65_536) until stream.buffered_amount.zero? && conn.buffered_amount.zero? }
              stream.headers({ "checksum" => "ignored" }, end_stream: true)
            end
            Timeout.timeout(5) { conn << socket.readpartial(65_536) until closed }
            expected_class = size > 65_536 ? "Tempfile" : "StringIO"

            assert_equal "#{expected_class}|#{size}|true|#{Digest::SHA256.hexdigest(body)}|#{size}", response
            socket.close
          end
        end
      ensure
        socket&.close
      end
    end

    def test_detached_response_can_read_spooled_input_after_the_application_returns
      @options[:threads] = 1
      @options[:max_threads] = 1
      @options[:connection] = @options[:connection].merge(body_spool_threshold: 4096)
      release = Queue.new
      @options[:app] = proc do |env|
        if env[Rack::PATH_INFO] == "/release"
          release << true
          [200, {}, ["released"]]
        else
          input = env[Rack::RACK_INPUT]
          body = DetachedBody.new
          body.on_open do |stream|
            Thread.new do
              release.pop
              begin
                stream.try_write(input.read)
              rescue IOError => error
                stream.try_write(error.message)
              ensure
                stream.close
              end
            end
          end
          [200, {}, body]
        end
      end

      with_http2_server do |port|
        socket = connect_http2(port)
        conn = HTTP2::Client.new
        conn.on(:frame) { |bytes| socket.write(bytes) }
        upload = conn.new_stream
        response = +""
        started = false
        closed = false
        upload.on(:headers) { started = true }
        upload.on(:data) { |bytes| response << bytes }
        upload.on(:close) { closed = true }
        upload.headers({ ":method" => "POST", ":path" => "/", ":scheme" => "https", ":authority" => "localhost" }, end_stream: false)
        bytes = "request body" * 1024
        upload.data(bytes.dup)
        Timeout.timeout(5) { conn << socket.readpartial(65_536) until started }

        following = conn.new_stream
        following.headers({ ":method" => "GET", ":path" => "/release", ":scheme" => "https", ":authority" => "localhost" }, end_stream: true)
        Timeout.timeout(5) { conn << socket.readpartial(65_536) until closed }

        assert_equal bytes, response
      ensure
        socket&.close
      end
    end

    def test_reset_removes_unfinished_spooled_upload_and_keeps_connection_usable
      @options[:connection] = @options[:connection].merge(body_spool_threshold: 4096)
      marker = "raptor-h2-upload-#{Process.pid}-#{object_id}"

      with_http2_server("rack_input.ru") do |port|
        socket = connect_http2(port)
        conn = HTTP2::Client.new
        conn.on(:frame) { |bytes| socket.write(bytes) }
        stream = conn.new_stream
        stream.headers({ ":method" => "POST", ":path" => "/", ":scheme" => "https", ":authority" => "localhost" }, end_stream: false)
        stream.data(marker + "x" * 131_072, end_stream: false)
        path = wait_until do
          conn << socket.readpartial(65_536) if socket.wait_readable(0.05)
          Dir.glob(File.join(Dir.tmpdir, "raptor-body*")).find do |candidate|
            File.open(candidate, "rb") { |file| file.read(marker.bytesize) == marker } rescue false
          end
        end

        assert_operator File.size(path), :>=, 4096
        stream.cancel
        wait_until { !File.exist?(path) }
        refute File.exist?(path)

        following = conn.new_stream
        response = +""
        closed = false
        following.on(:data) { |bytes| response << bytes }
        following.on(:close) { closed = true }
        following.headers({ ":method" => "POST", ":path" => "/", ":scheme" => "https", ":authority" => "localhost" }, end_stream: false)
        following.data("after reset")
        Timeout.timeout(5) { conn << socket.readpartial(65_536) until closed }

        assert_equal "after reset", response
      ensure
        socket&.close
      end
    end

    def test_response_headers
      with_http2_server do |port|
        responses = http2_get(port, "/")

        assert_equal 1, responses.size
        assert_equal "text/plain", responses[0][:headers]["content-type"]
      end
    end

    def test_detached_response
      with_http2_server("detached_body.ru") do |port|
        responses = http2_get(port, "/")

        assert_equal 1, responses.size
        assert_equal "200", responses[0][:status]
        assert_equal "first second", responses[0][:body]
        assert_equal "complete", responses[0][:headers]["x-stream-status"]
      end
    end

    def test_error_response_customizes_response_and_preserves_on_error
      reader, writer = IO.pipe
      @options[:on_error] = proc { |env, error| writer.puts "#{env[Rack::PATH_INFO]} #{error.message}" }
      @options[:error_response] = proc do |env, error, status|
        [503, { "content-type" => "text/plain" }, ["#{env[Rack::PATH_INFO]} #{status} #{error.message}"]]
      end
      with_http2_server("error_500.ru") do |port|
        response = http2_get(port, "/").first

        assert_equal "503", response[:status]
        assert_equal "text/plain", response[:headers]["content-type"]
        assert_equal "/ 500 something went wrong", response[:body]
        assert_equal "/ something went wrong\n", Timeout.timeout(5) { reader.gets }
        assert_equal "", http2_request(port, "HEAD", "/").first[:body]
      end
    ensure
      reader&.close
      writer&.close
    end

    def test_error_response_failure_or_nil_retains_default_response
      @options[:on_error] = proc {}
      @options[:error_response] = proc do |env, _error, _status|
        case env[Rack::PATH_INFO]
        when "/raises" then raise "fallback failed"
        when "/invalid" then [500, nil, []]
        when "/stream"
          body = proc do |stream|
            stream.write("partial")
            raise "fallback stream failed"
          end
          [503, {}, body]
        end
      end
      with_http2_server("error_500.ru") do |port|
        ["/nil", "/raises", "/invalid"].each do |path|
          response = http2_get(port, path).first

          assert_equal "500", response[:status]
          assert_equal "", response[:body]
        end

        responses = http2_get(port, "/stream")
        assert_equal 1, responses.length
        assert_equal "503", responses.first[:status]
        assert_equal "partial", responses.first[:body]
      end
    end

    def test_body_failure_closes_before_response_finished
      reader, writer = IO.pipe
      body = Object.new
      body.define_singleton_method(:each) do |&block|
        block.call("partial response")
        raise "stream failed"
      end
      body.define_singleton_method(:close) { writer.puts "closed" }
      @options[:on_error] = proc {}
      @options[:error_response] = proc { [599, {}, ["replacement"]] }
      @options[:app] = proc do |env|
        env[Rack::RACK_RESPONSE_FINISHED] << proc { |_env, _status, _headers, error| writer.puts "finished #{error.message}" }
        [200, {}, body]
      end
      with_http2_server do |port|
        writer.close
        response = http2_get(port, "/").first

        assert_equal "200", response[:status]
        assert_equal "partial response", response[:body]
        assert_equal "closed\n", Timeout.timeout(5) { reader.gets }
        assert_equal "finished stream failed\n", Timeout.timeout(5) { reader.gets }
        refute reader.wait_readable(0)
      end
    ensure
      reader&.close
      writer&.close unless writer&.closed?
    end

    def test_concurrent_streams
      with_http2_server do |port|
        responses = http2_concurrent_gets(port, ["/", "/", "/"])

        assert_equal 3, responses.size
        responses.each do |response|
          assert_equal "200", response[:status]
          assert_equal "Hello, World!", response[:body]
        end
      end
    end

    private

    def generate_test_certs
      key = OpenSSL::PKey::RSA.new(2048)
      cert = OpenSSL::X509::Certificate.new
      cert.version = 2
      cert.serial = 1
      cert.subject = OpenSSL::X509::Name.parse("CN=localhost")
      cert.issuer = cert.subject
      cert.public_key = key.public_key
      cert.not_before = Time.now
      cert.not_after = Time.now + 3600
      cert.sign(key, OpenSSL::Digest::SHA256.new)

      @cert_file = Tempfile.new(["cert", ".pem"])
      @cert_file.write(cert.to_pem)
      @cert_file.close
      @cert_path = @cert_file.path

      @key_file = Tempfile.new(["key", ".pem"])
      @key_file.write(key.to_pem)
      @key_file.close
      @key_path = @key_file.path
    end

    def with_http2_server(fixture = nil)
      @options[:rackup] = fixture_path(fixture) if fixture

      cluster = without_output { Cluster.new(@options) }
      server_port = cluster.instance_variable_get(:@server_port)

      cluster_pid = fork { without_output { cluster.run } }
      cluster.instance_variable_get(:@binder).close

      if @options[:binds].first.start_with?("ssl://")
        wait_for_ssl_server(server_port)
      else
        wait_for_cleartext_server(server_port)
      end

      yield server_port
    ensure
      stop_cluster(cluster_pid)
    end

    def wait_for_ssl_server(port)
      Timeout.timeout(10) do
        loop do
          tcp_socket = TCPSocket.new("127.0.0.1", port)
          ssl_context = OpenSSL::SSL::SSLContext.new
          ssl_context.verify_mode = OpenSSL::SSL::VERIFY_NONE
          ssl_socket = OpenSSL::SSL::SSLSocket.new(tcp_socket, ssl_context)
          ssl_socket.sync_close = true

          begin
            ssl_socket.connect_nonblock
          rescue IO::WaitReadable, IO::WaitWritable
            if IO.select([ssl_socket], [ssl_socket], nil, 1)
              retry
            else
              ssl_socket.close rescue nil
              sleep 0.1
              next
            end
          end

          ssl_socket.close
          break
        rescue Errno::ECONNREFUSED, Errno::ECONNRESET, OpenSSL::SSL::SSLError
          sleep 0.1
        end
      end
    end

    def wait_for_cleartext_server(port)
      Timeout.timeout(10) do
        loop do
          TCPSocket.new("127.0.0.1", port).close
          break
        rescue Errno::ECONNREFUSED
          sleep 0.1
        end
      end
    end

    def http2_get(port, path, ssl: true)
      http2_request(port, "GET", path, ssl: ssl)
    end

    def http2_request(port, method, path, body: nil, ssl: true, headers: {})
      responses = []

      socket = connect_http2(port, ssl: ssl)
      conn = HTTP2::Client.new

      conn.on(:frame) { |bytes| socket.write(bytes) }

      stream = conn.new_stream
      response = { headers: {}, body: +"" }

      stream.on(:headers) do |response_headers|
        response_headers.each do |name, value|
          if name == ":status"
            response[:status] = value
          else
            response[:headers][name] = value
          end
        end
      end

      stream.on(:data) { |chunk| response[:body] << chunk }
      stream.on(:close) { responses << response }

      request_headers = {
        ":method" => method,
        ":path" => path,
        ":scheme" => ssl ? "https" : "http",
        ":authority" => "localhost:#{port}"
      }.merge(headers)

      if body
        stream.headers(request_headers, end_stream: false)
        stream.data(body)
      else
        stream.headers(request_headers, end_stream: true)
      end

      read_http2_responses(socket, conn)

      responses
    ensure
      socket&.close rescue nil
    end

    def http2_concurrent_gets(port, paths)
      responses = []

      socket = connect_http2(port)
      conn = HTTP2::Client.new

      conn.on(:frame) { |bytes| socket.write(bytes) }

      paths.each do |path|
        stream = conn.new_stream
        response = { headers: {}, body: +"" }

        stream.on(:headers) do |response_headers|
          response_headers.each do |name, value|
            if name == ":status"
              response[:status] = value
            else
              response[:headers][name] = value
            end
          end
        end

        stream.on(:data) { |chunk| response[:body] << chunk }
        stream.on(:close) { responses << response }

        stream.headers({
          ":method" => "GET",
          ":path" => path,
          ":scheme" => "https",
          ":authority" => "localhost:#{port}"
        }, end_stream: true)
      end

      read_http2_responses(socket, conn)

      responses
    ensure
      socket&.close rescue nil
    end

    def connect_http2(port, ssl: true)
      tcp_socket = TCPSocket.new("127.0.0.1", port)
      return tcp_socket unless ssl

      ssl_context = OpenSSL::SSL::SSLContext.new
      ssl_context.verify_mode = OpenSSL::SSL::VERIFY_NONE
      ssl_context.alpn_protocols = ["h2"]

      ssl_socket = OpenSSL::SSL::SSLSocket.new(tcp_socket, ssl_context)
      ssl_socket.sync_close = true
      ssl_socket.connect
      ssl_socket
    end

    def read_http2_responses(socket, conn)
      Timeout.timeout(5) do
        loop do
          data = socket.readpartial(65_536)
          conn << data
        rescue EOFError
          break
        end
      end
    rescue Timeout::Error
      # Server keeps connection open; timeout indicates all responses received
    end
  end
end
