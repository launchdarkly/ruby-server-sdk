# frozen_string_literal: true

require "spec_helper"
require "http_util"
require "capturing_logger"
require "ldclient-rb/impl/data_system/polling"

module LaunchDarkly
  module Impl
    module DataSystem
      [HTTPPollingRequester, HTTPFDv1PollingRequester].each do |requester_class|
        RSpec.describe requester_class do
          let(:uri) { "http://sdk.example.com" }
          let(:http_config) { HttpConfigOptions.new(base_uri: uri) }
          let(:requester) { requester_class.new("sdk_key", http_config, Config.new(logger: $null_log)) }

          # Records the If-None-Match header of each request.
          let(:sent_etags) { [] }

          # Stubs the HTTP client. The block gets the If-None-Match header and returns the response.
          def stub_server
            client = instance_double(HTTP::Client)
            allow(Impl::Util).to receive(:new_http_client).with(http_config).and_return(client)
            allow(client).to receive(:use).with(:auto_inflate).and_return(client)
            allow(client).to receive(:headers).and_return(client)
            # The stubbed responses have no connection, so there is no body to discard.
            allow(DataSystem).to receive(:discard_response_body)
            allow(client).to receive(:request) do |_method, _uri, headers:|
              sent_etags << headers["If-None-Match"]
              yield headers["If-None-Match"]
            end
          end

          def valid_body(flag_on)
            flag = { key: "flag", version: 1, on: flag_on }
            if described_class == HTTPPollingRequester
              {
                events: [
                  { event: "server-intent",
                    data: { payloads: [{ id: "p", target: 1, intentCode: "xfer-full", reason: "payload-missing" }] } },
                  { event: "put-object", data: { key: "flag", kind: "flag", version: 1, object: flag } },
                  { event: "payload-transferred", data: { state: "(p:p:1)", version: 1 } },
                ],
              }.to_json
            else
              { flags: { flag: flag }, segments: {} }.to_json
            end
          end

          def ok_response(body, etag = nil)
            headers = etag.nil? ? {} : { "ETag" => etag }
            HTTP::Response.new(status: 200, version: "1.1", uri: uri, headers: headers, body: body)
          end

          def not_modified_response
            HTTP::Response.new(status: 304, version: "1.1", uri: uri, body: "")
          end

          def flag_on(result)
            expect(result).to be_success
            result.value.changes.detect { |c| c.key.to_s == "flag" }.object[:on]
          end

          it "clears the ETag when an accepted payload has no ETag" do
            responses = [ok_response(valid_body(false), '"a"'), ok_response(valid_body(true))]
            stub_server do |if_none_match|
              next responses.shift unless responses.empty?

              # The server reverts to the payload for ETag "a".
              if_none_match == '"a"' ? not_modified_response : ok_response(valid_body(false), '"a"')
            end

            expect(flag_on(requester.fetch(nil))).to be false
            expect(flag_on(requester.fetch(nil))).to be true
            expect(flag_on(requester.fetch(nil))).to be false
            expect(sent_etags).to eq([nil, '"a"', nil])
          end

          it "revalidates an accepted payload with its ETag" do
            responses = [ok_response(valid_body(false), '"a"'), not_modified_response]
            stub_server { responses.shift }

            expect(requester.fetch(nil)).to be_success
            result = requester.fetch(nil)

            expect(sent_etags).to eq([nil, '"a"'])
            expect(result).to be_success
            expect(result.value.intent_code).to eq(Interfaces::DataSystem::IntentCode::TRANSFER_NONE)
            expect(result.value.changes).to be_empty
          end

          it "keeps the ETag of the last accepted payload after a rejected payload" do
            responses = [
              ok_response(valid_body(false), '"a"'),
              ok_response('{"events":false,"flags":[]}', '"b"'),
              not_modified_response,
            ]
            stub_server { responses.shift }

            expect(requester.fetch(nil)).to be_success
            expect(requester.fetch(nil).error).to start_with("Invalid")
            expect(requester.fetch(nil)).to be_success
            expect(sent_etags).to eq([nil, '"a"', '"a"'])
          end

          if requester_class == HTTPPollingRequester
            it "keeps the ETag of the last accepted payload after a goodbye" do
              goodbye_body = { events: [{ event: "goodbye", data: { reason: "fdv1", protocolFallbackTTL: 60 } }] }.to_json
              # An accepted payload with ETag "a", a goodbye with ETag "b", and then a 304.
              responses = [ok_response(valid_body(false), '"a"'), ok_response(goodbye_body, '"b"'), not_modified_response]
              stub_server { responses.shift }

              # The second fetch returns the goodbye.
              expect(requester.fetch(nil)).to be_success
              expect(requester.fetch(nil).value).to be_a(ProtocolV2::Goodbye)
              expect(requester.fetch(nil)).to be_success

              # The goodbye's ETag was not stored, so the third request revalidates with "a".
              expect(sent_etags).to eq([nil, '"a"', '"a"'])
            end
          end

          it "does not revalidate a rejected payload with its ETag" do
            http_config = HttpConfigOptions.new(base_uri: "http://sdk.example.com")
            client = instance_double(HTTP::Client)
            allow(Impl::Util).to receive(:new_http_client).with(http_config).and_return(client)
            allow(client).to receive(:use).with(:auto_inflate).and_return(client)
            allow(client).to receive(:headers).and_return(client)

            uri = "http://sdk.example.com"
            etag = '"rejected"'
            allow(client).to receive(:request) do |_method, _uri, headers:|
              if headers["If-None-Match"] == etag
                HTTP::Response.new(status: 304, version: "1.1", uri: uri)
              else
                HTTP::Response.new(status: 200, version: "1.1", uri: uri,
                                   headers: { "ETag" => etag }, body: '{"events":false,"flags":[]}')
              end
            end

            requester = requester_class.new("sdk_key", http_config, Config.new(logger: $null_log))
            expect(requester.fetch(nil).error).to start_with("Invalid")
            expect(requester.fetch(nil).error).to start_with("Invalid")
          end

          describe "with a persistent connection" do
            let(:logger) { CapturingLogger.new }

            # Runs one fetch for each response in the list, in order, against a local server.
            # Each response is a block that sets up the WEBrick response.
            # Returns the fetch results and the number of connections that the server accepted.
            def fetch_each(responses)
              with_server do |server|
                server.setup_response("/") { |req, res| responses.fetch(server.requests.length - 1).call(req, res) }
                requester = described_class.new("sdk_key", HttpConfigOptions.new(base_uri: server.base_uri.to_s),
                                                Config.new(logger: logger))
                begin
                  results = responses.map { requester.fetch(nil) }
                  expect(server.requests.length).to eq(responses.length)
                  # The client port tells one connection from another.
                  [results, server.requests.map { |req| req.peeraddr[1] }.uniq.length]
                ensure
                  requester.stop
                end
              end
            end

            let(:ok) do
              lambda do |_req, res|
                res.status = 200
                res["ETag"] = '"a"'
                res.body = valid_body(true)
              end
            end

            def error_with_body(body, chunked: false, gzip: false)
              lambda do |_req, res|
                res.status = 503
                res.chunked = chunked
                res["Content-Encoding"] = "gzip" if gzip
                res.body = body
              end
            end

            it "reuses the connection after a 304 response" do
              not_modified = lambda { |_req, res| res.status = 304 }
              results, connections = fetch_each([ok, not_modified, ok])

              expect(results.map(&:error)).to eq([nil, nil, nil])
              expect(connections).to eq(1)
            end

            it "reuses the connection after an error response" do
              results, connections = fetch_each([ok, error_with_body("service unavailable"), ok])

              expect(results[1].error).to eq("HTTP error 503")
              expect(results[2].error).to be_nil
              expect(connections).to eq(1)
            end

            it "reuses the connection after a chunked error response" do
              results, connections = fetch_each([ok, error_with_body("service unavailable", chunked: true), ok])

              expect(results[1].error).to eq("HTTP error 503")
              expect(results[2].error).to be_nil
              expect(connections).to eq(1)
            end

            [false, true].each do |chunked|
              it "opens a new connection after an error response with a large #{chunked ? 'chunked ' : ''}body" do
                large_body = "x" * (DataSystem::MAX_DISCARDED_BODY_BYTES + 1)
                results, connections = fetch_each([ok, error_with_body(large_body, chunked: chunked), ok])

                expect(results[1].error).to eq("HTTP error 503")
                expect(results[2].error).to be_nil
                expect(connections).to eq(2)
              end
            end

            # Writes a response whose body is shorter than its Content-Length.
            def truncated_response(status)
              "HTTP/1.1 #{status} Status\r\nContent-Length: 1000\r\n\r\n{"
            end

            def raw_ok_response
              body = valid_body(true)
              "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
            end

            # Fetches once for each response against a raw server, with a short read timeout.
            def fetch_each_raw(responses)
              with_raw_server(responses) do |server|
                requester = described_class.new("sdk_key", HttpConfigOptions.new(base_uri: server.base_uri, read_timeout: 0.2),
                                                Config.new(logger: logger))
                begin
                  results = responses.map { requester.fetch(nil) }
                  expect(server.request_count).to eq(responses.length)
                  results
                ensure
                  requester.stop
                end
              end
            end

            it "does not wait for a body after a 304 response with a Content-Length" do
              # A 304 response has no body. Its Content-Length can give the size of the unchanged payload.
              not_modified = "HTTP/1.1 304 Not Modified\r\nETag: \"a\"\r\nContent-Length: 1000\r\n\r\n"
              with_raw_server([raw_ok_response, not_modified, raw_ok_response]) do |server|
                requester = described_class.new("sdk_key", HttpConfigOptions.new(base_uri: server.base_uri, read_timeout: 5),
                                                Config.new(logger: logger))
                begin
                  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
                  results = Array.new(3) { requester.fetch(nil) }
                  elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

                  expect(results.map(&:error)).to eq([nil, nil, nil])
                  expect(server.request_count).to eq(3)
                  # Reading the body waits for the read timeout.
                  expect(elapsed).to be < 2
                ensure
                  requester.stop
                end
              end
            end

            it "logs a warning and recovers when reading an error response body fails" do
              results = fetch_each_raw([truncated_response(503), raw_ok_response])

              expect(results[0].error).to eq("HTTP error 503")
              expect(results[1].error).to be_nil
              expect(logger.output).to match(/WARN.*Error reading polling response body/)
            end

            it "recovers when reading a successful response body fails" do
              results = fetch_each_raw([truncated_response(200), raw_ok_response])

              expect(results[0].error).to start_with("Network error")
              expect(results[1].error).to be_nil
            end
          end

          it "abandons a connect attempt after the connect timeout" do
            socket_factory = HangingSocketFactory.new
            http_config = HttpConfigOptions.new(
              base_uri: "http://sdk.example.com",
              socket_factory: socket_factory,
              connect_timeout: 0.2
            )
            requester = requester_class.new("sdk_key", http_config, Config.new(logger: $null_log))

            fetch_thread = Thread.new { requester.fetch(nil) }
            begin
              # Without the connect timeout, the attempt blocks until the thread is killed.
              blocked = socket_factory.first_blocked_duration(3)
              expect(blocked).not_to be_nil
              expect(blocked).to be < 1
            ensure
              fetch_thread.kill unless fetch_thread.join(5)
            end
          end
        end
      end
    end
  end
end
