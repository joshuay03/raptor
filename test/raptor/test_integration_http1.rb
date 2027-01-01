# frozen_string_literal: true

require "test_helper"

require "digest"

module Raptor
  class TestIntegrationHttp1 < IntegrationTestCase
    parallelize_me!

    def test_basic_http_request_response_cycle
      with_server do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal 200, response.code.to_i
        assert_equal "Hello, World!", response.body
        assert_equal "text/plain", response["content-type"]
        assert_in_delta Time.now.to_i, Time.httpdate(response["date"]).to_i, scaled_timeout(5)
      end
    end

    def test_preserves_application_date_header
      date = "Wed, 02 Dec 2026 01:02:03 GMT"
      @options[:app] = proc { |_env| [200, { "date" => date }, ["hello"]] }

      with_server do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal date, response["date"]
      end
    end

    def test_unix_socket_binding
      socket_path = "/tmp/raptor_test_unix_#{Process.pid}.sock"
      File.delete(socket_path) rescue nil

      with_unix_server(socket_path) do
        response = raw_unix_request(socket_path, "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")

        assert_match(/200 OK/, response)
        assert_match(/Hello, World!/, response)
      end
    end

    def test_request_method
      with_server("request_method.ru") do |uri|
        response = Net::HTTP.post(uri, "data")

        assert_equal 200, response.code.to_i
        assert_equal "POST", response.body
      end
    end

    def test_query_request_method
      with_server("request_method.ru") do |uri|
        response = raw_request(
          uri,
          "QUERY /search HTTP/1.1\r\n" \
          "Host: #{uri.host}:#{uri.port}\r\n" \
          "Content-Length: 5\r\n" \
          "Connection: close\r\n\r\nhello"
        )

        assert_match(/200 OK/, response)
        assert_match(/QUERY/, response)
      end
    end

    def test_path_info
      with_server("path_info.ru") do |uri|
        uri.path = "/foo/bar"
        response = Net::HTTP.get_response(uri)

        assert_equal 200, response.code.to_i
        assert_equal "/foo/bar", response.body
      end
    end

    def test_absolute_uri_populates_path_info
      with_server("path_info.ru") do |uri|
        response = raw_request(
          uri,
          "GET http://#{uri.host}:#{uri.port}/foo/bar HTTP/1.1\r\n" \
          "Host: #{uri.host}:#{uri.port}\r\n" \
          "Connection: close\r\n\r\n"
        )

        assert_match(/200 OK/, response)
        assert_match(%r{/foo/bar\z}, response)
      end
    end

    def test_absolute_uri_overrides_host_and_preserves_path_and_query
      @options[:app] = proc do |env|
        values = [Rack::HTTP_HOST, Rack::SERVER_NAME, Rack::SERVER_PORT, Rack::PATH_INFO, Rack::QUERY_STRING]
        [200, {}, [env.values_at(*values).join("|")]]
      end

      with_server do |uri|
        {
          "http://target.example:8080/a%2Fb?x=1" => "target.example:8080|target.example|#{uri.port}|/a%2Fb|x=1",
          "http://target.example?x=1" => "target.example|target.example|#{uri.port}|/|x=1",
          "HTTPS://[::1]/x" => "[::1]|[::1]|#{uri.port}|/x|"
        }.each do |target, expected|
          response = raw_request(uri, "GET #{target} HTTP/1.1\r\nHost: other.example:1234\r\nConnection: close\r\n\r\n")

          assert_match(%r{\AHTTP/1.1 200 }, response)
          assert_equal expected, response.split("\r\n\r\n", 2).last
        end
      end
    end

    def test_invalid_request_targets_are_rejected_before_pipeline
      with_server do |uri|
        ["*", "example.com:443", "/a%zz", "/?q=%zz", "/a\\b", "/a#b", "/?q=a#b",
          "http://example.com/a#b", "ftp://example.com/x", "http://:80/x",
          "http://a@b@example.com/x", "http://user%zz@example.com/x", "/caf\xC3\xA9"].each do |target|
          response = with_timeout do
            raw_request(uri, "GET #{target} HTTP/1.1\r\nHost: localhost\r\n\r\n" \
              "GET /next HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
          end

          assert_match(%r{\AHTTP/1.1 400 }, response)
          refute_includes response, "200 OK"
        end
      end
    end

    def test_options_asterisk_preserves_path_info
      with_server("path_info.ru") do |uri|
        response = raw_request(uri, "OPTIONS * HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")

        assert_match(%r{\AHTTP/1.1 200 }, response)
        assert_equal "*", response.split("\r\n\r\n", 2).last
      end
    end

    def test_query_string_with_parameters
      with_server("query_string.ru") do |uri|
        uri.query = "foo=bar&baz=qux"
        response = Net::HTTP.get_response(uri)

        assert_equal 200, response.code.to_i
        assert_equal "foo=bar&baz=qux", response.body
      end
    end

    def test_query_string_empty_when_none_provided
      with_server("query_string.ru") do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal 200, response.code.to_i
        assert_equal "", response.body
      end
    end

    def test_rack_version_present
      with_server("rack_version.ru") do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal 200, response.code.to_i
        refute_empty response.body
        assert_match(/\d/, response.body)
      end
    end

    def test_server_software_present
      with_server("server_software.ru") do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal 200, response.code.to_i
        assert_equal "Raptor/#{Raptor::VERSION}", response.body
      end
    end

    def test_version_header_is_independent_of_server_protocol
      with_server("http_version.ru") do |uri|
        Net::HTTP.start(uri.host, uri.port) do |http|
          request = Net::HTTP::Get.new(uri)
          request["Version"] = "8.1.1"
          response = http.request(request)

          assert_equal 200, response.code.to_i
          assert_equal "HTTP/1.1|8.1.1", response.body

          response = http.get("/")
          assert_equal 200, response.code.to_i
          assert_equal "HTTP/1.1|absent", response.body
        end
      end
    end

    def test_server_name_and_port_present
      with_server("server_name_port.ru") do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal 200, response.code.to_i
        assert_match(/\S+:\d+/, response.body)
      end
    end

    def test_remote_addr_present
      with_server("remote_addr.ru") do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal 200, response.code.to_i
        assert_equal "127.0.0.1", response.body
      end
    end

    def test_rack_is_hijack_present
      with_server("rack_is_hijack.ru") do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal 200, response.code.to_i
      end
    end

    def test_http_headers_prefixed
      with_server("http_headers.ru") do |uri|
        response = Net::HTTP.start(uri.host, uri.port) do |http|
          request = Net::HTTP::Get.new(uri)
          request["User-Agent"] = "TestAgent/1.0"
          http.request(request)
        end

        assert_equal 200, response.code.to_i
        assert_equal "TestAgent/1.0", response.body
      end
    end

    def test_x_forwarded_proto_promotes_to_https
      with_server("forwarded_proto.ru") do |uri|
        response = Net::HTTP.start(uri.host, uri.port) do |http|
          request = Net::HTTP::Get.new(uri)
          request["X-Forwarded-Proto"] = "https"
          request["Host"] = "example.com"
          http.request(request)
        end

        assert_equal "https|#{uri.port}", response.body
      end
    end

    def test_forwarded_proto_ignores_underscore_alias_on_keepalive_connections
      with_server("forwarded_proto.ru") do |uri|
        fields = ["X_Forwarded_Proto: http", "X-Forwarded-Proto: https"]
        requests = [fields, fields.reverse].each_with_index.map do |headers, index|
          close = index == 1 ? "Connection: close\r\n" : ""
          "GET / HTTP/1.1\r\nHost: example.com\r\n#{headers.join("\r\n")}\r\n#{close}\r\n"
        end
        response = raw_request(uri, requests.join)

        assert_equal 2, response.scan("HTTP/1.1 200 OK").length
        assert_equal 2, response.scan("https|#{uri.port}").length
        refute_includes response, "http|80"
      end
    end

    def test_x_forwarded_scheme_promotes_to_https
      with_server("forwarded_proto.ru") do |uri|
        response = Net::HTTP.start(uri.host, uri.port) do |http|
          request = Net::HTTP::Get.new(uri)
          request["X-Forwarded-Scheme"] = "https"
          request["Host"] = "example.com"
          http.request(request)
        end

        assert_equal "https|#{uri.port}", response.body
      end
    end

    def test_x_forwarded_ssl_promotes_to_https
      with_server("forwarded_proto.ru") do |uri|
        response = Net::HTTP.start(uri.host, uri.port) do |http|
          request = Net::HTTP::Get.new(uri)
          request["X-Forwarded-Ssl"] = "on"
          request["Host"] = "example.com"
          http.request(request)
        end

        assert_equal "https|#{uri.port}", response.body
      end
    end

    def test_x_forwarded_proto_takes_first_value_from_proxy_chain
      with_server("forwarded_proto.ru") do |uri|
        response = Net::HTTP.start(uri.host, uri.port) do |http|
          request = Net::HTTP::Get.new(uri)
          request["X-Forwarded-Proto"] = "https, http"
          request["Host"] = "example.com"
          http.request(request)
        end

        assert_equal "https|#{uri.port}", response.body
      end
    end

    def test_rack_input_with_post_body
      with_server("rack_input.ru") do |uri|
        body = "request body data"
        [" ", "\t "].each do |whitespace|
          response = raw_request(
            uri,
            "POST / HTTP/1.1\r\nHost:#{whitespace}localhost#{whitespace}\r\n" \
            "Content-Length:#{whitespace}#{body.bytesize}#{whitespace}\r\nConnection: close\r\n\r\n#{body}"
          )

          assert_match(%r{\AHTTP/1\.1 200 }, response)
          assert_equal body, response.split("\r\n\r\n", 2).last
        end
      end
    end

    def test_rack_input_uses_stringio_below_spool_threshold
      with_server("rack_input_class.ru") do |uri|
        response = Net::HTTP.post(uri, "small body")

        assert_equal "StringIO", response.body
      end
    end

    def test_rack_input_uses_tempfile_above_spool_threshold
      @options[:connection] = @options[:connection].merge(body_spool_threshold: 4)

      with_server("rack_input_class.ru") do |uri|
        response = Net::HTTP.post(uri, "body larger than four bytes")

        assert_equal "Tempfile", response.body
      end
    end

    def test_chunked_request_body_decoded
      with_server("rack_input.ru") do |uri|
        response = raw_request(
          uri,
          "POST / HTTP/1.1\r\n" \
          "Host: #{uri.host}:#{uri.port}\r\n" \
          "Transfer-Encoding: chunked\r\n" \
          "Connection: close\r\n\r\n" \
          "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
        )

        assert_match(/200 OK/, response)
        assert_match(/hello world/, response)
      end
    end

    def test_fragmented_uploads_preserve_content_and_rewind_at_spool_boundary
      @options[:connection] = @options[:connection].merge(body_spool_threshold: 65_536)
      @options[:app] = proc do |env|
        input = env[Rack::RACK_INPUT]
        value = input.read
        input.rewind
        [200, {}, ["#{input.class}|#{value.bytesize}|#{input.read == value}|#{Digest::SHA256.hexdigest(value)}|#{env['CONTENT_LENGTH']}"]]
      end

      with_server do |uri|
        socket = nil
        [65_535, 65_536, 65_537, 524_288].each do |size|
          body = ("0123456789abcdefghijklmnopqrstuvwxyz" * (size / 36 + 1)).byteslice(0, size)
          [false, true].each do |chunked|
            socket = TCPSocket.new(uri.host, uri.port)
            framing = chunked ? "Transfer-Encoding: chunked" : "Content-Length: #{size}"
            socket.write("POST / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n#{framing}\r\n\r\n")
            "#{size.to_s(16)};name=value\r\n".each_byte { |byte| socket.write(byte.chr) } if chunked
            remaining = size
            while remaining.positive?
              length = [remaining, 4093].min
              socket.write(body.byteslice(size - remaining, length))
              remaining -= length
            end
            "\r\n0\r\nChecksum: ignored\r\n\r\n".each_byte { |byte| socket.write(byte.chr) } if chunked
            response = with_timeout { socket.read }
            expected_class = size > 65_536 ? "Tempfile" : "StringIO"

            assert_match(/200 OK/, response)
            assert_equal "#{expected_class}|#{size}|true|#{Digest::SHA256.hexdigest(body)}|#{chunked ? '' : size}", response.split("\r\n\r\n", 2).last
            socket.close
          end
        end
      ensure
        socket&.close
      end
    end

    def test_unfinished_upload_spools_before_completion_and_disconnect_removes_it
      @options[:connection] = @options[:connection].merge(body_spool_threshold: 4096)
      marker = "raptor-upload-#{Process.pid}-#{object_id}"

      with_server do |uri|
        socket = nil
        [false, true].each do |chunked|
          socket = TCPSocket.new(uri.host, uri.port)
          framing = chunked ? "Transfer-Encoding: chunked" : "Content-Length: 1048576"
          socket.write("POST / HTTP/1.1\r\nHost: localhost\r\n#{framing}\r\n\r\n")
          socket.write("100000\r\n") if chunked
          socket.write(marker + "x" * 131_072)
          path = wait_for_spooled_body(marker, min_size: 65_536)

          assert_operator File.size(path), :>=, 65_536
          refute socket.wait_readable(0)
          socket.close
          wait_until { !File.exist?(path) }
          refute File.exist?(path)
        end
      ensure
        socket&.close
      end
    end

    def test_rejected_chunked_uploads_remove_spooled_bodies
      @options[:connection] = @options[:connection].merge(
        body_spool_threshold: 4096,
        max_body_size: 262_144,
        chunk_data_timeout: scaled_timeout(1)
      )
      marker = "raptor-rejected-upload-#{Process.pid}-#{object_id}"

      with_server do |uri|
        socket = nil
        [["invalid\r\n", 400], ["40001\r\n", 413], [nil, 408]].each do |ending, status|
          socket = TCPSocket.new(uri.host, uri.port)
          bytes = marker + "x" * 131_072
          socket.write("POST / HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n#{bytes.bytesize.to_s(16)}\r\n#{bytes}\r\n")
          path = wait_for_spooled_body(marker)
          socket.write(ending) if ending
          response = with_timeout { socket.read }

          assert_match(/HTTP\/1.1 #{status}/, response)
          wait_until { !File.exist?(path) }
          refute File.exist?(path)
          socket.close
        end
      ensure
        socket&.close
      end
    end

    def test_chunked_request_body_decoded_case_insensitively
      with_server("rack_input.ru") do |uri|
        response = raw_request(
          uri,
          "POST / HTTP/1.1\r\n" \
          "Host: #{uri.host}:#{uri.port}\r\n" \
          "Transfer-Encoding: Chunked\r\n" \
          "Connection: close\r\n\r\n" \
          "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
        )

        assert_match(/200 OK/, response)
        assert_match(/hello world/, response)
      end
    end

    def test_chunked_request_body_decoded_with_trailer_section
      with_server("rack_input.ru") do |uri|
        response = raw_request(
          uri,
          "POST / HTTP/1.1\r\n" \
          "Host: #{uri.host}:#{uri.port}\r\n" \
          "Transfer-Encoding: chunked\r\n" \
          "Connection: close\r\n\r\n" \
          "5\r\nhello\r\n6\r\n world\r\n0\r\nX-Trailer: yes\r\n\r\n"
        )

        assert_match(/200 OK/, response)
        assert_match(/hello world/, response)
      end
    end

    def test_expect_100_continue_sent_before_body
      with_server("rack_input.ru") do |uri|
        ["100-continue", ", 100-Continue", "100-continue\r\nExpect: 100-continue"].each do |expect|
          socket = TCPSocket.new(uri.host, uri.port)
          socket.write(
            "POST / HTTP/1.1\r\n" \
            "Host: #{uri.host}:#{uri.port}\r\n" \
            "Content-Length: 5\r\n" \
            "Expect: #{expect}\r\n" \
            "Connection: close\r\n\r\n"
          )

          expected = Http1::CONTINUE_RESPONSE
          assert_equal expected, with_timeout { socket.read(expected.bytesize) }

          socket.write("hello")
          response = with_timeout { socket.read }

          assert_match(%r{\AHTTP/1\.1 200}, response)
          assert_includes response, "hello"
        ensure
          socket&.close
        end
      end
    end

    def test_expect_100_continue_ignored_for_http10
      with_server("rack_input.ru") do |uri|
        response = raw_request(
          uri,
          "POST / HTTP/1.0\r\n" \
          "Host: #{uri.host}:#{uri.port}\r\n" \
          "Content-Length: 5\r\n" \
          "Expect: 100-continue\r\n" \
          "Connection: close\r\n\r\nhello"
        )

        refute_match(/100 Continue/, response)
        assert_match(%r{\AHTTP/1\.[01] 200}, response)
        assert_includes response, "hello"
      end
    end

    def test_max_body_size_returns_413
      @options[:connection] = @options[:connection].merge(max_body_size: 5)
      @options[:error_response] = proc { [599, {}, ["replacement"]] }

      with_server("rack_input.ru") do |uri|
        response = Net::HTTP.post(uri, "this body is well over five bytes")

        assert_equal 413, response.code.to_i
      end
    end

    def test_head_request_returns_no_body
      with_server("head_request.ru") do |uri|
        response = Net::HTTP.start(uri.host, uri.port) do |http|
          http.head(uri.path)
        end

        assert_equal 200, response.code.to_i
        assert_equal "text/plain", response["content-type"]
        assert_equal "12", response["content-length"]
        assert_empty response.body.to_s
      end
    end

    def test_head_omits_unknown_content_length_without_enumerating_body
      @options[:app] = proc do |env|
        body = Enumerator.new do |stream|
          raise "HEAD must not enumerate the body" if env[Rack::REQUEST_METHOD] == "HEAD"

          stream << "hello"
        end
        [200, {}.freeze, body]
      end

      with_server do |uri|
        response = Net::HTTP.start(uri.host, uri.port) { |http| http.head("/") }

        assert_equal "200", response.code
        assert_nil response["content-length"]
        assert_nil response.body
      end
    end

    def test_corrects_known_response_length_before_processing_pipeline
      @options[:app] = proc do |env|
        body = env[Rack::PATH_INFO] == "/first" ? "hello" : "second"
        [200, { "content-length" => ["2"] }, [body]]
      end

      with_server do |uri|
        response = raw_request(uri, "GET /first HTTP/1.1\r\nHost: localhost\r\n\r\n" \
          "GET /second HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")

        assert_match(/content-length: 5\r\n/i, response)
        assert_match(/\r\n\r\nhelloHTTP\/1.1 200 OK/, response)
        assert_match(/content-length: 6\r\n/i, response)
        assert_match(/\r\n\r\nsecond\z/, response)
      end
    end

    def test_closes_mismatched_enumerable_responses_without_processing_pipeline
      @options[:on_error] = proc { |_env, _error| }
      @options[:app] = proc do |env|
        length = env[Rack::PATH_INFO] == "/short" ? "10" : "3"
        [200, { "content-length" => length }, ["hello"].each]
      end

      with_server do |uri|
        { "/short" => "hello", "/long" => "hel" }.each do |path, body|
          response = with_timeout do
            raw_request(uri, "GET #{path} HTTP/1.1\r\nHost: localhost\r\n\r\n" \
              "GET /next HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
          end

          assert_equal 1, response.scan("HTTP/1.1").size
          assert_equal body, response.split("\r\n\r\n", 2).last
        end
      end
    end

    def test_strips_forbidden_framing_headers_from_no_content_responses
      @options[:app] = proc do |_env|
        [204, { "content-length" => "5", "transfer-encoding" => "chunked" }, ["hello"]]
      end

      with_server do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal "204", response.code
        assert_nil response["content-length"]
        assert_nil response["transfer-encoding"]
        assert_nil response.body
      end
    end

    def test_reset_content_has_zero_length_before_processing_pipeline
      @options[:app] = proc do |env|
        if env[Rack::PATH_INFO] == "/reset"
          [205, { "content-length" => "5", "transfer-encoding" => "chunked" }, ["hello"]]
        else
          [200, {}, ["after"]]
        end
      end

      with_server do |uri|
        response = with_timeout do
          raw_request(uri, "GET /reset HTTP/1.1\r\nHost: localhost\r\n\r\n" \
            "GET /after HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
        end
        head, rest = response.split("\r\n\r\n", 2)

        assert_match(%r{\AHTTP/1.1 205 }, head)
        assert_match(/\r\ncontent-length: 0\r\n/i, "#{head}\r\n")
        refute_match(/transfer-encoding/i, head)
        assert_match(%r{\AHTTP/1.1 200 }, rest)
        assert_equal "after", rest.split("\r\n\r\n", 2).last
      end
    end

    def test_preserves_not_modified_representation_length
      @options[:app] = proc { |_env| [304, { "content-length" => "5" }, []] }

      with_server do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal "304", response.code
        assert_equal "5", response["content-length"]
        assert_nil response.body
      end
    end

    def test_array_body_with_multiple_chunks
      with_server("array_body.ru") do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal 200, response.code.to_i
        assert_equal "Hello, World!", response.body
        assert_equal 13, response["content-length"].to_i
      end
    end

    def test_enumerable_body
      with_server("enumerable_body.ru") do |uri|
        Net::HTTP.start(uri.host, uri.port) do |http|
          closed_before = http.get("/closed").body.to_i
          response = http.get("/")

          assert_equal 200, response.code.to_i
          assert_equal "Chunk by chunk", response.body
          assert_equal closed_before + 1, http.get("/closed").body.to_i
        end
      end
    end

    def test_http10_unknown_length_response_closes_despite_keepalive_request
      with_server("enumerable_body.ru") do |uri|
        response = with_timeout do
          raw_request(uri, "GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n")
        end

        assert_match(/connection: close\r\n/i, response)
        refute_match(/transfer-encoding:/i, response)
        assert_match(/\r\n\r\nChunk by chunk\z/, response)
      end
    end

    def test_callable_only_body
      with_server("enumerable_body.ru") do |uri|
        response = with_timeout do
          raw_request(uri, "GET /stream HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
        end

        assert_match(%r{\AHTTP/1.1 200 OK}, response)
        assert_equal "Streamed body", response.split("\r\n\r\n", 2).last
      end
    end

    def test_file_body_via_to_path
      file = Tempfile.new(["test", ".txt"])
      file.write("File content here")
      file.close

      with_server("file_body.ru", file_path: file.path) do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal 200, response.code.to_i
        assert_equal "File content here", response.body
        assert_equal 17, response["content-length"].to_i
      end
    ensure
      file&.unlink
    end

    def test_detached_response
      with_server("detached_body.ru") do |uri|
        response = raw_request(
          uri,
          "GET / HTTP/1.1\r\n" \
          "Host: #{uri.host}:#{uri.port}\r\n" \
          "Connection: close\r\n\r\n"
        )

        assert_match(/transfer-encoding: chunked/i, response)
        assert_includes response, "5\r\nfirst\r\n7\r\n second\r\n"
        assert_includes response, "0\r\nx-stream-status: complete\r\n\r\n"
      end
    end

    def test_detached_response_for_http10
      with_server("detached_body.ru") do |uri|
        response = raw_request(uri, "GET / HTTP/1.0\r\nHost: #{uri.host}:#{uri.port}\r\n\r\n")

        assert_match(%r{\AHTTP/1\.0 200}, response)
        refute_match(/transfer-encoding/i, response)
        assert_match(/\r\n\r\nfirst second\z/, response)
      end
    end

    def test_detached_responses_on_persistent_connection
      with_server("detached_body.ru") do |uri|
        socket = TCPSocket.new(uri.host, uri.port)
        socket.write("GET /first HTTP/1.1\r\nHost: #{uri.host}:#{uri.port}\r\n\r\n")
        response = +""
        with_timeout do
          response << socket.readpartial(1024) until response.include?("\r\n\r\n")
        end
        socket.write("GET /second HTTP/1.1\r\nHost: #{uri.host}:#{uri.port}\r\nConnection: close\r\n\r\n")
        response << with_timeout { socket.read }

        assert_equal 2, response.scan(%r{HTTP/1\.1 200}).size
        assert_equal 2, response.scan("5\r\nfirst\r\n7\r\n second\r\n").size
      ensure
        socket&.close
      end
    end

    def test_status_204_has_no_content_type
      with_server("status_204.ru") do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal 204, response.code.to_i
        assert_nil response["content-type"]
        assert_empty response.body.to_s
      end
    end

    def test_status_204_has_no_content_length
      with_server("status_204.ru") do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal 204, response.code.to_i
        assert_nil response["content-length"]
      end
    end

    def test_status_304_has_no_content_type
      with_server("status_304.ru") do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal 304, response.code.to_i
        assert_nil response["content-type"]
        assert_empty response.body.to_s
      end
    end

    def test_status_304_has_no_content_length
      with_server("status_304.ru") do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal 304, response.code.to_i
        assert_nil response["content-length"]
      end
    end

    def test_multiple_header_values
      with_server("multiple_headers.ru") do |uri|
        response = Net::HTTP.get_response(uri)
        cookies = response.get_fields("set-cookie")

        assert_equal 200, response.code.to_i
        assert_equal 2, cookies.length
        assert_includes cookies, "cookie1=value1"
        assert_includes cookies, "cookie2=value2"
      end
    end

    def test_newline_joined_header_values
      with_server("newline_joined_headers.ru") do |uri|
        response = Net::HTTP.get_response(uri)
        cookies = response.get_fields("set-cookie")

        assert_equal 200, response.code.to_i
        assert_equal 2, cookies.length
        assert_includes cookies, "cookie1=value1"
        assert_includes cookies, "cookie2=value2"
      end
    end

    def test_rack_headers_not_sent_to_client
      with_server("rack_header_filtering.ru") do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal 200, response.code.to_i
        assert_nil response["rack.custom"]
        assert_nil response["status"]
      end
    end

    def test_partial_hijack_response
      with_server("hijack.ru") do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal 200, response.code.to_i
        assert_equal "hijacked body", response.body
      end
    end

    def test_protocol_upgrade_preserves_handshake_and_hands_over_socket
      @options[:app] = proc do |env|
        next [200, {}, []] if env[Rack::PATH_INFO] == "/"

        hijack = proc do |socket|
          socket.write(socket.read(4).upcase)
          socket.close
        end

        [101, { "connection" => "keep-alive", "upgrade" => "CuStOm/2", "content-length" => "5",
          Rack::RACK_HIJACK => hijack }, ["hello"]]
      end

      with_server do |uri|
        socket = TCPSocket.new(uri.host, uri.port)
        socket.write("GET /upgrade HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive, UpGrAdE\r\nUpgrade: other, CUSTOM/2\r\n\r\n")
        head = with_timeout { socket.gets("\r\n\r\n") }

        assert_match(%r{\AHTTP/1.1 101 }, head)
        assert_match(/\r\nconnection: upgrade\r\n/i, head)
        assert_match(%r{\r\nupgrade: CuStOm/2\r\n}, head)
        refute_match(/content-length|transfer-encoding/i, head)

        socket.write("ping")
        assert_equal "PING", with_timeout { socket.read }
      ensure
        socket&.close
      end
    end

    def test_invalid_protocol_upgrades_return_500_and_close_without_handoff
      @options[:on_error] = proc { |_env, _error| }
      @options[:app] = proc do |env|
        next [200, {}, []] if env[Rack::PATH_INFO] == "/"

        hijack = proc do |socket|
          socket.write("hijacked")
          socket.close
        end
        headers = { "upgrade" => "custom", Rack::RACK_HIJACK => hijack }
        case env[Rack::PATH_INFO]
        when "/no-hijack" then headers.delete(Rack::RACK_HIJACK)
        when "/no-upgrade" then headers.delete("upgrade")
        when "/unoffered" then headers["upgrade"] = "other"
        when "/unoffered-layer" then headers["upgrade"] = ["custom", "other"]
        when "/version" then headers["upgrade"] = "custom/V1"
        end

        [101, headers, []]
      end

      with_server do |uri|
        {
          "/no-hijack" => ["HTTP/1.1", "Connection: upgrade\r\nUpgrade: custom"],
          "/no-upgrade" => ["HTTP/1.1", "Connection: upgrade\r\nUpgrade: custom"],
          "/unoffered" => ["HTTP/1.1", "Connection: upgrade\r\nUpgrade: custom"],
          "/unoffered-layer" => ["HTTP/1.1", "Connection: upgrade\r\nUpgrade: custom"],
          "/version" => ["HTTP/1.1", "Connection: upgrade\r\nUpgrade: custom/v1"],
          "/http10" => ["HTTP/1.0", "Connection: upgrade\r\nUpgrade: custom"],
          "/no-offer" => ["HTTP/1.1", "Connection: upgrade"],
          "/no-connection" => ["HTTP/1.1", "Upgrade: custom"]
        }.each do |path, (protocol, fields)|
          response = with_timeout do
            raw_request(uri, "GET #{path} #{protocol}\r\nHost: localhost\r\n#{fields}\r\n\r\n" \
              "GET /after HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
          end

          assert_match(%r{\AHTTP/1\.[01] 500 }, response)
          assert_equal 1, response.scan(%r{HTTP/1\.[01] \d{3} }).size
          refute_includes response, "hijacked"
          assert_match(/\r\nconnection: close\r\n/i, response)
        end
      end
    end

    def test_full_hijack_response
      with_server("full_hijack.ru") do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal 200, response.code.to_i
        assert_equal "hijacked full!", response.body
      end
    end

    def test_connect_response_has_no_http_body_framing
      @options[:app] = proc do |env|
        next [200, {}, []] unless env[Rack::REQUEST_METHOD] == "CONNECT"

        body = case env[Rack::HTTP_HOST]
        when "array"
          ["tunnel", " bytes"]
        when "enumerable"
          ["tunnel", " bytes"].each
        when "detached"
          DetachedBody.new.on_open do |stream|
            stream.try_write("tunnel bytes")
            stream.close
          end
        end
        [200, { "content-length" => "999", "transfer-encoding" => "chunked" }, body]
      end

      with_server do |uri|
        ["array", "enumerable", "detached"].each do |kind|
          response = with_timeout do
            raw_request(uri, "CONNECT example.com:443 HTTP/1.1\r\nHost: #{kind}\r\n\r\n")
          end
          head, body = response.split("\r\n\r\n", 2)

          assert_match(%r{\AHTTP/1.1 200 }, head)
          refute_match(/content-length|transfer-encoding/i, head)
          assert_equal "tunnel bytes", body
        end
      end
    end

    def test_connect_partial_hijack_preserves_raw_socket_access
      @options[:app] = proc do |env|
        next [200, {}, []] unless env[Rack::REQUEST_METHOD] == "CONNECT"

        hijack = proc do |socket|
          socket.write(socket.read(4).upcase)
          socket.close
        end
        [200, { "content-length" => "999", Rack::RACK_HIJACK => hijack }, []]
      end

      with_server do |uri|
        socket = TCPSocket.new(uri.host, uri.port)
        socket.write("CONNECT example.com:443 HTTP/1.1\r\nHost: localhost\r\n\r\n")
        head = with_timeout { socket.gets("\r\n\r\n") }
        assert_match(%r{\AHTTP/1.1 200 }, head)
        refute_match(/content-length|transfer-encoding/i, head)

        socket.write("ping")
        assert_equal "PING", with_timeout { socket.read }
      ensure
        socket&.close
      end
    end

    def test_rejected_connect_closes_without_dispatching_pipeline
      @options[:app] = proc { |_env| [403, {}, ["refused"]] }

      with_server do |uri|
        response = with_timeout do
          raw_request(uri, "CONNECT example.com:443 HTTP/1.1\r\nHost: localhost\r\n\r\n" \
            "GET /after HTTP/1.1\r\nHost: localhost\r\n\r\n")
        end

        assert_equal 1, response.scan(%r{HTTP/1.1 403 }).size
        assert_match(/\r\nconnection: close\r\n/i, response)
        assert_equal "refused", response.split("\r\n\r\n", 2).last
      end
    end

    def test_connection_keepalive_header_on_http11
      with_server do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal "keep-alive", response["connection"]
      end
    end

    def test_connection_close_when_client_requests_close
      with_server do |uri|
        Net::HTTP.start(uri.host, uri.port) do |http|
          request = Net::HTTP::Get.new(uri)
          request["Connection"] = "close"
          response = http.request(request)

          assert_equal "close", response["connection"]
        end
      end
    end

    def test_keepalive_multiple_requests_on_same_connection
      with_server do |uri|
        Net::HTTP.start(uri.host, uri.port) do |http|
          3.times do
            response = http.get(uri.path)

            assert_equal 200, response.code.to_i
            assert_equal "Hello, World!", response.body
          end
        end
      end
    end

    def test_chunked_request_on_keepalive_connection
      with_server("rack_input.ru") do |uri|
        socket = TCPSocket.new(uri.host, uri.port)
        socket.write("GET / HTTP/1.1\r\nHost: #{uri.host}:#{uri.port}\r\n\r\n")
        first_response = +""
        with_timeout do
          first_response << socket.readpartial(1024) until first_response.end_with?("\r\n\r\n")
        end

        socket.write(
          "POST / HTTP/1.1\r\n" \
          "Host: #{uri.host}:#{uri.port}\r\n" \
          "Transfer-Encoding: chunked\r\n" \
          "Connection: close\r\n\r\n" \
          "5\r\nhello\r\n0\r\n\r\n"
        )
        response = with_timeout { socket.read }

        assert_match(/200 OK/, first_response)
        assert_match(/200 OK.*\r\n\r\nhello\z/m, response)
      ensure
        socket&.close
      end
    end

    def test_pipelined_requests_are_framed_separately
      with_server("rack_input.ru") do |uri|
        host = "Host: #{uri.host}:#{uri.port}\r\n"
        response = raw_request(
          uri,
          "POST / HTTP/1.1\r\n#{host}Content-Length: 5\r\n\r\nhello" \
          "POST / HTTP/1.1\r\n#{host}Transfer-Encoding: chunked\r\n\r\n5\r\nworld\r\n0\r\n\r\n" \
          "GET / HTTP/1.1\r\n#{host}Connection: close\r\n\r\n"
        )

        bodies = response.split(%r{HTTP/1\.1 200 OK\r\n}).drop(1).map { |part| part.split("\r\n\r\n", 2).last }

        assert_equal ["hello", "world", ""], bodies
      end
    end

    def test_http10_connection_defaults_to_close
      with_server do |uri|
        response = raw_request(uri, "GET / HTTP/1.0\r\nHost: #{uri.host}:#{uri.port}\r\n\r\n")

        assert_match(%r{HTTP/1\.0 200 OK}, response)
        assert_match(/connection: close/i, response)
      end
    end

    def test_http10_connection_keepalive_when_requested
      @options[:http1] = @options[:http1].merge(persistent_data_timeout: 1)

      with_server do |uri|
        response = raw_request(uri, "GET / HTTP/1.0\r\nHost: #{uri.host}:#{uri.port}\r\nConnection: keep-alive\r\n\r\n")

        assert_match(/connection: keep-alive/i, response)
      end
    end

    def test_connection_close_token_prevents_pipeline_dispatch
      @options[:app] = proc { |env| [200, {}, [env[Rack::PATH_INFO]]] }
      with_server do |uri|
        ["HTTP/1.1", "HTTP/1.0"].each do |protocol|
          ["keep-alive, close", "ClOsE,\tkeep-alive", "keep-alive\r\nConnection: close"].each do |value|
            request = "GET /first #{protocol}\r\nHost: localhost\r\nConnection: #{value}\r\n\r\n" \
              "GET /second #{protocol}\r\nHost: localhost\r\nConnection: close\r\n\r\n"
            response = with_timeout { raw_request(uri, request) }

            assert_equal 1, response.scan("200 OK").length
            assert_includes response, "/first"
            refute_includes response, "/second"
            assert_includes response, "connection: close"
          end
        end
      end
    end

    def test_connection_keepalive_token_does_not_confuse_close_substrings
      with_server do |uri|
        ["HTTP/1.1", "HTTP/1.0"].each do |protocol|
          request = "GET / #{protocol}\r\nHost: localhost\r\nConnection: x-close,\tKeEp-AlIvE \r\n\r\n" \
            "GET / #{protocol}\r\nHost: localhost\r\nConnection: close\r\n\r\n"
          response = with_timeout { raw_request(uri, request) }

          assert_equal 2, response.scan("200 OK").length
          assert_includes response, "connection: keep-alive"
        end
      end
    end

    def test_first_data_timeout_returns_408
      @options[:connection] = @options[:connection].merge(first_data_timeout: 1)

      with_server do |uri|
        socket = TCPSocket.new(uri.host, uri.port)
        response = with_timeout { socket.read }

        assert_match(/408 Request Timeout/, response)
      ensure
        socket&.close
      end
    end

    def test_app_error_returns_500
      with_server("error_500.ru") do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal 500, response.code.to_i
      end
    end

    def test_invalid_response_status_returns_500_before_output_starts
      @options[:on_error] = proc { |_env, _error| }
      @options[:app] = proc do |env|
        status = env[Rack::PATH_INFO] == "/" ? 200 : env[Rack::PATH_INFO].delete_prefix("/").to_i
        [status, {}, ["hello"]]
      end

      with_server do |uri|
        [99, 100, 103, 1000].each do |status|
          response = raw_request(uri, "GET /#{status} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")

          assert_match(%r{\AHTTP/1\.1 500 }, response)
          assert_empty response.split("\r\n\r\n", 2).last
        end
      end
    end

    def test_error_response_customizes_response_and_preserves_on_error
      reader, writer = IO.pipe
      @options[:on_error] = ->(env, error) { writer.puts("#{env[Rack::PATH_INFO]}:#{error.class}") }
      @options[:error_response] = proc do |env, error, status|
        [503, { "content-type" => "text/plain" }, ["#{env[Rack::PATH_INFO]} #{status} #{error.message}"]]
      end

      with_server("error_500.ru") do |uri|
        response = Net::HTTP.get_response(uri)

        result = with_timeout { reader.gets }

        assert_equal "/:RuntimeError\n", result
        assert_equal "503", response.code
        assert_equal "text/plain", response["content-type"]
        assert_equal "/ 500 something went wrong", response.body
        assert_nil Net::HTTP.start(uri.host, uri.port) { |http| http.head("/") }.body
      end
    ensure
      reader&.close
      writer&.close
    end

    def test_error_response_failure_or_nil_retains_default_response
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

      with_server("error_500.ru") do |uri|
        ["/nil", "/raises", "/invalid"].each do |path|
          response = Net::HTTP.get_response(URI.join(uri, path))

          assert_equal "500", response.code
          assert_equal "", response.body
        end

        response = raw_request(uri, "GET /stream HTTP/1.0\r\n\r\n")
        assert_match(/503 Service Unavailable/, response)
        assert_includes response, "partial"
        assert_equal 1, response.scan("HTTP/1.0").length
      end
    end

    def test_error_response_closes_the_body_when_preparation_fails
      reader, writer = IO.pipe
      body = Object.new
      body.define_singleton_method(:to_path) { raise "path unavailable" }
      body.define_singleton_method(:close) { writer.puts "closed" }
      @options[:app] = proc do |env|
        env[Rack::PATH_INFO] == "/" ? [200, {}, ["ready"]] : [200, {}, body]
      end
      @options[:on_error] = proc {}

      with_server do |uri|
        ["HTTP/1.0", "HTTP/1.1"].each do |version|
          response = with_timeout do
            raw_request(uri, "GET /file #{version}\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n")
          end

          assert_match(%r{\AHTTP/1\.[01] 500 }, response)
          assert_equal "closed\n", with_timeout { reader.gets }
        end
      end
    ensure
      reader&.close
      writer&.close
    end

    def test_error_response_does_not_replace_streamed_output
      body = proc do |stream|
        stream.write("partial")
        raise "stream failed"
      end
      @options[:app] = proc do |env|
        case env[Rack::PATH_INFO]
        when "/stream" then [200, {}, body]
        when "/hijack" then [200, { Rack::RACK_HIJACK => body }, []]
        else [200, {}, ["ready"]]
        end
      end
      @options[:error_response] = proc { [599, {}, ["replacement"]] }
      @options[:on_error] = proc {}

      with_server do |uri|
        ["/stream", "/hijack"].each do |path|
          response = with_timeout { raw_request(uri, "GET #{path} HTTP/1.0\r\n\r\n") }

          assert_match(%r{\AHTTP/1\.0 200 }, response)
          assert_equal "partial", response.split("\r\n\r\n", 2).last
        end
      end
    end

    def test_error_response_does_not_close_a_hijacked_connection
      reader, writer = IO.pipe
      hijacked = nil
      socket = nil
      @options[:threads] = @options[:max_threads] = 1
      @options[:on_error] = proc { |_env, error| writer.puts error.message }
      @options[:error_response] = proc { [599, {}, ["replacement"]] }
      @options[:app] = proc do |env|
        case env[Rack::PATH_INFO]
        when "/hijack"
          hijacked = env[Rack::RACK_HIJACK].call
          raise "handoff failed"
        when "/release"
          hijacked.write("HTTP/1.0 200 OK\r\nContent-Length: 5\r\n\r\nowned")
          hijacked.close
          [200, {}, ["released"]]
        else
          [200, {}, ["ready"]]
        end
      end

      with_server do |uri|
        socket = TCPSocket.new(uri.host, uri.port)
        socket.write("GET /hijack HTTP/1.0\r\n\r\n")
        assert_equal "handoff failed\n", with_timeout { reader.gets }
        assert_equal "released", Net::HTTP.get(URI.join(uri, "/release"))
        assert_equal "HTTP/1.0 200 OK\r\nContent-Length: 5\r\n\r\nowned", with_timeout { socket.read }
      end
    ensure
      socket&.close
      reader&.close
      writer&.close
    end

    def test_thread_locals_are_cleaned_by_default
      @options[:max_threads] = @options[:threads] = 1

      with_server("locals.ru") do |uri|
        Net::HTTP.get(URI.join(uri, "/set"))

        assert_equal '["fiber", nil, "storage"]', Net::HTTP.get(URI.join(uri, "/read"))
      end
    end

    def test_thread_local_cleaning_can_be_disabled
      @options[:max_threads] = @options[:threads] = 1
      @options[:clean_thread_locals] = false
      @options[:clean_fiber_locals] = true

      with_server("locals.ru") do |uri|
        Net::HTTP.get(URI.join(uri, "/set"))

        assert_equal '[nil, "thread", nil]', Net::HTTP.get(URI.join(uri, "/read"))
      end
    end

    def test_fiber_local_cleaning_can_be_enabled
      @options[:max_threads] = @options[:threads] = 1
      @options[:clean_fiber_locals] = true

      with_server("locals.ru") do |uri|
        Net::HTTP.get(URI.join(uri, "/set"))

        assert_equal "[nil, nil, nil]", Net::HTTP.get(URI.join(uri, "/read"))
      end
    end

    def test_too_long_uri_returns_400
      with_server do |uri|
        long_path = "/#{"a" * (13 * 1024)}"
        response = raw_request(uri, "GET #{long_path} HTTP/1.1\r\nHost: #{uri.host}:#{uri.port}\r\nConnection: close\r\n\r\n")

        assert_match(/400 Bad Request/, response)

        assert_equal 200, Net::HTTP.get_response(uri).code.to_i
      end
    end

    def test_too_long_uri_on_keepalive_returns_400
      with_server do |uri|
        socket = TCPSocket.new(uri.host, uri.port)
        long_path = "/#{"a" * (13 * 1024)}"
        socket.write("GET / HTTP/1.1\r\nHost: #{uri.host}:#{uri.port}\r\n\r\n")
        first_response = +""
        with_timeout do
          first_response << socket.readpartial(1024) until first_response.include?("Hello, World!")
        end

        socket.write("GET #{long_path} HTTP/1.1\r\nHost: #{uri.host}:#{uri.port}\r\nConnection: close\r\n\r\n")
        response = with_timeout { socket.read }

        assert_match(/200 OK/, first_response)
        assert_match(/400 Bad Request/, response)

        assert_equal 200, Net::HTTP.get_response(uri).code.to_i
      ensure
        socket&.close
      end
    end

    def test_too_long_uri_via_slow_path_returns_400
      with_server do |uri|
        socket = TCPSocket.new(uri.host, uri.port)
        socket.write("GET /aa")
        sleep 0.1
        socket.write("#{"a" * (13 * 1024)} HTTP/1.1\r\nHost: #{uri.host}:#{uri.port}\r\nConnection: close\r\n\r\n")
        response = with_timeout { socket.read }

        assert_match(/400 Bad Request/, response)

        assert_equal 200, Net::HTTP.get_response(uri).code.to_i
      ensure
        socket&.close
      end
    end

    def test_too_long_headers_returns_400
      with_server do |uri|
        big = "X" * 60_000
        response = raw_request(
          uri,
          "GET / HTTP/1.1\r\n" \
          "Host: #{uri.host}:#{uri.port}\r\n" \
          "Big1: #{big}\r\n" \
          "Big2: #{big}\r\n" \
          "Connection: close\r\n\r\n"
        )

        assert_match(/400 Bad Request/, response)
      end
    end

    def test_missing_host_returns_400
      @options[:error_response] = proc { [599, {}, ["replacement"]] }

      with_server do |uri|
        response = raw_request(
          uri,
          "GET / HTTP/1.1\r\n" \
          "Connection: close\r\n\r\n"
        )

        assert_match(/400 Bad Request/, response)
      end
    end

    def test_empty_host_returns_400
      with_server do |uri|
        ["", " ", " \t "].each do |value|
          response = raw_request(
            uri,
            "GET / HTTP/1.1\r\n" \
            "Host:#{value}\r\n" \
            "Connection: close\r\n\r\n"
          )

          assert_match(/400 Bad Request/, response)
        end
      end
    end

    def test_invalid_host_authorities_are_rejected
      with_server do |uri|
        ["user@example.com", "example.com/path", "example.com:abc", "[1::2::3]",
          "[1:2:3:4:5:6:7:8:9]", "[127.0.0.1]"].each do |host|
          response = raw_request(uri, "GET / HTTP/1.1\r\nHost: #{host}\r\nConnection: close\r\n\r\n")

          assert_match(%r{\AHTTP/1.1 400 }, response)
        end
      end
    end

    def test_host_ip_literals_retain_brackets_and_empty_port_uses_default
      with_server("server_name_port.ru") do |uri|
        {
          "[::1]:8080" => "[::1]:#{uri.port}",
          "[::ffff:192.0.2.1]:8081" => "[::ffff:192.0.2.1]:#{uri.port}",
          "[v1.fe80::a+en1]:8082" => "[v1.fe80::a+en1]:#{uri.port}",
          "example.com:" => "example.com:#{uri.port}"
        }.each do |host, expected|
          response = raw_request(uri, "GET / HTTP/1.1\r\nHost: #{host}\r\nConnection: close\r\n\r\n")

          assert_match(%r{\AHTTP/1.1 200 }, response)
          assert_equal expected, response.split("\r\n\r\n", 2).last
        end
      end
    end

    def test_unsupported_http_major_version_returns_505
      with_server do |uri|
        response = raw_request(uri, "GET / HTTP/2.0\r\nHost: localhost\r\nConnection: close\r\n\r\n")

        assert_match(%r{\AHTTP/1.1 505 }, response)
      end
    end

    def test_duplicate_host_returns_400
      with_server do |uri|
        response = raw_request(
          uri,
          "GET / HTTP/1.1\r\n" \
          "Host: a\r\n" \
          "Host: b\r\n" \
          "Connection: close\r\n\r\n"
        )

        assert_match(/400 Bad Request/, response)
      end
    end

    def test_content_type_underscore_alias_does_not_set_content_type
      @options[:app] = proc { |env| [200, {}, [env.fetch("CONTENT_TYPE", "absent")]] }

      with_server do |uri|
        response = raw_request(uri, "GET / HTTP/1.1\r\nHost: localhost\r\nContent_Type: forged\r\nConnection: close\r\n\r\n")

        assert_match(%r{\AHTTP/1.1 200 }, response)
        assert_equal "absent", response.split("\r\n\r\n", 2).last
      end
    end

    def test_framing_aliases_are_rejected_before_100_continue
      with_server do |uri|
        ["Content_Length: 1", "Transfer_Encoding: chunked"].each do |alias_header|
          ["", "Content-Length: 1\r\n"].each do |canonical|
            request = "POST / HTTP/1.1\r\nHost: example.com\r\n#{canonical}#{alias_header}\r\nExpect: 100-continue\r\n\r\n"
            response = with_timeout { raw_request(uri, request) }

            assert_match(%r{\AHTTP/1.1 400 Bad Request}, response)
            refute_includes response, "100 Continue"
            refute_includes response, "200 OK"
          end
        end
      end
    end

    def test_rejected_request_framing_closes_without_continue_or_pipeline_dispatch
      @options[:error_response] = proc { [599, {}, ["replacement"]] }

      with_server("rack_input.ru") do |uri|
        {
          "Content-Length: " => 400,
          "Content-Length: \t " => 400,
          "Content-Length: -5" => 400,
          "Content-Length: 10abc" => 400,
          "Content-Length: 9223372036854775808" => 400,
          "Content-Length: 100\r\nContent-Length: 200" => 400,
          "Transfer-Encoding: chunked\r\nContent-Length: 5" => 400,
          "Transfer-Encoding: gzip" => 400,
          "Transfer-Encoding: chunked, gzip" => 400,
          "Transfer-Encoding: , ," => 400,
          "Transfer-Encoding: gzip, chunked" => 501,
          "Transfer-Encoding: gzip; level=1, chunked" => 501
        }.each do |header, status|
          [:initial, :keepalive, :fragmented, :pipelined].each do |path|
            socket = TCPSocket.new(uri.host, uri.port)
            if path == :keepalive
              socket.write("POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n")
              assert_match(/200 OK/, with_timeout { socket.gets("\r\n\r\n") })
            elsif path == :fragmented
              socket.write("POST / HTTP/1.1\r\nHost: localhost\r\n")
              refute socket.wait_readable(0.05), "headers are not complete yet"
            end

            request = if path == :fragmented
              "#{header}\r\nExpect: 100-continue\r\n\r\n"
            else
              "POST / HTTP/1.1\r\nHost: localhost\r\n#{header}\r\nExpect: 100-continue\r\n\r\n"
            end
            if path == :pipelined
              request += "0\r\n\r\nGET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
            end
            socket.write(request)
            response = with_timeout { socket.read }
            context = "#{path}: #{header}"
            assert_match(%r{\AHTTP/1\.1 #{status} }, response, context)
            assert_match(/\r\nconnection: close\r\n/i, response, context)
            assert_equal 1, response.scan(%r{HTTP/1\.[01] \d{3} }).size, context
          ensure
            socket&.close
          end
        end
      end
    end

    def test_http10_transfer_encoding_is_rejected_without_dispatching_pipeline
      @options[:app] = proc { |_env| [200, {}, ["dispatched"]] }

      with_server do |uri|
        response = with_timeout do
          raw_request(uri, "POST / HTTP/1.0\r\nConnection: keep-alive\r\nTransfer-Encoding: chunked\r\n\r\n" \
            "1\r\nx\r\n0\r\n\r\nGET /after HTTP/1.0\r\n\r\n")
        end

        assert_match(%r{\AHTTP/1\.[01] 400 }, response)
        assert_equal 1, response.scan(%r{HTTP/1\.[01] \d{3} }).size
        refute_includes response, "dispatched"
        assert_match(/\r\nconnection: close\r\n/i, response)
      end
    end

    def test_transfer_encoding_ignores_empty_list_elements
      with_server("rack_input.ru") do |uri|
        [",chunked", "chunked,", ", ,chunked, ,"].each do |encoding|
          request = "POST / HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: #{encoding}\r\n" \
            "Connection: close\r\n\r\n5\r\nhello\r\n0\r\n\r\n"
          response = with_timeout { raw_request(uri, request) }

          assert_match(%r{\AHTTP/1.1 200 }, response)
          assert_equal "hello", response.split("\r\n\r\n", 2).last
        end
      end
    end

    def test_non_hex_chunk_size_returns_400
      with_server("rack_input.ru") do |uri|
        response = raw_request(
          uri,
          "POST / HTTP/1.1\r\n" \
          "Host: #{uri.host}:#{uri.port}\r\n" \
          "Transfer-Encoding: chunked\r\n" \
          "Connection: close\r\n\r\n" \
          "GG\r\ndata\r\n0\r\n\r\n"
        )

        assert_match(/400 Bad Request/, response)
      end
    end

    def test_invalid_chunk_delimiter_closes_without_dispatching_pipeline
      with_server("rack_input.ru") do |uri|
        ["XX", "\rX"].each do |delimiter|
          request = "POST / HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n" \
            "1\r\nA#{delimiter}0\r\n\r\nGET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
          response = with_timeout { raw_request(uri, request) }

          assert_match(%r{\AHTTP/1.1 400 Bad Request}, response)
          refute_includes response, "200 OK"
        end
      end
    end

    def test_excessive_chunk_overhead_returns_400
      with_server("rack_input.ru") do |uri|
        bloated_extension = "A" * (HttpParser::MAX_CHUNK_OVERHEAD + 1)
        response = raw_request(
          uri,
          "POST / HTTP/1.1\r\n" \
          "Host: #{uri.host}:#{uri.port}\r\n" \
          "Transfer-Encoding: chunked\r\n" \
          "Connection: close\r\n\r\n" \
          "1; #{bloated_extension}\r\nX\r\n0\r\n\r\n"
        )

        assert_match(/400 Bad Request/, response)
      end
    end

    def test_oversized_chunk_metadata_is_rejected_without_waiting_for_crlf
      with_server("rack_input.ru") do |uri|
        ["8;", "0;", "0\r\nX-Trailer: "].each do |prefix|
          socket = TCPSocket.new(uri.host, uri.port)
          socket.write("POST / HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\nExpect: 100-continue\r\n\r\n")
          assert_equal "HTTP/1.1 100 Continue\r\n\r\n", with_timeout { socket.gets("\r\n\r\n") }

          metadata = prefix + "a" * (HttpParser::MAX_CHUNK_OVERHEAD + 1 - prefix.bytesize)
          metadata.scan(/.{1,257}/m).each { |fragment| socket.write(fragment) }
          response = with_timeout { socket.read }

          assert_match(%r{\AHTTP/1.1 400 Bad Request}, response)
          refute_includes response, "200 OK"
        ensure
          socket&.close
        end
      end
    end

    private

    def wait_for_spooled_body(marker, min_size: 0)
      wait_until do
        Dir.glob(File.join(Dir.tmpdir, "raptor-body*")).find do |path|
          File.open(path, "rb") { |file| file.size >= min_size && file.read(marker.bytesize) == marker }
        rescue Errno::ENOENT, Errno::EACCES
          false
        end
      end
    end

    def with_unix_server(socket_path, fixture = "hello_world.ru")
      @options.merge!(
        binds: ["unix://#{socket_path}"],
        rackup: fixture_path(fixture)
      )

      cluster = without_output { Cluster.new(@options) }
      cluster_pid = fork { without_output { cluster.run } }
      cluster.instance_variable_get(:@binder).close

      with_timeout(10) do
        loop do
          UNIXSocket.new(socket_path).close
          break
        rescue Errno::ENOENT, Errno::ECONNREFUSED
          sleep 0.1
        end
      end

      yield
    ensure
      stop_cluster(cluster_pid)
      File.delete(socket_path) rescue nil
    end
  end
end
