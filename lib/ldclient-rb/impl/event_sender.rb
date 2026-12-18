require "ldclient-rb/impl/unbounded_pool"
require "ldclient-rb/impl/util"
require "ldclient-rb/impl/data_system/http_config_options"

require "securerandom"
require "http"
require "stringio"
require "zlib"

module LaunchDarkly
  module Impl
    # unexpected_failure is true when delivery was refused with an unexpected error, such as an
    # invalid SDK key; the event processor then backs off instead of trying again at the next flush.
    EventSenderResult = Struct.new(:success, :unexpected_failure, :time_from_server)

    class EventSender
      CURRENT_SCHEMA_VERSION = 4
      DEFAULT_RETRY_INTERVAL = 1

      def initialize(sdk_key, config, retry_interval = DEFAULT_RETRY_INTERVAL)
        @sdk_key = sdk_key
        @config = config
        @http_config = DataSystem::HttpConfigOptions.new(
          base_uri: config.events_uri,
          socket_factory: config.socket_factory,
          read_timeout: config.read_timeout,
          connect_timeout: config.connect_timeout
        )
        @events_uri = @http_config.base_uri + "/bulk"
        @diagnostic_uri = @http_config.base_uri + "/diagnostic"
        @logger = config.logger
        @retry_interval = retry_interval
        @http_client_pool = UnboundedPool.new(
          lambda { Impl::Util.new_http_client(@http_config) },
          lambda { |client| client.close })
      end

      def stop
        @http_client_pool.dispose_all()
      end

      def send_event_data(event_data, description, is_diagnostic)
        uri = is_diagnostic ? @diagnostic_uri : @events_uri
        payload_id = is_diagnostic ? nil : SecureRandom.uuid
        begin
          http_client = @http_client_pool.acquire()
          response = nil
          2.times do |attempt|
            if attempt > 0
              @logger.warn { "[LDClient] Will retry posting events after #{@retry_interval} second" }
              sleep(@retry_interval)
            end
            begin
              @logger.debug { "[LDClient] sending #{description}: #{event_data}" }
              headers = {}
              headers["content-type"] = "application/json"
              headers["content-encoding"] = "gzip" if @config.compress_events
              Impl::Util.default_http_headers(@sdk_key, @config).each { |k, v| headers[k] = v }
              unless is_diagnostic
                headers["X-LaunchDarkly-Event-Schema"] = CURRENT_SCHEMA_VERSION.to_s
                headers["X-LaunchDarkly-Payload-ID"] = payload_id
              end

              body = event_data
              if @config.compress_events
                gzip = Zlib::GzipWriter.new(StringIO.new)
                gzip << event_data

                body = gzip.close.string
              end

              response = http_client.request("POST", uri, headers: headers, body: body)
            rescue StandardError => exn
              @logger.warn { "[LDClient] Error sending events: #{exn.inspect}." }
              begin
                http_client.close
              rescue StandardError
                # Ignored
              end
              next
            end
            status = response.status.code
            # The persistent connection is reusable only after the body is fully read.
            # A failure here does not change the status, so status handling continues.
            # Close the connection so that the next request uses a new connection.
            begin
              response.flush
            rescue StandardError => exn
              @logger.warn { "[LDClient] Error reading event response body: #{exn.inspect}." }
              begin
                http_client.close
              rescue StandardError
                # Ignored
              end
            end
            if status >= 200 && status < 300
              res_time = nil
              unless response.headers["date"].nil?
                begin
                  res_time = Time.httpdate(response.headers["date"])
                rescue ArgumentError
                  # Ignored
                end
              end
              return EventSenderResult.new(true, false, res_time)
            end
            error_description = Impl::Util.http_error_description(status, is_diagnostic ? "diagnostic event delivery" : "event delivery")
            if status == 413
              # Only this payload is too large: drop it without retrying, and leave delivery enabled
              # so that later, smaller payloads can still succeed.
              @logger.warn { "[LDClient] #{error_description} - the payload was too large; it was dropped and not retried" }
              return EventSenderResult.new(false, false, nil)
            end
            if Impl::Util.classify_http_status(status) == :unexpected
              @logger.error { "[LDClient] #{error_description} - the payload will not be retried" }
              return EventSenderResult.new(false, true, nil)
            end
            @logger.warn { "[LDClient] #{error_description} - #{attempt == 0 ? 'will retry' : 'some events were dropped'}" }
          end
          # used up our retries
          EventSenderResult.new(false, false, nil)
        ensure
          @http_client_pool.release(http_client)
        end
      end
    end
  end
end
