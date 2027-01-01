# rbs_inline: enabled
# frozen_string_literal: true

require "ipaddr"
require "socket"
require "stringio"
require "tempfile"
require "uri"

require "atomic-ruby/atomic_boolean"
require "rack"

require_relative "detached_body"
require_relative "http"
require_relative "log"
require_relative "raptor_http"
require_relative "server"
require_relative "thread_locals"

module Raptor
  # Parses HTTP/1.x requests and dispatches them to the Rack
  # application. Coordinates with the Ractor pool for parsing and
  # with the reactor for requests that need more data before they
  # can be handled.
  #
  class Http1
    BODY_BUFFER_THRESHOLD = 256 * 1024
    CHUNKED_WRITE_THRESHOLD = 512 * 1024
    FILE_CHUNK_SIZE = 64 * 1024
    READ_BUFFER_SIZE = 64 * 1024
    RESPONSE_BUFFER_CAPACITY = 4 * 1024
    MAX_KEEPALIVE_REQUESTS = 1000

    HTTP_10 = "HTTP/1.0"
    HTTP_11 = "HTTP/1.1"
    STATUS_LINE_CACHE_10 = Hash.new do |cache, status|
      reason = Rack::Utils::HTTP_STATUS_CODES[status]
      cache[status] = "#{HTTP_10} #{status} #{reason}\r\n".freeze
    end
    STATUS_LINE_CACHE_11 = Hash.new do |cache, status|
      reason = Rack::Utils::HTTP_STATUS_CODES[status]
      cache[status] = "#{HTTP_11} #{status} #{reason}\r\n".freeze
    end

    CONTINUE_RESPONSE = "HTTP/1.1 100 Continue\r\n\r\n"
    CHUNKED_TERMINATOR = "0\r\n\r\n"

    CONNECTION_CLOSE = "close"
    CONNECTION_KEEPALIVE = "keep-alive"
    EXPECT_100_CONTINUE = "100-continue"
    TRANSFER_ENCODING_CHUNKED = "chunked"

    FRAGMENT = "FRAGMENT"
    HTTP_CONNECTION = "HTTP_CONNECTION"
    HTTP_EXPECT = "HTTP_EXPECT"
    HTTP_TRANSFER_ENCODING = "HTTP_TRANSFER_ENCODING"
    HTTP_X_FORWARDED_PROTO = "HTTP_X_FORWARDED_PROTO"
    HTTP_X_FORWARDED_SCHEME = "HTTP_X_FORWARDED_SCHEME"
    HTTP_X_FORWARDED_SSL = "HTTP_X_FORWARDED_SSL"
    RACK_HEADER_PREFIX = "rack."
    RACK_HIJACKED = "rack.hijacked"
    RACK_HIJACK_IO = "rack.hijack_io"

    # Validates a request's version, authority and target before dispatch,
    # populating the Rack path and authority from an absolute-form target.
    #
    # @param env [Hash] the Rack environment after header parsing
    # @return [Symbol, nil] the rejection reason, or nil for a valid request
    #
    # @rbs (Hash[String, untyped] env) -> Symbol?
    def self.request_error(env)
      protocol = env[Rack::SERVER_PROTOCOL]
      return :malformed unless protocol.match?(/\AHTTP\/[0-9]\.[0-9]\z/)
      return :unsupported_version unless protocol.start_with?("HTTP/1.")

      http_host = env[Rack::HTTP_HOST]
      return :malformed if protocol == HTTP_11 && (!http_host || http_host.empty?)

      if http_host && !http_host.empty?
        authority = parse_authority(http_host)
        return :malformed unless authority

        host = authority.first
      end

      target = env[Http::REQUEST_URI]
      return :malformed if env[FRAGMENT] || target.match?(/%(?![0-9a-f]{2})/i)

      method = env[Rack::REQUEST_METHOD]
      if method == "CONNECT"
        authority = parse_authority(target)
        return :malformed unless authority && authority[1] && authority[1].match?(/\A[0-9]+\z/)
        return :malformed unless authority[1].to_i.between?(1, 65_535)

        path = target
      elsif target == "*"
        return :malformed unless method == "OPTIONS"

        path = target
      else
        uri = URI.split(target.start_with?("/") ? "http://localhost#{target}" : target)
        scheme, userinfo, target_host, target_port, _, path, _, query, fragment = uri
        return :malformed unless scheme && ["http", "https"].include?(scheme.downcase) && !userinfo && !fragment

        unless target.start_with?("/")
          return :malformed unless target_host && !target_host.empty?

          http_host = "#{target_host}#{target_port ? ":#{target_port}" : ""}"
          authority = parse_authority(http_host)
          return :malformed unless authority

          host = authority.first
          env[Rack::HTTP_HOST] = http_host
        end
        path = "/" if path.empty?
      end

      env[Rack::PATH_INFO] = path
      env[Rack::QUERY_STRING] = query || ""
      env[Rack::SERVER_NAME] = host if host

      nil
    rescue URI::InvalidURIError
      :malformed
    end

    # Splits and validates an HTTP authority, retaining IP-literal brackets.
    #
    # @param value [String] host with an optional port
    # @return [Array, nil] the host and optional port, or nil when invalid
    #
    # @rbs (String value) -> [String, String?]?
    def self.parse_authority(value)
      _, userinfo, host, port, _, path, _, query, fragment = URI.split("http://#{value}")
      return if userinfo || !host || host.empty? || !path.empty? || query || fragment

      if host.start_with?("[") && !host.match?(/\A\[v[0-9a-f]+\.[a-z0-9._~!$&'()*+,;=:\-]+\]\z/i)
        return unless IPAddr.new(host.byteslice(1...-1)).ipv6?
      end

      [host, port]
    rescue URI::InvalidURIError, IPAddr::InvalidAddressError
      nil
    end

    # Rejects ambiguous message framing per RFC 9112 section 6.3 and
    # transfer codings other than a single `chunked`.
    #
    # @param env [Hash] the Rack environment after header parsing
    # @return [Symbol, nil] `:malformed`, `:unsupported_encoding`, or nil
    #
    # @rbs (Hash[String, untyped] env) -> Symbol?
    def self.framing_error(env)
      transfer_encoding = env[HTTP_TRANSFER_ENCODING]
      content_length = env[Http::CONTENT_LENGTH]

      if transfer_encoding
        return :malformed if env[Rack::SERVER_PROTOCOL] == HTTP_10
        return :malformed if content_length

        encodings = transfer_encoding.downcase.split(",").map(&:strip).reject(&:empty?)
        return :malformed if encodings.last != TRANSFER_ENCODING_CHUNKED
        return :malformed if encodings.count(TRANSFER_ENCODING_CHUNKED) > 1
        return :unsupported_encoding if encodings.size > 1
      elsif content_length
        return :malformed unless content_length.match?(/\A[0-9]+\z/)
      end

      nil
    end

    # Returns any pipelined bytes following the request, or nil if none remain.
    #
    # @param buffer [String] the raw request bytes
    # @param offset [Integer] the byte offset where the request ends
    # @return [String, nil]
    #
    # @rbs (String buffer, Integer offset) -> String?
    def self.pipelined_bytes(buffer, offset)
      buffer.byteslice(offset..-1) if offset < buffer.bytesize
    end

    # Encodes one HTTP/1.1 response chunk.
    #
    # @param chunk [String] response body bytes
    # @return [String] the encoded chunk
    #
    # @rbs (String chunk) -> String
    def self.encode_chunk(chunk)
      HttpParser.chunked_encode(String.new, chunk)
    end

    # Encodes the final HTTP/1.1 response chunk and its trailers.
    #
    # @param trailers [Hash] trailing response headers
    # @return [String] the final chunk followed by the trailer section
    #
    # @rbs (Hash[String, String | Array[String]] trailers) -> String
    def self.encode_trailers(trailers)
      normalized = trailers.each_with_object({}) do |(key, value), headers|
        name = key.match?(/[A-Z]/) ? key.downcase : key
        next if name.start_with?(RACK_HEADER_PREFIX) || name == "status"

        headers[name] = value
      end
      response = +"0\r\n"
      HttpParser.format_headers(response, normalized)
      response << "\r\n"
    end

    # Advances an HTTP/1.x request parse from the state hash's buffered
    # bytes. A complete well-formed request returns with `:complete` set
    # plus `:env` and this batch's decoded `:body`, and records any bytes after it in
    # the parse data's `:pipelined`. Rejected input sets `:malformed`,
    # `:too_large`, or `:unsupported_encoding`; incomplete input returns
    # the state so the reactor can wait for more.
    #
    # @param data [Hash] the current parse state
    # @param env_template [Hash] the Rack env template to seed the request with
    # @param max_body_size [Integer, nil] byte limit for the request body, or nil for no limit
    # @return [Hash] the updated parse state, made shareable for cross-Ractor return
    #
    # @rbs (Hash[Symbol, untyped] data, Hash[String, untyped] env_template, Integer? max_body_size) -> Hash[Symbol, untyped]
    def self.parse(data, env_template, max_body_size)
      return receive_body(data, max_body_size) if data[:body_state]

      parser = HttpParser.new
      env = env_template.dup
      nread = begin
        parser.execute(env, data[:buffer], 0)
      rescue HttpParserError
        return Ractor.make_shareable(data.merge(complete: true, malformed: true))
      end
      parse_data = if data[:parse_data]
        data[:parse_data].dup
      else
        { parse_count: 0, content_length: parser.content_length }
      end
      parse_data[:parse_count] += 1

      message = if parser.finished?
        error = request_error(env) || framing_error(env)
        if error
          data.merge(env: env, body: nil, parse_data: parse_data, complete: true, error => true)
        elsif parser.has_body?
          body_buffer = data[:buffer].byteslice(nread..-1) || ""

          if max_body_size && parser.content_length > max_body_size
            data.merge(env: env, body: nil, parse_data: parse_data, complete: true, too_large: true)
          else
            body_state = parser.chunked? ? [0, 0, 0, 0, 0] : parser.content_length
            return receive_body(data.merge(buffer: body_buffer, env: env, parse_data: parse_data, body_state: body_state), max_body_size)
          end
        else
          parse_data[:pipelined] = pipelined_bytes(data[:buffer], nread)
          data.merge(env: env, body: nil, parse_data: parse_data, complete: true)
        end
      else
        data.merge(env: env, parse_data: parse_data)
      end
      Ractor.make_shareable(message)
    end

    # Returns only the decoded bytes from this batch and resumable framing state.
    #
    # @rbs (Hash[Symbol, untyped] data, Integer? max_body_size) -> Hash[Symbol, untyped]
    def self.receive_body(data, max_body_size)
      buffer = data[:buffer]
      state = data[:body_state]
      if state.is_a?(Array)
        body, status, consumed, state = HttpParser.decode_chunked(buffer, max_body_size, state)
      else
        consumed = [state, buffer.bytesize].min
        body = buffer.byteslice(0, consumed)
        state -= consumed
        status = state.zero? ? :complete : :incomplete
      end
      result = data.merge(body: body, body_state: state, buffer: buffer.byteslice(consumed..-1) || "")
      if status == :complete
        env = data[:env].dup
        env.delete(HTTP_TRANSFER_ENCODING)
        result = result.merge(env: env, complete: true, buffer: "", parse_data: data[:parse_data].merge(pipelined: pipelined_bytes(buffer, consumed)))
      elsif status != :incomplete
        result = result.merge(complete: true, status => true)
      end

      Ractor.make_shareable(result)
    end

    # @rbs @app: ^(Hash[String, untyped]) -> [Integer, Hash[String, String | Array[String]], untyped]
    # @rbs @server_port_string: String
    # @rbs @write_timeout: Integer
    # @rbs @max_body_size: Integer?
    # @rbs @body_spool_threshold: Integer?
    # @rbs @max_keepalive_requests: Integer
    # @rbs @access_log_io: IO?
    # @rbs @clean_thread_locals: bool
    # @rbs @clean_fiber_locals: bool
    # @rbs @on_error: (^(Hash[String, untyped]?, Exception) -> void)?
    # @rbs @error_response: Proc?
    # @rbs @running: AtomicBoolean
    # @rbs @env_template: Hash[String, untyped]

    # Creates a new Http1 handler.
    #
    # @param app [#call] the Rack application to dispatch complete requests to
    # @param server_port [Integer] fallback Rack SERVER_PORT for Unix sockets
    # @param connection_options [Hash] per-connection settings shared across protocols
    # @option connection_options [Integer] :write_timeout per-write socket timeout in seconds
    # @option connection_options [Integer, nil] :max_body_size maximum request body size in bytes
    # @option connection_options [Integer, nil] :body_spool_threshold spool bodies larger than this to a tempfile
    # @param http1_options [Hash] HTTP/1.1-specific settings
    # @option http1_options [Integer] :max_keepalive_requests maximum requests per HTTP/1.1 keep-alive connection
    # @param access_log_io [IO, nil] IO to write Common Log Format access entries to, or nil to disable
    # @param clean_thread_locals [Boolean] whether to clear application thread locals after each request
    # @param clean_fiber_locals [Boolean] whether to process each request in a fresh Fiber
    # @param on_error [#call, nil] callback invoked with (env, exception) when the Rack app raises
    # @param error_response [Proc, nil] callback returning a Rack response for (env, exception, suggested_status)
    # @return [void]
    #
    # @rbs (^(Hash[String, untyped]) -> [Integer, Hash[String, String | Array[String]], untyped] app, Integer server_port, ?connection_options: Hash[Symbol, untyped], ?http1_options: Hash[Symbol, untyped], ?access_log_io: IO?, ?clean_thread_locals: bool, ?clean_fiber_locals: bool, ?on_error: (^(Hash[String, untyped]?, Exception) -> void)?, ?error_response: Proc?) -> void
    def initialize(app, server_port, connection_options: {}, http1_options: {}, access_log_io: nil, clean_thread_locals: true, clean_fiber_locals: false, on_error: nil, error_response: nil)
      @app = app
      @server_port_string = server_port.to_s.freeze
      @write_timeout = connection_options[:write_timeout] || Http::WRITE_TIMEOUT
      @max_body_size = connection_options[:max_body_size]
      @body_spool_threshold = connection_options[:body_spool_threshold]
      @max_keepalive_requests = http1_options[:max_keepalive_requests] || MAX_KEEPALIVE_REQUESTS
      @access_log_io = access_log_io
      @clean_thread_locals = clean_thread_locals
      @clean_fiber_locals = clean_fiber_locals
      @on_error = on_error
      @error_response = error_response
      @running = AtomicBoolean.new(true)
      @env_template = {
        Rack::RACK_VERSION => Rack::VERSION,
        Rack::RACK_IS_HIJACK => true,
        Rack::SCRIPT_NAME => "",
        Rack::QUERY_STRING => "",
        Http::SERVER_SOFTWARE => Http::SERVER_SOFTWARE_VALUE
      }.freeze
    end

    # Returns a Ractor-safe proc that parses HTTP/1.x requests.
    #
    # @return [Proc]
    #
    # @rbs () -> ^(Hash[Symbol, untyped]) -> Hash[Symbol, untyped]
    def parser_worker
      Http.parser_worker(@env_template, @max_body_size)
    end

    # Signals eager keep-alive loops to stop processing further requests on
    # their connections. In-flight requests complete normally.
    #
    # @return [void]
    #
    # @rbs () -> void
    def shutdown
      @running.make_false
    end

    # Eagerly reads and parses the first request on a freshly accepted
    # connection on the server thread, dispatching directly to the thread pool
    # when complete. Falls back to the reactor when more data is needed.
    #
    # @param socket [TCPSocket] the freshly accepted client socket
    # @param id [Integer] unique connection identifier
    # @param reactor [Reactor] the reactor for fallback registration
    # @param thread_pool [AtomicThreadPool] thread pool for application processing
    # @param remote_addr [String] the client IP address
    # @param url_scheme [String] "http" or "https"
    # @return [void]
    #
    # @rbs (TCPSocket socket, Integer id, Reactor reactor, AtomicThreadPool thread_pool, String remote_addr, String url_scheme) -> void
    def eager_accept(socket, id, reactor, thread_pool, remote_addr, url_scheme)
      begin
        buffer = read_into_thread_buffer(socket)
      rescue EOFError, IOError, SystemCallError
        socket.close rescue nil
        return
      end

      unless buffer
        reactor.add(id: id, socket: socket, remote_addr: remote_addr, url_scheme: url_scheme)
        return
      end

      env, parse_data, nread, parser = begin
        parse_next_request(buffer)
      rescue HttpParserError
        reject_request(socket, 400)
        return
      end

      unless parser.finished?
        fallback_to_reactor(socket, id, buffer, env, parse_data, reactor, 0, remote_addr, url_scheme, persisted: false)
        return
      end

      body = extract_body(buffer, env, parse_data, parser, nread)
      case body
      when :incomplete
        fallback_to_reactor(socket, id, buffer, env, parse_data, reactor, 0, remote_addr, url_scheme, persisted: false)
        return
      when :too_large
        reject_request(socket, 413)
        return
      when :malformed
        reject_request(socket, 400)
        return
      when :unsupported_encoding
        reject_request(socket, 501)
        return
      when :unsupported_version
        reject_request(socket, 505)
        return
      end

      thread_pool << proc do
        process_client(socket, id, env, parse_data, body, reactor, thread_pool, 1, remote_addr, url_scheme)
      end
    end

    # Dispatches a parsed HTTP request to the thread pool when complete,
    # or hands it back to the reactor for more I/O when incomplete.
    #
    # @param parsed_request [Hash] the parsed request state from the ractor pool
    # @param reactor [Reactor] the reactor managing the client connection
    # @param thread_pool [AtomicThreadPool] thread pool for application processing
    # @return [void]
    #
    # @rbs (Hash[Symbol, untyped] parsed_request, Reactor reactor, AtomicThreadPool thread_pool) -> void
    def handle_parsed_request(parsed_request, reactor, thread_pool)
      handled = false
      id = parsed_request[:id]
      return unless reactor.socket_for(id)

      if parsed_request[:too_large]
        reactor.discard_uploads(id)
        socket = reactor.remove(parsed_request[:id])
        reject_request(socket, 413) if socket
        return
      end

      if parsed_request[:malformed]
        reactor.discard_uploads(id)
        socket = reactor.remove(parsed_request[:id])
        reject_request(socket, 400) if socket
        return
      end

      if parsed_request[:unsupported_encoding]
        reactor.discard_uploads(id)
        socket = reactor.remove(parsed_request[:id])
        reject_request(socket, 501) if socket
        return
      end

      if parsed_request[:unsupported_version]
        reactor.discard_uploads(id)
        socket = reactor.remove(parsed_request[:id])
        reject_request(socket, 505) if socket
        return
      end

      upload = reactor.uploads_for(id)&.fetch(0)
      return unless upload && upload.append(parsed_request[:body] || "")

      parsed_request = parsed_request.merge(body: nil)
      if parsed_request[:complete]
        socket = reactor.remove(parsed_request[:id])
        return unless socket
        request_count = (parsed_request[:request_count] || 0) + 1
        remote_addr = parsed_request[:remote_addr] || Server::DEFAULT_REMOTE_ADDR
        url_scheme = parsed_request[:url_scheme] || Server::HTTP_SCHEME

        thread_pool << proc do
          Thread.handle_interrupt(Exception => :never) do
            input = upload.take
            reactor.discard_uploads(id)
            begin
              if input
                Thread.handle_interrupt(Exception => :immediate) do
                  process_client(socket, id, parsed_request[:env].dup, parsed_request[:parse_data], input,
                    reactor, thread_pool, request_count, remote_addr, url_scheme)
                end
              end
            ensure
              input.close! if input.respond_to?(:close!)
            end
          end
        end
      else
        parsed_request = send_continue_if_expected(parsed_request, reactor)
        reactor.update_state(parsed_request)
      end
      handled = true
    ensure
      unless handled
        reactor.discard_uploads(id)
        reactor.close_connection(id)
        socket.close rescue nil if socket
      end
    end

    # Processes kept-alive requests on application threads, yielding to queued
    # work and returning idle or incomplete connections to the reactor.
    #
    # @param socket [TCPSocket] the client socket
    # @param id [Integer] unique connection identifier
    # @param reactor [Reactor] the reactor for fallback registration
    # @param thread_pool [AtomicThreadPool] thread pool for application processing
    # @param request_count [Integer] number of requests handled on this connection
    # @param remote_addr [String] the client IP address
    # @param url_scheme [String] "http" or "https"
    # @param resumed [Boolean] whether the reactor queued the connection once its next request became readable
    # @param pipelined [String, nil] bytes the client sent after the previous request
    # @return [void]
    #
    # @rbs (TCPSocket socket, Integer id, Reactor reactor, AtomicThreadPool thread_pool, Integer request_count, String remote_addr, String url_scheme, ?resumed: bool, ?pipelined: String?) -> void
    def eager_keepalive(socket, id, reactor, thread_pool, request_count, remote_addr, url_scheme, resumed: false, pipelined: nil)
      loop do
        unless @running.true?
          socket.close rescue nil
          return
        end

        if pipelined
          buffer = pipelined
        else
          begin
            buffer = read_into_thread_buffer(socket)
          rescue EOFError, IOError, SystemCallError
            socket.close rescue nil
            return
          end

          unless buffer
            reactor.persist(socket, id, request_count, remote_addr: remote_addr, url_scheme: url_scheme)
            return
          end
        end

        env, parse_data, nread, parser = begin
          parse_next_request(buffer)
        rescue HttpParserError
          reject_request(socket, 400)
          return
        end

        unless parser.finished?
          fallback_to_reactor(socket, id, buffer, env, parse_data, reactor, request_count, remote_addr, url_scheme)
          return
        end

        body = extract_body(buffer, env, parse_data, parser, nread)
        case body
        when :incomplete
          fallback_to_reactor(socket, id, buffer, env, parse_data, reactor, request_count, remote_addr, url_scheme)
          return
        when :too_large
          reject_request(socket, 413)
          return
        when :malformed
          reject_request(socket, 400)
          return
        when :unsupported_encoding
          reject_request(socket, 501)
          return
        when :unsupported_version
          reject_request(socket, 505)
          return
        end

        request_count += 1

        if !resumed && thread_pool.queue_size.positive?
          thread_pool << proc do
            process_client(
              socket,
              id,
              env,
              parse_data,
              body,
              reactor,
              thread_pool,
              request_count,
              remote_addr,
              url_scheme
            )
          end
          return
        end

        resumed = false
        pipelined = parse_data[:pipelined]
        keep_alive = process_request(
          socket,
          id,
          env,
          parse_data,
          body,
          reactor,
          request_count,
          remote_addr,
          url_scheme
        )
        return unless keep_alive
      end
    end

    private

    # Reads a bounded batch, leaving SSL-buffered bytes for the next pass.
    #
    # @param socket [TCPSocket] the socket to read from
    # @return [String, nil] the populated thread-local buffer, or nil when no bytes are ready
    # @raise [EOFError, IOError, SystemCallError] if the connection is closed or fails
    #
    # @rbs (TCPSocket socket) -> String?
    def read_into_thread_buffer(socket)
      buffer = ThreadLocals.fetch(:raptor_read_buffer) { String.new(capacity: READ_BUFFER_SIZE) }
      result = socket.read_nonblock(READ_BUFFER_SIZE, buffer, exception: false)
      return if result == :wait_readable
      raise EOFError unless result

      buffer
    end

    # Runs a fresh HTTP/1.x parse against `buffer`.
    #
    # @param buffer [String] the raw request bytes
    # @return [Array(Hash, Hash, Integer, HttpParser)] the env, parse data, bytes read, and parser
    # @raise [HttpParserError] if the request is malformed
    #
    # @rbs (String buffer) -> [Hash[String, untyped], Hash[Symbol, untyped], Integer, HttpParser]
    def parse_next_request(buffer)
      parser = ThreadLocals.fetch(:raptor_http_parser) { HttpParser.new }
      parser.reset
      env = @env_template.dup
      nread = parser.execute(env, buffer, 0)
      parse_data = { parse_count: 1, content_length: parser.content_length }
      [env, parse_data, nread, parser]
    end

    # Validates request framing and extracts the body, preserving pipelined bytes.
    #
    # @param buffer [String] the raw request bytes
    # @param env [Hash] the Rack environment being built
    # @param parse_data [Hash] metadata from the parsing pass
    # @param parser [HttpParser] the parser holding the finished parse state
    # @param nread [Integer] the byte offset where the body begins in `buffer`
    # @return [String, nil, Symbol] body, nil when absent, or `:incomplete`,
    #   `:too_large`, `:malformed`, or `:unsupported_encoding`
    #
    # @rbs (String buffer, Hash[String, untyped] env, Hash[Symbol, untyped] parse_data, HttpParser parser, Integer nread) -> (String | Symbol)?
    def extract_body(buffer, env, parse_data, parser, nread)
      error = Http1.request_error(env) || Http1.framing_error(env)
      return error if error

      unless parser.has_body?
        parse_data[:pipelined] = Http1.pipelined_bytes(buffer, nread)
        return
      end

      return :too_large if @max_body_size && parser.content_length > @max_body_size

      if parser.chunked?
        body, chunked_state, consumed = HttpParser.decode_chunked(buffer.byteslice(nread..-1), @max_body_size)
        return chunked_state unless chunked_state == :complete

        env.delete(HTTP_TRANSFER_ENCODING)
        parse_data[:pipelined] = Http1.pipelined_bytes(buffer, nread + consumed)
        body
      elsif nread + parser.content_length > buffer.bytesize
        :incomplete
      else
        parse_data[:pipelined] = Http1.pipelined_bytes(buffer, nread + parser.content_length)
        buffer.byteslice(nread, parser.content_length)
      end
    end

    # Returns true when the request expects a 100 Continue response per
    # RFC 9110 section 10.1.1.
    #
    # @param env [Hash] the parsed Rack environment (possibly incomplete)
    # @return [Boolean]
    #
    # @rbs (Hash[String, untyped] env) -> bool
    def expects_100_continue?(env)
      return false unless env[Rack::SERVER_PROTOCOL] == HTTP_11

      expect = env[HTTP_EXPECT]
      return false unless expect
      return true if expect.casecmp?(EXPECT_100_CONTINUE)

      expect.split(",").any? { |value| value.strip.casecmp?(EXPECT_100_CONTINUE) }
    end

    # Sends an HTTP 100 Continue response when the client requested
    # `Expect: 100-continue`, returning the state hash with `:continued`
    # set once written. A write failure is silently ignored.
    #
    # @param state [Hash] the partially-parsed connection state
    # @param reactor [Reactor] the reactor holding the connection's socket
    # @return [Hash] the state, with `:continued` set if 100 was written
    #
    # @rbs (Hash[Symbol, untyped] state, Reactor reactor) -> Hash[Symbol, untyped]
    def send_continue_if_expected(state, reactor)
      return state if state[:continued]

      env = state[:env]
      return state unless env && expects_100_continue?(env)

      socket = reactor.socket_for(state[:id])
      return state unless socket

      socket_write(socket, CONTINUE_RESPONSE) rescue nil
      state.merge(continued: true)
    end

    # Processes a client connection by handling the current request and,
    # if keep-alive, eagerly reading subsequent requests inline.
    #
    # @param socket [TCPSocket] the client socket
    # @param id [Integer] unique connection identifier
    # @param env [Hash] partial env hash from the HTTP parser
    # @param parse_data [Hash] metadata from the parsing pass
    # @param body [String, StringIO, Tempfile, nil] decoded request body
    # @param reactor [Reactor] the reactor managing the client connection
    # @param thread_pool [AtomicThreadPool] thread pool for application processing
    # @param request_count [Integer] number of requests handled on this connection
    # @param remote_addr [String] the client IP address
    # @param url_scheme [String] "http" or "https"
    # @return [void]
    #
    # @rbs (TCPSocket socket, Integer id, Hash[String, untyped] env, Hash[Symbol, untyped] parse_data, (String | StringIO | Tempfile)? body, Reactor reactor, AtomicThreadPool thread_pool, Integer request_count, String remote_addr, String url_scheme) -> void
    def process_client(socket, id, env, parse_data, body, reactor, thread_pool, request_count, remote_addr, url_scheme)
      keep_alive = process_request(socket, id, env, parse_data, body, reactor, request_count, remote_addr, url_scheme)
      eager_keepalive(socket, id, reactor, thread_pool, request_count, remote_addr, url_scheme, pipelined: parse_data[:pipelined]) if keep_alive
    end

    # Processes a single request, isolating fiber and thread locals as
    # configured, and returns whether the connection stays open for another
    # request.
    #
    # @param socket [TCPSocket] the client socket
    # @param id [Integer] unique connection identifier
    # @param env [Hash] partial env hash from the HTTP parser
    # @param parse_data [Hash] metadata from the parsing pass
    # @param body [String, StringIO, Tempfile, nil] decoded request body
    # @param reactor [Reactor] the reactor managing the client connection
    # @param request_count [Integer] number of requests handled on this connection
    # @param remote_addr [String] the client IP address
    # @param url_scheme [String] "http" or "https"
    # @return [Boolean] true if the connection should be kept alive
    #
    # @rbs (TCPSocket socket, Integer id, Hash[String, untyped] env, Hash[Symbol, untyped] parse_data, (String | StringIO | Tempfile)? body, Reactor reactor, Integer request_count, String remote_addr, String url_scheme) -> bool
    def process_request(socket, id, env, parse_data, body, reactor, request_count, remote_addr, url_scheme)
      if @clean_fiber_locals
        Fiber.new { perform_request(socket, id, env, parse_data, body, reactor, request_count, remote_addr, url_scheme) }.resume
      else
        perform_request(socket, id, env, parse_data, body, reactor, request_count, remote_addr, url_scheme)
      end
    ensure
      ThreadLocals.clear if @clean_thread_locals
    end

    # Calls the Rack app and writes its response for one request.
    #
    # @param socket [TCPSocket] the client socket
    # @param id [Integer] unique connection identifier
    # @param env [Hash] partial env hash from the HTTP parser
    # @param parse_data [Hash] metadata from the parsing pass
    # @param body [String, StringIO, Tempfile, nil] decoded request body
    # @param reactor [Reactor] the reactor managing the client connection
    # @param request_count [Integer] number of requests handled on this connection
    # @param remote_addr [String] the client IP address
    # @param url_scheme [String] "http" or "https"
    # @return [Boolean] true if the connection should be kept alive
    #
    # @rbs (TCPSocket socket, Integer id, Hash[String, untyped] env, Hash[Symbol, untyped] parse_data, (String | StringIO | Tempfile)? body, Reactor reactor, Integer request_count, String remote_addr, String url_scheme) -> bool
    def perform_request(socket, id, env, parse_data, body, reactor, request_count, remote_addr, url_scheme)
      rack_env = nil
      status = nil
      headers = nil
      hijacked = false
      keep_alive = false
      detached = false
      response_started = false

      begin
        Thread.handle_interrupt(Exception => :never) do
          rack_env = build_rack_env(env, parse_data, body, socket, remote_addr: remote_addr, url_scheme: url_scheme)
        end
        status, headers, body = @app.call(rack_env)

        if rack_env[RACK_HIJACKED]
          hijacked = true
          body.close if body.respond_to?(:close)
        else
          hijacked = headers.is_a?(Hash) && !!headers[Rack::RACK_HIJACK]
          no_body = rack_env[Rack::REQUEST_METHOD] == "HEAD" || Http.no_entity_body_status?(status)
          detached = body.is_a?(DetachedBody) && !no_body
          if detached
            http_version = rack_env[Rack::SERVER_PROTOCOL] == HTTP_11 ? HTTP_11 : HTTP_10
            tunnel = rack_env[Rack::REQUEST_METHOD] == "CONNECT" && status.between?(200, 299)
            chunked = http_version == HTTP_11 && !tunnel
            keep_alive = chunked && keep_alive?(rack_env, request_count)
            write_detached_response(socket, status, headers, http_version: http_version, chunked: chunked, keep_alive: keep_alive) do
              response_started = true
            end
            finished = proc do |reason|
              error = IOError.new("detached response closed") unless reason == :closed
              write_access_log(rack_env, status, "-", remote_addr) if @access_log_io
              Http.call_response_finished(rack_env, status, headers, error)
            end
            reactor.attach_http1_body(
              socket,
              id,
              body,
              {
                chunked: chunked,
                keep_alive: keep_alive,
                request_count: request_count,
                remote_addr: remote_addr,
                url_scheme: url_scheme,
                pipelined: parse_data[:pipelined]
              },
              finished
            )
          else
            streaming = body.respond_to?(:call) && !body.respond_to?(:each)
            keep_alive = (hijacked || streaming) ? false : keep_alive?(rack_env, request_count)
            begin
              if keep_alive && !no_body && rack_env[Rack::SERVER_PROTOCOL] == HTTP_10 &&
                  !headers[Rack::CONTENT_LENGTH] && !calculate_content_length(body)
                keep_alive = false
              end
              response_size = response_size(headers, body) if @access_log_io && !hijacked
            rescue Exception
              body.close if body.respond_to?(:close)
              raise
            end

            write_response(socket, rack_env, status, headers, body, keep_alive: keep_alive) do
              response_started = true
            end
            body.finish(:closed) if body.is_a?(DetachedBody)
          end
        end

        unless detached
          write_access_log(rack_env, status, response_size, remote_addr) if @access_log_io && !hijacked
          Http.call_response_finished(rack_env, status, headers, nil)
        end
        keep_alive && !hijacked && !detached
      rescue => error
        keep_alive = false
        hijacked = rack_env && rack_env[RACK_HIJACKED]
        handle_app_error(socket, rack_env, status, headers, error, response_started: response_started, hijacked: hijacked)
      ensure
        rack_input = (rack_env || env)[Rack::RACK_INPUT]
        rack_input.close! rescue nil if rack_input.respond_to?(:close!)

        unless hijacked || keep_alive || detached
          socket.close rescue nil
        end
      end
    end

    # Finishes the failed request, writes a fallback when output has not
    # started, and reports the original exception through `on_error` or re-raises.
    #
    # @param socket [TCPSocket] the client socket
    # @param rack_env [Hash, nil] the Rack environment, if it was built
    # @param status [Object, nil] the status returned by the app, if any
    # @param headers [Hash, nil] the headers returned by the app, if any
    # @param error [Exception] the exception raised
    # @param response_started [Boolean] whether any response bytes have been written
    # @param hijacked [Boolean] whether the app took over the socket
    # @return [void]
    #
    # @rbs (TCPSocket socket, Hash[String, untyped]? rack_env, untyped status, Hash[String, String | Array[String]]? headers, Exception error, response_started: bool, hijacked: bool) -> void
    def handle_app_error(socket, rack_env, status, headers, error, response_started:, hijacked:)
      Http.call_response_finished(rack_env, status, headers, error)
      unless response_started || hijacked
        begin
          response = @error_response&.call(rack_env, error, 500)
          if response
            write_response(socket, rack_env || {}, *response) { response_started = true }
          else
            write_response(socket, rack_env || {}, 500, {}, []) { response_started = true }
          end
        rescue => fallback_error
          Log.rescued_error(fallback_error)
          write_response(socket, rack_env || {}, 500, {}, []) rescue nil unless response_started
        end
      end

      if @on_error
        @on_error.call(rack_env, error) rescue nil
      else
        raise error
      end
    end

    # Re-registers a socket with the reactor for further processing when
    # an incomplete request is received on the fast path.
    #
    # @param socket [TCPSocket] the client socket
    # @param id [Integer] unique connection identifier
    # @param buffer [String] the partial request data already read
    # @param env [Hash] partial env hash from the HTTP parser
    # @param parse_data [Hash] metadata from the parsing pass
    # @param reactor [Reactor] the reactor to re-register with
    # @param request_count [Integer] number of requests handled on this connection
    # @param remote_addr [String] the client IP address
    # @param url_scheme [String] "http" or "https"
    # @param persisted [Boolean] whether the connection has already completed at least one request
    # @return [void]
    #
    # @rbs (TCPSocket socket, Integer id, String buffer, Hash[String, untyped] env, Hash[Symbol, untyped] parse_data, Reactor reactor, Integer request_count, String remote_addr, String url_scheme, ?persisted: bool) -> void
    def fallback_to_reactor(socket, id, buffer, env, parse_data, reactor, request_count, remote_addr, url_scheme, persisted: true)
      continued = expects_100_continue?(env)
      socket_write(socket, CONTINUE_RESPONSE) rescue nil if continued

      state = {
        id: id,
        socket: socket,
        buffer: buffer.dup,
        env: env,
        request_count: request_count,
        parse_data: parse_data,
        remote_addr: remote_addr,
        url_scheme: url_scheme
      }
      state[:persisted] = true if persisted
      state[:continued] = true if continued
      reactor.add(state)
    end

    # Writes an error response and closes the rejected connection.
    #
    # @param socket [TCPSocket] the client socket
    # @param status [Integer] the rejection status
    # @return [void]
    #
    # @rbs (TCPSocket socket, Integer status) -> void
    def reject_request(socket, status)
      write_response(socket, { Rack::SERVER_PROTOCOL => HTTP_11 }, status, {}, []) rescue nil
      socket.close rescue nil
    end

    # Builds a Rack environment hash from parsed HTTP request data.
    #
    # @param env [Hash] partial env hash from the HTTP parser
    # @param parse_data [Hash] metadata from the parsing pass, including content_length
    # @param body [String, StringIO, Tempfile, nil] decoded request body, or nil if no body
    # @param socket [TCPSocket] the client socket, used for hijack support
    # @param remote_addr [String] the client IP address
    # @param url_scheme [String] "http" or "https"
    # @return [Hash] fully populated Rack environment hash
    #
    # @rbs (Hash[String, untyped] env, Hash[Symbol, untyped] parse_data, (String | StringIO | Tempfile)? body, TCPSocket socket, ?remote_addr: String, ?url_scheme: String) -> Hash[String, untyped]
    def build_rack_env(env, parse_data, body, socket, remote_addr: Server::DEFAULT_REMOTE_ADDR, url_scheme: Server::HTTP_SCHEME)
      env[Rack::RACK_INPUT] = build_rack_input(body)
      env[Rack::RACK_ERRORS] = $stderr
      env[Rack::RACK_RESPONSE_FINISHED] = []
      env[Rack::RACK_HIJACK] = proc do
        env[RACK_HIJACKED] = true
        env[RACK_HIJACK_IO] = socket
        socket
      end
      env[Rack::RACK_EARLY_HINTS] = proc do |hints|
        send_early_hints(socket, hints) if env[Rack::SERVER_PROTOCOL] == HTTP_11
      rescue IOError, SystemCallError
        nil
      end

      if (content_length = parse_data[:content_length]).positive?
        env[Http::CONTENT_LENGTH] = content_length.to_s
      end

      env[Http::REMOTE_ADDR] = remote_addr

      behind_tls_proxy = (url_scheme == Server::HTTP_SCHEME) && forwarded_https?(env)
      env[Rack::RACK_URL_SCHEME] = behind_tls_proxy ? Server::HTTPS_SCHEME : url_scheme

      address = socket.to_io.local_address
      env[Rack::SERVER_NAME] ||= Server::DEFAULT_SERVER_NAME
      env[Rack::SERVER_PORT] = address.ip? ? address.ip_port.to_s : @server_port_string

      env
    end

    # Builds the `rack.input` IO object for the request body. Returns an
    # in-memory StringIO for bodies up to the spool threshold, or a Tempfile
    # for larger bodies, or adopts the collector's completed receive buffer.
    #
    # @param body [String, StringIO, Tempfile, nil] decoded request body
    # @return [IO] an IO-like object positioned at the start of the body
    #
    # @rbs ((String | StringIO | Tempfile)? body) -> (StringIO | Tempfile)
    def build_rack_input(body)
      return body if body.is_a?(StringIO) || body.is_a?(Tempfile)

      if body && @body_spool_threshold && body.bytesize > @body_spool_threshold
        tempfile = Tempfile.new("raptor-body")
        begin
          tempfile.binmode
          tempfile.write(body)
          tempfile.rewind
        rescue Exception
          tempfile.close!
          raise
        end
        tempfile
      else
        (body ? StringIO.new(body) : StringIO.new).set_encoding(Encoding::ASCII_8BIT)
      end
    end

    # Returns true when an upstream proxy signals that it terminated TLS for
    # this request via `X-Forwarded-Proto`, `X-Forwarded-Scheme`, or
    # `X-Forwarded-Ssl`. Only the first comma-separated value is consulted.
    #
    # @param env [Hash] the Rack environment
    # @return [Boolean]
    #
    # @rbs (Hash[String, untyped] env) -> bool
    def forwarded_https?(env)
      proto = env[HTTP_X_FORWARDED_PROTO] || env[HTTP_X_FORWARDED_SCHEME]
      return true if proto && proto.split(",").first&.strip&.casecmp?(Server::HTTPS_SCHEME)

      env[HTTP_X_FORWARDED_SSL]&.casecmp?("on") || false
    end

    # Returns true when the connection should be kept alive after the
    # current response.
    #
    # @param env [Hash] the Rack environment
    # @param request_count [Integer] number of requests handled on this connection
    # @return [Boolean] true if the connection should be kept alive
    #
    # @rbs (Hash[String, untyped] env, Integer request_count) -> bool
    def keep_alive?(env, request_count)
      return false if request_count >= @max_keepalive_requests
      return false if env[Rack::REQUEST_METHOD] == "CONNECT"

      connection_tokens = env[HTTP_CONNECTION].to_s.downcase.split(",").map(&:strip)
      return false if connection_tokens.include?(CONNECTION_CLOSE)

      env[Rack::SERVER_PROTOCOL] == HTTP_11 || connection_tokens.include?(CONNECTION_KEEPALIVE)
    end

    # Sends an HTTP 103 Early Hints response, skipping any entries with
    # illegal header keys or values. No-ops when `hints` is empty.
    #
    # @param socket [TCPSocket] the client socket to write to
    # @param hints [Hash] header name to value (or array of values) pairs
    # @return [void]
    #
    # @rbs (TCPSocket socket, Hash[String, String | Array[String]] hints) -> void
    def send_early_hints(socket, hints)
      return if hints.empty?

      response = +"#{HTTP_11} 103 Early Hints\r\n"
      hints.each do |key, value|
        next if HttpParser.illegal_header_key?(key)

        values = value.is_a?(Array) ? value : [value]
        values.each do |hint_value|
          next if HttpParser.illegal_header_value?(hint_value.to_s)

          response << "#{key.downcase}: #{hint_value}\r\n"
        end
      end
      response << "\r\n"

      socket_write(socket, response)
    end

    # Starts a detached response, using chunked framing except for HTTP/1.0
    # responses and successful CONNECT tunnels.
    #
    # @param socket [TCPSocket] the client socket to write to
    # @param status [Integer] HTTP status code
    # @param headers [Hash] response headers from the Rack application
    # @param http_version [String] "HTTP/1.1" or "HTTP/1.0"
    # @param chunked [Boolean] whether to use chunked transfer encoding
    # @param keep_alive [Boolean] whether to send a keep-alive connection header
    # @yield before writing response output
    # @return [void]
    #
    # @rbs (TCPSocket socket, Integer status, Hash[String, String | Array[String]] headers, http_version: String, chunked: bool, keep_alive: bool) ?{ () -> void } -> void
    def write_detached_response(socket, status, headers, http_version:, chunked:, keep_alive:)
      validate_status(status)
      headers = normalize_headers(headers)
      validate_headers(headers, status, false)
      headers.delete(Rack::CONTENT_LENGTH)
      headers.delete(Rack::TRANSFER_ENCODING)
      headers[Rack::TRANSFER_ENCODING] = TRANSFER_ENCODING_CHUNKED if chunked
      headers["connection"] = keep_alive ? CONNECTION_KEEPALIVE : CONNECTION_CLOSE

      response = build_status_line(http_version, status)
      HttpParser.format_headers(response, headers)
      response << "\r\n"
      yield if block_given?
      socket_write(socket, response)
    end

    # Writes a complete HTTP response to the socket.
    #
    # @param socket [TCPSocket] the client socket to write to
    # @param env [Hash] the Rack environment
    # @param status [Integer] HTTP status code
    # @param headers [Hash] response headers from the Rack application
    # @param body [Object] response body (array, enumerable, file, or callable)
    # @param keep_alive [Boolean] whether to send a keep-alive connection header
    # @yield before writing response output
    # @return [void]
    #
    # @rbs (TCPSocket socket, Hash[String, untyped] env, Integer status, Hash[String, String | Array[String]] headers, untyped body, ?keep_alive: bool) ?{ () -> void } -> void
    def write_response(socket, env, status, headers, body, keep_alive: false, &)
      validate_status(status)
      response_hijack = headers.is_a?(Hash) ? headers[Rack::RACK_HIJACK] : nil
      headers = normalize_headers(headers)
      tunnel = env[Rack::REQUEST_METHOD] == "CONNECT" && status.between?(200, 299)
      headers.delete(Rack::CONTENT_LENGTH) if tunnel
      no_entity_body = Http.no_entity_body_status?(status)
      validate_headers(headers, status, no_entity_body)
      headers.delete(Rack::TRANSFER_ENCODING)

      if status == 101
        validate_upgrade(env, headers, response_hijack)
        headers["connection"] = "upgrade"
      else
        headers["connection"] = keep_alive ? CONNECTION_KEEPALIVE : CONNECTION_CLOSE
      end

      http_version = env[Rack::SERVER_PROTOCOL] == HTTP_11 ? HTTP_11 : HTTP_10
      no_body = env[Rack::REQUEST_METHOD] == "HEAD" || no_entity_body

      response = build_status_line(http_version, status)

      corked = !keep_alive && !body.respond_to?(:to_ary) && !no_body && !response_hijack
      cork_socket(socket) if corked

      if response_hijack
        yield if block_given?
        write_hijacked_response(socket, response, headers, response_hijack)
      elsif no_body
        unless no_entity_body || headers.key?(Rack::CONTENT_LENGTH)
          length = calculate_content_length(body)
          headers[Rack::CONTENT_LENGTH] = length.to_s if length
        end
        yield if block_given?
        write_no_body_response(socket, response, headers)
      else
        write_full_response(socket, response, headers, body, http_version, tunnel: tunnel, &)
      end
    ensure
      body.close if body.respond_to?(:close)
      uncork_socket(socket) if corked
      socket.flush rescue nil
    end

    # Validates the final response status, allowing 101 for protocol upgrades.
    #
    # @param status [Object] the status value to validate
    # @return [void]
    # @raise [TypeError] if status is not an Integer
    # @raise [ArgumentError] if status is invalid for a final response
    #
    # @rbs (untyped status) -> void
    def validate_status(status)
      raise TypeError, "status must be an Integer" unless status.is_a?(Integer)
      raise ArgumentError, "status must be 101 or between 200 and 999" unless status.between?(200, 999) || status == 101
    end

    # Returns a normalized copy of the response headers with lowercased
    # keys and illegal/`rack.*`/`status` entries dropped.
    #
    # @param headers [Hash] raw headers from the Rack application
    # @return [Hash] normalized headers with lowercased string keys
    # @raise [TypeError] if headers is not a Hash or a key is not a String
    #
    # @rbs (Hash[String, String | Array[String]] headers) -> Hash[String, String | Array[String]]
    def normalize_headers(headers)
      raise TypeError, "headers must be a Hash" unless headers.is_a?(Hash)

      normalized = {}
      headers.each do |key, value|
        raise TypeError, "header keys must be Strings" unless key.is_a?(String)

        next if HttpParser.illegal_header_key?(key)

        normalized_key = key.match?(/[A-Z]/) ? key.downcase : key
        next if normalized_key.start_with?(RACK_HEADER_PREFIX)
        next if normalized_key == "status"

        normalized[normalized_key] = value
      end

      normalized["date"] ||= Time.now.httpdate

      normalized
    end

    # Removes framing headers forbidden for the response status and
    # validates any remaining content length.
    #
    # @param headers [Hash] normalized response headers
    # @param status [Integer] HTTP status code
    # @param no_entity_body [Boolean] whether the status forbids an entity body
    # @return [void]
    # @raise [ArgumentError] if the content length is invalid
    #
    # @rbs (Hash[String, String | Array[String]] headers, Integer status, bool no_entity_body) -> void
    def validate_headers(headers, status, no_entity_body)
      if status == 205
        headers[Rack::CONTENT_LENGTH] = "0"
      elsif no_entity_body
        headers.delete(Rack::CONTENT_TYPE)
        headers.delete(Rack::TRANSFER_ENCODING)
        headers.delete(Rack::CONTENT_LENGTH) unless status == 304
      end

      if (length = headers[Rack::CONTENT_LENGTH])
        length = length.first if length.is_a?(Array) && length.size == 1
        raise ArgumentError, "invalid content-length" unless length.is_a?(String) && length.match?(/\A[0-9]+\z/)

        headers[Rack::CONTENT_LENGTH] = length
      end
    end

    # Validates a protocol switch before handing the socket to the application.
    #
    # @param env [Hash] the Rack environment
    # @param headers [Hash] normalized response headers
    # @param response_hijack [Object] the response hijack callback
    # @return [void]
    # @raise [ArgumentError] if the handshake or socket handoff is invalid
    #
    # @rbs (Hash[String, untyped] env, Hash[String, String | Array[String]] headers, untyped response_hijack) -> void
    def validate_upgrade(env, headers, response_hijack)
      unless env[Rack::SERVER_PROTOCOL] == HTTP_11 && response_hijack.respond_to?(:call)
        raise ArgumentError, "protocol upgrade requires HTTP/1.1 and a hijack callback"
      end

      connection = env[HTTP_CONNECTION].to_s.downcase.split(",").map(&:strip)
      raise ArgumentError, "protocol upgrade requires Connection: upgrade" unless connection.include?("upgrade")

      offered, selected = [env["HTTP_UPGRADE"], headers["upgrade"]].map do |value|
        Array(value).flat_map { |field| field.split(",") }.filter_map do |protocol|
          name, version = protocol.strip.split("/", 2)
          [name.downcase, version] if name
        end
      end
      if selected.empty? || (selected - offered).any?
        raise ArgumentError, "protocol upgrade must select protocols offered by the client"
      end
    end

    # Returns the HTTP status line for `status`.
    #
    # @param http_version [String] "HTTP/1.1" or "HTTP/1.0"
    # @param status [Integer] HTTP status code
    # @return [String] the status line including trailing CRLF
    #
    # @rbs (String http_version, Integer status) -> String
    def build_status_line(http_version, status)
      cache = http_version == HTTP_11 ? STATUS_LINE_CACHE_11 : STATUS_LINE_CACHE_10
      response = ThreadLocals.fetch(:raptor_response_buffer) { String.new(capacity: RESPONSE_BUFFER_CAPACITY) }
      response.clear
      response << cache[status]
      response
    end

    # Writes the response headers and hands the raw socket to the hijack
    # callback.
    #
    # @param socket [TCPSocket] the client socket
    # @param response [String] the status line accumulated so far
    # @param headers [Hash] normalized response headers
    # @param response_hijack [Proc] callable that receives the socket and writes the body
    # @return [void]
    #
    # @rbs (TCPSocket socket, String response, Hash[String, String | Array[String]] headers, ^(TCPSocket) -> void response_hijack) -> void
    def write_hijacked_response(socket, response, headers, response_hijack)
      HttpParser.format_headers(response, headers)
      response << "\r\n"
      socket_write(socket, response)
      response_hijack.call(socket)
    end

    # Writes response headers without an entity body.
    #
    # @param socket [TCPSocket] the client socket
    # @param response [String] the status line accumulated so far
    # @param headers [Hash] normalized response headers
    # @return [void]
    #
    # @rbs (TCPSocket socket, String response, Hash[String, String | Array[String]] headers) -> void
    def write_no_body_response(socket, response, headers)
      HttpParser.format_headers(response, headers)
      response << "\r\n"
      socket_write(socket, response)
    end

    # Writes a complete response with a body. Emits a `Content-Length`
    # when the total size is known upfront, otherwise chunked encoding on
    # HTTP/1.1.
    #
    # @param socket [TCPSocket] the client socket
    # @param response [String] the status line accumulated so far
    # @param headers [Hash] normalized response headers
    # @param body [Object] the response body
    # @param http_version [String] "HTTP/1.1" or "HTTP/1.0"
    # @param tunnel [Boolean] whether body bytes belong to a CONNECT tunnel
    # @yield before writing response output
    # @return [void]
    # @raise [TypeError] if the body responds to none of `each`, `to_ary`, or `to_path`
    #
    # @rbs (TCPSocket socket, String response, Hash[String, String | Array[String]] headers, untyped body, String http_version, ?tunnel: bool) ?{ () -> void } -> void
    def write_full_response(socket, response, headers, body, http_version, tunnel: false)
      if body.respond_to?(:call) && !body.respond_to?(:each)
        HttpParser.format_headers(response, headers)
        response << "\r\n"
        yield if block_given?
        socket_write(socket, response)
        uncork_socket(socket)
        body.call(socket)
        return
      end

      content_length = headers[Rack::CONTENT_LENGTH]&.to_i unless tunnel
      use_chunked = false

      calculated_length = calculate_content_length(body) unless tunnel
      if calculated_length
        content_length = calculated_length
      elsif !tunnel && !content_length && http_version == HTTP_11 && !headers.key?(Rack::TRANSFER_ENCODING)
        use_chunked = true
      end

      if content_length && content_length >= 0
        headers[Rack::CONTENT_LENGTH] = content_length.to_s
      elsif use_chunked
        headers[Rack::TRANSFER_ENCODING] = TRANSFER_ENCODING_CHUNKED
      end

      HttpParser.format_headers(response, headers)
      response << "\r\n"

      if body.respond_to?(:to_path) && (path = body.to_path) && File.readable?(path)
        yield if block_given?
        write_file_body(socket, response, path, content_length, use_chunked)
      elsif body.respond_to?(:to_ary)
        array = body.to_ary
        yield if block_given?
        write_array_body(socket, response, array, use_chunked)
      elsif body.respond_to?(:each)
        yield if block_given?
        write_enumerable_body(socket, response, body, use_chunked, content_length)
      else
        raise TypeError, "body must respond to each, to_ary, or to_path"
      end
    end

    # Returns the byte length of the body when it can be determined
    # upfront (array or file), otherwise nil.
    #
    # @param body [Object] the response body
    # @return [Integer, nil] the byte length, or nil if it cannot be determined
    #
    # @rbs (untyped body) -> Integer?
    def calculate_content_length(body)
      if body.respond_to?(:to_ary)
        array = body.to_ary
        return unless array.is_a?(Array)

        array.sum { |chunk| chunk.is_a?(String) ? chunk.bytesize : 0 }
      elsif body.respond_to?(:to_path) && (path = body.to_path) && File.readable?(path)
        File.size(path)
      end
    end

    # Writes a file body to the socket.
    #
    # @param socket [TCPSocket] the client socket
    # @param response [String] headers already serialized, to be written before the body
    # @param path [String] filesystem path of the file to send
    # @param content_length [Integer, nil] pre-calculated file size
    # @param use_chunked [Boolean] whether to use chunked transfer encoding
    # @return [void]
    #
    # @rbs (TCPSocket socket, String response, String path, Integer? content_length, bool use_chunked) -> void
    def write_file_body(socket, response, path, content_length, use_chunked)
      File.open(path, "rb") do |file|
        if use_chunked
          buffer = response
          while (chunk = file.read(FILE_CHUNK_SIZE))
            HttpParser.chunked_encode(buffer, chunk)
            if buffer.bytesize >= CHUNKED_WRITE_THRESHOLD
              socket_write(socket, buffer)
              buffer = +""
            end
          end
          buffer << CHUNKED_TERMINATOR
          socket_write(socket, buffer)
        elsif content_length && content_length < BODY_BUFFER_THRESHOLD
          response << file.read(content_length)
          socket_write(socket, response)
        else
          socket_write(socket, response)
          IO.copy_stream(file, socket)
        end
      end
    end

    # Writes an array body to the socket.
    #
    # @param socket [TCPSocket] the client socket
    # @param response [String] headers already serialized, to be written before the body
    # @param body_array [Array<String>] the response body chunks
    # @param use_chunked [Boolean] whether to use chunked transfer encoding
    # @return [void]
    #
    # @rbs (TCPSocket socket, String response, Array[String] body_array, bool use_chunked) -> void
    def write_array_body(socket, response, body_array, use_chunked)
      if body_array.length == 1
        write_single_chunk(socket, response, body_array.first, use_chunked)
      else
        write_multiple_chunks(socket, response, body_array, use_chunked)
      end
    end

    # Writes a single-element array body to the socket.
    #
    # @param socket [TCPSocket] the client socket
    # @param response [String] headers already serialized, to be written before the body
    # @param chunk [String] the single body chunk
    # @param use_chunked [Boolean] whether to use chunked transfer encoding
    # @return [void]
    # @raise [TypeError] if the chunk is not a String
    #
    # @rbs (TCPSocket socket, String response, String chunk, bool use_chunked) -> void
    def write_single_chunk(socket, response, chunk, use_chunked)
      raise TypeError, "body must yield String values" unless chunk.is_a?(String)

      if use_chunked
        HttpParser.chunked_encode(response, chunk)
        response << CHUNKED_TERMINATOR
        socket_write(socket, response)
      else
        socket_writev(socket, [response, chunk])
      end
    end

    # Writes a multi-element array body to the socket.
    #
    # @param socket [TCPSocket] the client socket
    # @param response [String] headers already serialized, to be written before the body
    # @param body_array [Array<String>] the response body chunks
    # @param use_chunked [Boolean] whether to use chunked transfer encoding
    # @return [void]
    # @raise [TypeError] if any chunk is not a String
    #
    # @rbs (TCPSocket socket, String response, Array[String] body_array, bool use_chunked) -> void
    def write_multiple_chunks(socket, response, body_array, use_chunked)
      if use_chunked
        buffer = response
        body_array.each do |chunk|
          raise TypeError, "body must yield String values" unless chunk.is_a?(String)

          HttpParser.chunked_encode(buffer, chunk)
          if buffer.bytesize >= CHUNKED_WRITE_THRESHOLD
            socket_write(socket, buffer)
            buffer = +""
          end
        end
        buffer << CHUNKED_TERMINATOR
        socket_write(socket, buffer)
      else
        body_array.each do |chunk|
          raise TypeError, "body must yield String values" unless chunk.is_a?(String)
        end
        socket_writev(socket, [response, *body_array])
      end
    end

    # Writes a generic enumerable body to the socket.
    #
    # @param socket [TCPSocket] the client socket
    # @param response [String] headers already serialized, to be written before the body
    # @param body [Object] any object responding to each
    # @param use_chunked [Boolean] whether to use chunked transfer encoding
    # @param content_length [Integer, nil] the declared response length, when known
    # @return [void]
    # @raise [TypeError] if any yielded chunk is not a String
    #
    # @rbs (TCPSocket socket, String response, untyped body, bool use_chunked, Integer? content_length) -> void
    def write_enumerable_body(socket, response, body, use_chunked, content_length)
      if use_chunked
        socket_write(socket, response)
        buffer = +""
        body.each do |chunk|
          raise TypeError, "body must yield String values" unless chunk.is_a?(String)

          buffer.clear
          HttpParser.chunked_encode(buffer, chunk)
          socket_write(socket, buffer) unless buffer.empty?
        end
        socket_write(socket, CHUNKED_TERMINATOR)
      else
        socket_write(socket, response)
        remaining = content_length
        body.each do |chunk|
          raise TypeError, "body must yield String values" unless chunk.is_a?(String)

          if remaining
            socket_write(socket, chunk.byteslice(0, remaining))
            remaining -= chunk.bytesize
            raise Http::WriteError if remaining.negative?
          else
            socket_write(socket, chunk)
          end
        end
        raise Http::WriteError if remaining && remaining.positive?
      end
    end

    # Writes response bytes within the configured write timeout.
    #
    # @param socket [TCPSocket] the socket to write to
    # @param string [String] the data to write
    # @return [void]
    # @raise [Http::WriteError] if the socket is not writable within the timeout or raises IOError
    #
    # @rbs (TCPSocket socket, String string) -> void
    def socket_write(socket, string)
      Http.socket_write(socket, string, timeout: @write_timeout)
    end

    # Writes response buffers in order within the configured write timeout.
    #
    # @param socket [TCPSocket] the socket to write to
    # @param strings [Array<String>] the buffers to write in order
    # @return [void]
    # @raise [Http::WriteError] if the socket is not writable within the timeout or raises IOError
    #
    # @rbs (TCPSocket socket, Array[String] strings) -> void
    def socket_writev(socket, strings)
      Http.socket_writev(socket, strings, timeout: @write_timeout)
    end

    # Writes a completed request to the access log.
    #
    # @param env [Hash] the Rack environment
    # @param status [Integer] the response status code
    # @param size [String] the response body size in bytes, or `-` if unknown
    # @param remote_addr [String] the client IP address
    # @return [void]
    #
    # @rbs (Hash[String, untyped] env, Integer status, String size, String remote_addr) -> void
    def write_access_log(env, status, size, remote_addr)
      Http.write_access_log(@access_log_io, env, status, size, remote_addr)
    end

    # Returns the response body size as a String for the access log, taken
    # from the `content-length` header when set, computed from the body
    # otherwise, or `-` when the size cannot be determined upfront.
    #
    # @param headers [Hash] the response headers
    # @param body [Object] the response body
    # @return [String]
    #
    # @rbs (Hash[String, String | Array[String]] headers, untyped body) -> String
    def response_size(headers, body)
      headers[Rack::CONTENT_LENGTH] || calculate_content_length(body)&.to_s || "-"
    end

    if Socket.const_defined?(:TCP_CORK)
      # Enables `TCP_CORK` on the socket to batch outgoing packets into
      # fewer segments. Linux-only; a no-op elsewhere.
      #
      # @param socket [TCPSocket] the socket to cork
      # @return [void]
      #
      # @rbs (TCPSocket socket) -> void
      def cork_socket(socket)
        socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_CORK, 1) if socket.is_a?(TCPSocket)
      end

      # Disables `TCP_CORK` on the socket, flushing any buffered packets.
      # Linux-only; a no-op elsewhere.
      #
      # @param socket [TCPSocket] the socket to uncork
      # @return [void]
      #
      # @rbs (TCPSocket socket) -> void
      def uncork_socket(socket)
        socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_CORK, 0) if socket.is_a?(TCPSocket)
      end
    else
      def cork_socket(socket); end

      def uncork_socket(socket); end
    end
  end
end
