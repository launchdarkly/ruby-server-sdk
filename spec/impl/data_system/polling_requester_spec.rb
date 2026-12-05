# frozen_string_literal: true

require "spec_helper"
require "http_util"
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

          [304, 503].each do |status|
            it "can reuse the persistent connection after a #{status} response" do
              # http.rb 5.x raises StateError on the next request if the body of the previous response was not read.
              with_server do |server|
                statuses = [200, status, 200]
                server.setup_response("/") do |_req, res|
                  res.status = statuses.shift
                  res["ETag"] = '"a"'
                  res.body = valid_body(true) if res.status == 200
                  res.body = "service unavailable" if res.status == 503
                end
                requester = requester_class.new("sdk_key", HttpConfigOptions.new(base_uri: server.base_uri.to_s),
                                                Config.new(logger: $null_log))
                begin
                  expect(requester.fetch(nil)).to be_success
                  requester.fetch(nil)
                  result = requester.fetch(nil)
                  expect(result.error).to be_nil
                  expect(server.requests.length).to eq(3)
                ensure
                  requester.stop
                end
              end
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
