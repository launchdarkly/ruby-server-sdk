require "http_util"
require "ldclient-rb/impl/data_source/requestor"
require "model_builders"
require "spec_helper"

module LaunchDarkly
  describe Impl::DataSource::Requestor do
    let(:sdk_key) { "secret" }

    def with_requestor(base_uri, opts = {})
      r = Impl::DataSource::Requestor.new(sdk_key, Config.new({ base_uri: base_uri, application: {id: "id", version: "version"} }.merge(opts)))
      begin
        yield r
      ensure
        r.stop
      end
    end

    it "abandons a connect attempt after the connect timeout" do
      socket_factory = HangingSocketFactory.new
      requestor = Impl::DataSource::Requestor.new(sdk_key, Config.new(
        base_uri: "http://sdk.example.com",
        connect_timeout: 0.2,
        socket_factory: socket_factory,
        logger: $null_log
      ))

      request_thread = Thread.new do
        requestor.request_all_data
      rescue StandardError
        # A timed-out connect raises; only the blocked duration matters here.
      end
      begin
        # Without the connect timeout, the attempt blocks until the thread is killed.
        blocked = socket_factory.first_blocked_duration(3)
        expect(blocked).not_to be_nil
        expect(blocked).to be < 1
      ensure
        request_thread.kill unless request_thread.join(5)
        requestor.stop
      end
    end

    it "recovers when reading a response body fails" do
      expected_data = DataSetBuilder.new.flag(FlagBuilder.new("x").build)
      body = expected_data.to_json
      responses = [
        # The body is shorter than its Content-Length, so the read times out.
        "HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n{",
        "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}",
      ]
      with_raw_server(responses) do |server|
        with_requestor(server.base_uri, read_timeout: 0.2, logger: $null_log) do |requestor|
          expect { requestor.request_all_data }.to raise_error(HTTP::TimeoutError)
          expect(requestor.request_all_data).to eq expected_data.to_store_data
          expect(server.request_count).to eq(2)
        end
      end
    end

    it "does not wait for a body after a 304 response with a Content-Length" do
      expected_data = DataSetBuilder.new.flag(FlagBuilder.new("x").build)
      body = expected_data.to_json
      responses = [
        "HTTP/1.1 200 OK\r\nETag: \"a\"\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}",
        # A 304 response has no body. Its Content-Length can give the size of the unchanged payload.
        "HTTP/1.1 304 Not Modified\r\nETag: \"a\"\r\nContent-Length: #{body.bytesize}\r\n\r\n",
        "HTTP/1.1 200 OK\r\nETag: \"a\"\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}",
      ]
      with_raw_server(responses) do |server|
        with_requestor(server.base_uri, read_timeout: 5, logger: $null_log) do |requestor|
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          results = Array.new(3) { requestor.request_all_data }
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

          expect(results).to all(eq expected_data.to_store_data)
          expect(server.request_count).to eq(3)
          # Reading the body waits for the read timeout.
          expect(elapsed).to be < 2
        end
      end
    end

    describe "request_all_flags", flaky: true do
      it "uses expected URI and headers" do
        with_server do |server|
          with_requestor(server.base_uri.to_s) do |requestor|
            requestor.instance_variable_get(:@config).instance_id = 'instance-id'
            server.setup_ok_response("/", "{}")
            requestor.request_all_data
            expect(server.requests.count).to eq 1
            expect(server.requests[0].unparsed_uri).to eq "/sdk/latest-all"
            expect(server.requests[0].header).to include({
              "authorization" => [ sdk_key ],
              "user-agent" => [ "RubyClient/" + VERSION ],
              "x-launchdarkly-tags" => [ "application-id/id application-version/version" ],
              "x-launchdarkly-instance-id" => [ "instance-id" ],
            })
          end
        end
      end

      it "parses response" do
        expected_data = DataSetBuilder.new.flag(FlagBuilder.new("x").build)
        with_server do |server|
          with_requestor(server.base_uri.to_s) do |requestor|
            server.setup_ok_response("/", expected_data.to_json)
            data = requestor.request_all_data
            expect(data).to eq expected_data.to_store_data
          end
        end
      end

      it "returns the response headers" do
        expected_data = DataSetBuilder.new.flag(FlagBuilder.new("x").build)
        with_server do |server|
          with_requestor(server.base_uri.to_s) do |requestor|
            server.setup_ok_response("/", expected_data.to_json, "application/json", { "X-LD-EnvID" => "env-abc" })
            data, headers = requestor.request_all_data_with_headers
            expect(data).to eq expected_data.to_store_data
            expect(headers["X-LD-EnvID"]).to eq "env-abc"
          end
        end
      end

      it "logs debug output" do
        logger = ::Logger.new($stdout)
        logger.level = ::Logger::DEBUG
        with_server do |server|
          with_requestor(server.base_uri.to_s, { logger: logger }) do |requestor|
            server.setup_ok_response("/", FlagBuilder.new("x").build.to_json)
            expect do
              requestor.request_all_data
            end.to output(/\[LDClient\] Got response from uri:/).to_stdout_from_any_process
          end
        end
      end

      it "sends etag from previous response" do
        etag = "xyz"
        with_server do |server|
          with_requestor(server.base_uri.to_s) do |requestor|
            server.setup_response("/") do |_, res|
              res.status = 200
              res.body = "{}"
              res["ETag"] = etag
            end
            requestor.request_all_data
            expect(server.requests.count).to eq 1

            requestor.request_all_data
            expect(server.requests.count).to eq 2
            expect(server.requests[1].header).to include({ "if-none-match" => [ etag ] })
          end
        end
      end

      it "sends wrapper header if configured" do
        with_server do |server|
          with_requestor(server.base_uri.to_s, { wrapper_name: 'MyWrapper', wrapper_version: '1.0' }) do |requestor|
            server.setup_ok_response("/", "{}")
            requestor.request_all_data
            expect(server.requests.count).to eq 1
            expect(server.requests[0].header).to include({
              "x-launchdarkly-wrapper" => [ "MyWrapper/1.0" ],
            })
          end
        end
      end

      it "can reuse cached data" do
        etag = "xyz"
        expected_data = DataSetBuilder.new.flag(FlagBuilder.new("x").build)
        with_server do |server|
          with_requestor(server.base_uri.to_s) do |requestor|
            server.setup_response("/") do |_, res|
              res.status = 200
              res.body = expected_data.to_json
              res["ETag"] = etag
            end
            requestor.request_all_data
            expect(server.requests.count).to eq 1

            server.setup_response("/") do |_, res|
              res.status = 304
            end
            data = requestor.request_all_data
            expect(server.requests.count).to eq 2
            expect(server.requests[1].header).to include({ "if-none-match" => [ etag ] })
            expect(data).to eq expected_data.to_store_data
          end
        end
      end

      it "replaces cached data with new data" do
        etag1 = "abc"
        etag2 = "xyz"
        expected_data1 = DataSetBuilder.new.flag(FlagBuilder.new("x").build)
        expected_data2 = DataSetBuilder.new.flag(FlagBuilder.new("y").build)
        with_server do |server|
          with_requestor(server.base_uri.to_s) do |requestor|
            server.setup_response("/") do |_, res|
              res.status = 200
              res.body = expected_data1.to_json
              res["ETag"] = etag1
            end
            data = requestor.request_all_data
            expect(data).to eq expected_data1.to_store_data
            expect(server.requests.count).to eq 1

            server.setup_response("/") do |_, res|
              res.status = 304
            end
            data = requestor.request_all_data
            expect(data).to eq expected_data1.to_store_data
            expect(server.requests.count).to eq 2
            expect(server.requests[1].header).to include({ "if-none-match" => [ etag1 ] })

            server.setup_response("/") do |_, res|
              res.status = 200
              res.body = expected_data2.to_json
              res["ETag"] = etag2
            end
            data = requestor.request_all_data
            expect(data).to eq expected_data2.to_store_data
            expect(server.requests.count).to eq 3
            expect(server.requests[2].header).to include({ "if-none-match" => [ etag1 ] })

            server.setup_response("/") do |_, res|
              res.status = 304
            end
            data = requestor.request_all_data
            expect(data).to eq expected_data2.to_store_data
            expect(server.requests.count).to eq 4
            expect(server.requests[3].header).to include({ "if-none-match" => [ etag2 ] })
          end
        end
      end

      [
        ["malformed JSON", '{"flags":{', JSON::ParserError],
        ["an invalid payload structure", '{"flags":"not-an-object","segments":{}}', StandardError],
      ].each do |desc, rejected_body, error_class|
        it "does not cache the ETag of a response with #{desc}" do
          payload_a = DataSetBuilder.new.flag(FlagBuilder.new("a").build)
          payload_b = DataSetBuilder.new.flag(FlagBuilder.new("b").build)
          with_server do |server|
            with_requestor(server.base_uri.to_s) do |requestor|
              server.setup_response("/") do |_, res|
                res.status = 200
                res.body = payload_a.to_json
                res["ETag"] = "etag-a"
              end
              expect(requestor.request_all_data).to eq payload_a.to_store_data

              server.setup_response("/") do |_, res|
                res.status = 200
                res.body = rejected_body
                res["ETag"] = "etag-b"
              end
              expect { requestor.request_all_data }.to raise_error(error_class)

              server.setup_response("/") do |req, res|
                if req.header["if-none-match"] == ["etag-b"]
                  res.status = 304
                else
                  res.status = 200
                  res.body = payload_b.to_json
                  res["ETag"] = "etag-b"
                end
              end
              data = requestor.request_all_data
              expect(server.requests[2].header).not_to include({ "if-none-match" => [ "etag-b" ] })
              expect(data).to eq payload_b.to_store_data
            end
          end
        end
      end

      it "uses UTF-8 encoding by default" do
        expected_data = DataSetBuilder.new.flag(FlagBuilder.new("flagkey").variations("blue", "grėeń").build)
        with_server do |server|
          server.setup_ok_response("/sdk/latest-all", expected_data.to_json, "application/json")
          with_requestor(server.base_uri.to_s) do |requestor|
            data = requestor.request_all_data
            expect(data).to eq expected_data.to_store_data
          end
        end
      end

      it "detects other encodings from Content-Type" do
        expected_data = DataSetBuilder.new.flag(FlagBuilder.new("flagkey").variations("proszę", "dziękuję").build)
        with_server do |server|
          server.setup_ok_response("/sdk/latest-all", expected_data.to_json.encode(Encoding::ISO_8859_2),
            "text/plain; charset=ISO-8859-2")
          with_requestor(server.base_uri.to_s) do |requestor|
            data = requestor.request_all_data
            expect(data).to eq expected_data.to_store_data
          end
        end
      end

      it "throws exception for error status" do
        with_server do |server|
          with_requestor(server.base_uri.to_s) do |requestor|
            server.setup_response("/") do |_, res|
              res.status = 400
            end
            expect { requestor.request_all_data }.to raise_error(LaunchDarkly::Impl::DataSource::UnexpectedResponseError)
          end
        end
      end

      it "can use a proxy server" do
        fake_target_uri = "http://request-will-not-really-go-here"
        # Instead of a real proxy server, we just create a basic test HTTP server that
        # pretends to be a proxy. The proof that the proxy logic is working correctly is
        # that the request goes to that server, instead of to fake_target_uri. We can't
        # use a real proxy that really forwards requests to another test server, because
        # that test server would be at localhost, and proxy environment variables are
        # ignored if the target is localhost.
        expected_data = DataSetBuilder.new.flag(FlagBuilder.new("x").build)
        with_server do |proxy|
          proxy.setup_ok_response("/sdk/latest-all", expected_data.to_json, "application/json", { "etag" => "x" })
          begin
            ENV["http_proxy"] = proxy.base_uri.to_s
            with_requestor(fake_target_uri) do |requestor|
              data = requestor.request_all_data
              expect(data).to eq expected_data.to_store_data
            end
          ensure
            ENV["http_proxy"] = nil
          end
        end
      end
    end
  end
end
