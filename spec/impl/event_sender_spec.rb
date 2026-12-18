require "ldclient-rb/impl/event_sender"

require "capturing_logger"
require "http_util"
require "spec_helper"

require "time"

module LaunchDarkly
  module Impl
    describe EventSender do
      it "abandons a connect attempt after the connect timeout" do
        socket_factory = HangingSocketFactory.new
        sender = EventSender.new("sdk_key", Config.new(
          events_uri: "http://events.example.com",
          connect_timeout: 0.2,
          socket_factory: socket_factory,
          logger: $null_log
        ), 0.1)

        send_thread = Thread.new { sender.send_event_data("[]", "events", false) }
        begin
          # Without the connect timeout, the attempt blocks until the thread is killed.
          blocked = socket_factory.first_blocked_duration(3)
          expect(blocked).not_to be_nil
          expect(blocked).to be < 1
        ensure
          send_thread.kill unless send_thread.join(5)
          sender.stop
        end
      end

      describe "when reading the response body fails" do
        let(:client) { instance_double(defined?(HTTP::Session) ? HTTP::Session : HTTP::Client, close: nil) }
        let(:sender) { EventSender.new("sdk_key", Config.new(logger: $null_log), 0) }

        before do
          allow(Util).to receive(:new_http_client).and_return(client)
        end

        # Older versions of the http gem require a request and a body to make a response.
        def make_response(status, headers = {})
          request = HTTP::Request.new(verb: :post, uri: "http://events.example.com/bulk")
          HTTP::Response.new(status: status, version: "1.1", headers: headers, body: "", request: request)
        end

        def response_with_failed_read(status, headers = {})
          response = make_response(status, headers)
          allow(response).to receive(:flush).and_raise(HTTP::TimeoutError)
          response
        end

        it "retries with the same payload ID after a 503" do
          unavailable = response_with_failed_read(503)
          success = make_response(200)
          allow(success).to receive(:flush).and_return(success)
          requests = []
          expect(client).to receive(:request).ordered do |method, uri, **options|
            requests << [method, uri, options]
            unavailable
          end
          expect(client).to receive(:close).ordered
          expect(client).to receive(:request).ordered do |method, uri, **options|
            requests << [method, uri, options]
            success
          end

          ensure_stop(sender) do
            result = sender.send_event_data("[]", "events", false)

            expect(result.success).to be true
            expect(requests.first.last[:headers]["X-LaunchDarkly-Payload-ID"]).not_to be_nil
            expect(requests.last).to eq requests.first
          end
        end

        it "reports failure after a 503 when both reads fail" do
          expect(client).to receive(:request).twice.and_return(response_with_failed_read(503), response_with_failed_read(503))

          ensure_stop(sender) do
            result = sender.send_event_data("[]", "events", false)

            expect(result.success).to be false
            expect(result.unexpected_failure).to be false
            expect(result.time_from_server).to be_nil
          end
        end

        it "reports success after a 2xx" do
          date = "Fri, 04 Dec 2026 12:00:00 GMT"
          expect(client).to receive(:request).once.and_return(response_with_failed_read(202, { "Date" => date }))

          ensure_stop(sender) do
            result = sender.send_event_data("[]", "events", false)

            expect(result.success).to be true
            expect(result.unexpected_failure).to be false
            expect(result.time_from_server).to eq Time.httpdate(date)
            # Check before ensure_stop disposes the pool, which closes the client again.
            expect(client).to have_received(:close).once
          end
        end

        it "reports an unexpected failure after a 401" do
          expect(client).to receive(:request).once.and_return(response_with_failed_read(401))

          ensure_stop(sender) do
            result = sender.send_event_data("[]", "events", false)

            expect(result.success).to be false
            expect(result.unexpected_failure).to be true
          end
        end

        it "reports success after a diagnostic 2xx" do
          requests = []
          expect(client).to receive(:request).once do |method, uri, **options|
            requests << [method, uri, options]
            response_with_failed_read(200)
          end

          ensure_stop(sender) do
            result = sender.send_event_data("{}", "diagnostic event", true)

            expect(result.success).to be true
            expect(requests.first.last[:headers]).not_to have_key("X-LaunchDarkly-Payload-ID")
          end
        end
      end
    end

    describe EventSender, flaky: true do
      subject { EventSender }

      let(:sdk_key) { "sdk_key" }
      let(:fake_data) { '{"things":[],"stuff":false,"other examples":["you", "me", "us", "we"]}' }

      def make_sender(config_options = {})
        config_options = {logger: $null_log}.merge(config_options)
        subject.new(sdk_key, Config.new(config_options), 0.1)
      end

      def with_sender_and_server(config_options = {})
        with_server do |server|
          config_options[:events_uri] = server.base_uri.to_s
          yield make_sender(config_options), server
        end
      end

      it "sends analytics event data without compression enabled" do
        with_sender_and_server(compress_events: false) do |es, server|
          server.setup_ok_response("/bulk", "")
          es.instance_variable_get(:@config).instance_id = 'instance-id'

          result = es.send_event_data(fake_data, "", false)

          expect(result.success).to be true
          expect(result.unexpected_failure).to be false
          expect(result.time_from_server).not_to be_nil

          req, body = server.await_request_with_body
          expect(body).to eq fake_data
          expect(req.header).to include({
            "authorization" => [ sdk_key ],
            "content-type" => [ "application/json" ],
            "user-agent" => [ "RubyClient/" + LaunchDarkly::VERSION ],
            "x-launchdarkly-event-schema" => [ "4" ],
            "x-launchdarkly-instance-id" => [ "instance-id" ],
            "connection" => [ "Keep-Alive" ],
          })
          expect(req.header['x-launchdarkly-payload-id']).not_to eq []
          expect(req.header['content-encoding']).to eq []
          expect(req.header['content-length'][0].to_i).to eq fake_data.length
        end
      end

      it "sends analytics event data with compression enabled" do
        with_sender_and_server(compress_events: true) do |es, server|
          server.setup_ok_response("/bulk", "")

          result = es.send_event_data(fake_data, "", false)

          expect(result.success).to be true
          expect(result.unexpected_failure).to be false
          expect(result.time_from_server).not_to be_nil

          req, body = server.await_request_with_body
          expect(body).to eq fake_data
          expect(req.header).to include({
            "authorization" => [ sdk_key ],
            "content-encoding" => [ "gzip" ],
            "content-type" => [ "application/json" ],
            "user-agent" => [ "RubyClient/" + LaunchDarkly::VERSION ],
            "x-launchdarkly-event-schema" => [ "4" ],
            "connection" => [ "Keep-Alive" ],
          })
          expect(req.header['x-launchdarkly-payload-id']).not_to eq []
          expect(req.header['content-length'][0].to_i).to be > fake_data.length
        end
      end

      it "sends analytics event data with compression by default" do
        with_sender_and_server do |es, server|
          server.setup_ok_response("/bulk", "")

          result = es.send_event_data(fake_data, "", false)

          expect(result.success).to be true
          req, body = server.await_request_with_body
          expect(body).to eq fake_data
          expect(req.header['content-encoding']).to eq [ "gzip" ]
        end
      end

      it "can use a socket factory" do
        with_server do |server|
          server.setup_ok_response("/bulk", "")

          config = Config.new(events_uri: "http://fake-event-server:#{server.port}/bulk",
            socket_factory: SocketFactoryFromHash.new({"fake-event-server" => "127.0.0.1"}),
            logger: $null_log)
          es = subject.new(sdk_key, config, 0.1)

          result = es.send_event_data(fake_data, "", false)

          expect(result.success).to be true
          req, body = server.await_request_with_body
          expect(body).to eq fake_data
          expect(req.host).to eq "fake-event-server"
        end
      end

      it "generates a new payload ID for each payload" do
        with_sender_and_server do |es, server|
          server.setup_ok_response("/bulk", "")

          result1 = es.send_event_data(fake_data, "", false)
          result2 = es.send_event_data(fake_data, "", false)
          expect(result1.success).to be true
          expect(result2.success).to be true

          req1, body1 = server.await_request_with_body
          req2, body2 = server.await_request_with_body
          expect(body1).to eq fake_data
          expect(body2).to eq fake_data
          expect(req1.header['x-launchdarkly-payload-id']).not_to eq req2.header['x-launchdarkly-payload-id']
        end
      end

      it "sends diagnostic event data" do
        with_sender_and_server do |es, server|
          server.setup_ok_response("/diagnostic", "")

          result = es.send_event_data(fake_data, "", true)

          expect(result.success).to be true
          expect(result.unexpected_failure).to be false
          expect(result.time_from_server).not_to be_nil

          req, body = server.await_request_with_body
          expect(body).to eq fake_data
          expect(req.header).to include({
            "authorization" => [ sdk_key ],
            "content-type" => [ "application/json" ],
            "user-agent" => [ "RubyClient/" + LaunchDarkly::VERSION ],
            "connection" => [ "Keep-Alive" ],
          })
          expect(req.header['x-launchdarkly-event-schema']).to eq []
          expect(req.header['x-launchdarkly-payload-id']).to eq []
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
        with_server do |proxy|
          proxy.setup_ok_response("/bulk", "")

          begin
            ENV["http_proxy"] = proxy.base_uri.to_s

            es = make_sender(events_uri: fake_target_uri)

            result = es.send_event_data(fake_data, "", false)

            expect(result.success).to be true
          ensure
            ENV["http_proxy"] = nil
          end

          _, body = proxy.await_request_with_body
          expect(body).to eq fake_data
        end
      end

      [400, 408, 429, 500].each do |status|
        it "handles recoverable error #{status}" do
          with_sender_and_server do |es, server|
            req_count = 0
            server.setup_response("/bulk") do |_, res|
              req_count = req_count + 1
              res.status = req_count == 2 ? 200 : status
            end

            result = es.send_event_data(fake_data, "", false)

            expect(result.success).to be true
            expect(result.unexpected_failure).to be false
            expect(result.time_from_server).not_to be_nil

            expect(server.requests.count).to eq 2
            req1, body1 = server.await_request_with_body
            req2, body2 = server.await_request_with_body
            expect(body1).to eq fake_data
            expect(body2).to eq fake_data
            expect(req1.header['x-launchdarkly-payload-id']).to eq req2.header['x-launchdarkly-payload-id']
          end
        end
      end

      [400, 408, 429, 500].each do |status|
        it "only retries error #{status} once" do
          with_sender_and_server do |es, server|
            req_count = 0
            server.setup_response("/bulk") do |_, res|
              req_count = req_count + 1
              res.status = req_count == 3 ? 200 : status
            end

            result = es.send_event_data(fake_data, "", false)

            expect(result.success).to be false
            expect(result.unexpected_failure).to be false
            expect(result.time_from_server).to be_nil

            expect(server.requests.count).to eq 2
            req1, body1 = server.await_request_with_body
            req2, body2 = server.await_request_with_body
            expect(body1).to eq fake_data
            expect(body2).to eq fake_data
            expect(req1.header['x-launchdarkly-payload-id']).to eq req2.header['x-launchdarkly-payload-id']
          end
        end
      end

      [401, 403, 404].each do |status|
        it "reports an unexpected failure without retrying after error #{status}" do
          with_sender_and_server do |es, server|
            server.setup_response("/bulk") do |_, res|
              res.status = status
            end

            result = es.send_event_data(fake_data, "", false)

            expect(result.success).to be false
            expect(result.unexpected_failure).to be true
            expect(result.time_from_server).to be_nil

            expect(server.requests.count).to eq 1
          end
        end
      end

      it "drops a payload that is too large without retrying or reporting an unexpected failure" do
        with_sender_and_server do |es, server|
          server.setup_response("/bulk") do |_, res|
            res.status = 413
          end

          result = es.send_event_data(fake_data, "", false)

          expect(result.success).to be false
          expect(result.unexpected_failure).to be false
          expect(result.time_from_server).to be_nil

          expect(server.requests.count).to eq 1
        end
      end

      { 500 => "WARN", 413 => "WARN", 401 => "ERROR" }.each do |status, level|
        it "logs an HTTP #{status} failure at #{level}" do
          logger = CapturingLogger.new
          with_sender_and_server(logger: logger) do |es, server|
            server.setup_response("/bulk") do |_, res|
              res.status = status
            end

            es.send_event_data(fake_data, "", false)

            failure_lines = logger.output.lines.select { |line| line.include?("HTTP error #{status}") }
            expect(failure_lines).not_to be_empty
            expect(failure_lines).to all(include(level))
          end
        end
      end

      it "names diagnostic event delivery when a diagnostic post fails" do
        logger = CapturingLogger.new
        with_sender_and_server(logger: logger) do |es, server|
          server.setup_response("/diagnostic") do |_, res|
            res.status = 401
          end

          es.send_event_data(fake_data, "", true)

          expect(logger.output).to include("HTTP error 401 (invalid SDK key) for diagnostic event delivery - the payload will not be retried")
        end
      end
    end
  end
end
