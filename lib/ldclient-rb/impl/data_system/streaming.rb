# frozen_string_literal: true

require "ldclient-rb/interfaces"
require "ldclient-rb/interfaces/data_system"
require "ldclient-rb/impl/data_system"
require "ldclient-rb/impl/data_system/protocolv2"
require "ldclient-rb/impl/data_system/polling"  # For shared constants
require "ldclient-rb/data_system/streaming_data_source_builder"
require "ldclient-rb/impl/retry_state"
require "ldclient-rb/impl/util"
require "concurrent"
require "json"
require "uri"
require "ld-eventsource"

module LaunchDarkly
  module Impl
    module DataSystem
      FDV2_STREAMING_ENDPOINT = "/sdk/stream"

      # Allows for up to 5 minutes to elapse without any data sent across the stream.
      # The heartbeats sent as comments on the stream will keep this from triggering.
      STREAM_READ_TIMEOUT = 5 * 60

      #
      # StreamingDataSource is a Synchronizer that uses Server-Sent Events (SSE)
      # to receive real-time updates from LaunchDarkly's Flag Delivery services.
      #
      class StreamingDataSource
        include LaunchDarkly::Interfaces::DataSystem::Synchronizer

        attr_reader :name

        #
        # @param sdk_key [String]
        # @param http_config [HttpConfigOptions] HTTP connection settings
        # @param initial_reconnect_delay [Float] Initial delay before reconnecting after an error
        # @param config [LaunchDarkly::Config] Used for global header settings
        #
        def initialize(sdk_key, http_config, initial_reconnect_delay, config)
          @sdk_key = sdk_key
          @http_config = http_config
          @initial_reconnect_delay = initial_reconnect_delay
          @config = config
          @logger = config.logger
          @name = "StreamingDataSourceV2"
          @sse = nil
          @stopped = Concurrent::Event.new
          @diagnostic_accumulator = nil
          @connection_attempt_start_time = 0
          @connection_attempt_started_monotonic = nil

          # Guards the reset timer, and makes each update the synchronizer yields atomic with it.
          @lock = Mutex.new
          # The timer that reports the reset threshold for the current healthy period, or nil.
          @reset_timer = nil
        end

        #
        # Sets the diagnostic accumulator for streaming initialization metrics.
        #
        # @param diagnostic_accumulator [LaunchDarkly::Impl::DiagnosticAccumulator]
        #
        def set_diagnostic_accumulator(diagnostic_accumulator)
          @diagnostic_accumulator = diagnostic_accumulator
        end

        #
        # sync begins the synchronization process for the data source, yielding
        # Update objects until the connection is closed or an unrecoverable error
        # occurs.
        #
        # The block runs on other threads while this synchronizer holds a lock, so it must not
        # call back into this synchronizer or block.
        #
        # @param ss [LaunchDarkly::Interfaces::DataSystem::SelectorStore]
        # @yieldparam update [LaunchDarkly::Interfaces::DataSystem::Update]
        #
        def sync(ss)
          @logger.info { "[LDClient] Starting StreamingDataSourceV2 synchronizer" }
          log_connection_started

          change_set_builder = LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.new
          envid = nil
          # The FDv1 Fallback Directive is one-way and terminal: once any
          # connect handshake within this sync invocation carries it, the SDK
          # is committed to engaging FDv1 as soon as the next full payload
          # has been applied. We therefore latch this flag to true on first
          # observation and never reset it -- a mid-sync reconnect whose
          # response no longer carries the directive does NOT cancel a
          # directive seen earlier. This matches the Go and Python SDK
          # implementations, both of which use the same latch pattern.
          #
          # The flag has to bridge two callbacks: on_connect sees the response
          # headers but on_event does not. A local closed over by both blocks
          # is correct because:
          #   1. Scope -- bound to a single sync invocation, so a future sync
          #      starts fresh. (Within this invocation, persistence across
          #      reconnects is the intended semantics, per above.)
          #   2. Thread safety -- ld-eventsource dispatches on_connect,
          #      on_event, and on_error on the same SSE worker thread, so
          #      reads and writes here are single-threaded by construction.
          fdv1_fallback_pending = false
          # The Fallback TTL of the latched directive, or nil if it carried none.
          fdv1_fallback_ttl = nil

          base_uri = @http_config.base_uri + FDV2_STREAMING_ENDPOINT
          headers = Impl::Util.default_http_headers(@sdk_key, @config)
          opts = {
            headers: headers,
            read_timeout: STREAM_READ_TIMEOUT,
            connect_timeout: @http_config.connect_timeout,
            logger: @logger,
            socket_factory: @http_config.socket_factory,
            reconnect_time: @initial_reconnect_delay,
          }

          @sse = SSE::Client.new(base_uri, **opts) do |client|
            client.on_connect do |headers|
              if headers
                # Per-environment identifier: server sends it on every connect,
                # but it never changes once known so only assign once.
                envid ||= LaunchDarkly::Impl::DataSystem.lookup_header(headers, LD_ENVID_HEADER)
                if LaunchDarkly::Impl::DataSystem.fdv1_fallback_requested?(headers)
                  fdv1_fallback_pending = true
                  fdv1_fallback_ttl = LaunchDarkly::Impl::DataSystem.fdv1_fallback_ttl(headers)
                end
              end
            end

            client.on_event do |event|
              begin
                update = process_message(event, change_set_builder, envid, fdv1_fallback_pending: fdv1_fallback_pending, fdv1_fallback_ttl: fdv1_fallback_ttl)
                next unless update

                if update.state == LaunchDarkly::Interfaces::DataSource::Status::VALID
                  log_connection_result(true)
                  @connection_attempt_started_monotonic = nil
                end

                @lock.synchronize do
                  # The first VALID update on a stream starts a healthy period.
                  if update.state == LaunchDarkly::Interfaces::DataSource::Status::VALID && @reset_timer.nil? && !@stopped.set?
                    timer = Concurrent::ScheduledTask.new(Impl::RetryState::STREAMING_RESET_INTERVAL) do
                      @lock.synchronize do
                        # A failure or a stop cancels the timer, but it can already be running.
                        next unless @reset_timer.equal?(timer)

                        yield LaunchDarkly::Interfaces::DataSystem::Update.new(
                          state: LaunchDarkly::Interfaces::DataSource::Status::VALID,
                          environment_id: envid,
                          reset_threshold_met: true
                        )
                      end
                    end
                    @reset_timer = timer
                    timer.execute
                  end
                  yield update
                end

                # When an update carries the FDv1 Fallback Directive, close the stream
                # so the primary synchronizer is stopped once the directive engages.
                # The consumer has already applied any ChangeSet that came with it.
                if update.fallback_to_fdv1
                  fdv1_fallback_pending = false
                  stop
                end
              rescue JSON::ParserError => e
                @logger.info { "[LDClient] Error parsing stream event; will restart stream: #{e}" }
                @lock.synchronize do
                  # A failure ends the healthy period.
                  @reset_timer&.cancel
                  @reset_timer = nil
                  yield LaunchDarkly::Interfaces::DataSystem::Update.new(
                    state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED,
                    error: LaunchDarkly::Interfaces::DataSource::ErrorInfo.new(
                      LaunchDarkly::Interfaces::DataSource::ErrorInfo::INVALID_DATA,
                      0,
                      e.to_s,
                      Time.now
                    ),
                    environment_id: envid
                  )
                end

                # Re-raise the exception so the SSE implementation can catch it and restart the stream.
                raise
              rescue => e
                @logger.info { "[LDClient] Error while handling stream event; will restart stream: #{e}" }
                @lock.synchronize do
                  # A failure ends the healthy period.
                  @reset_timer&.cancel
                  @reset_timer = nil
                  yield LaunchDarkly::Interfaces::DataSystem::Update.new(
                    state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED,
                    error: LaunchDarkly::Interfaces::DataSource::ErrorInfo.new(
                      LaunchDarkly::Interfaces::DataSource::ErrorInfo::UNKNOWN,
                      0,
                      e.to_s,
                      Time.now
                    ),
                    environment_id: envid
                  )
                end

                # Re-raise the exception so the SSE implementation can catch it and restart the stream.
                raise
              end
            end

            client.on_error do |error|
              log_connection_result(false)
              fallback = false
              fallback_ttl = nil

              if error.respond_to?(:headers) && error.headers
                envid ||= LaunchDarkly::Impl::DataSystem.lookup_header(error.headers, LD_ENVID_HEADER)
                fallback = true if LaunchDarkly::Impl::DataSystem.fdv1_fallback_requested?(error.headers)
                fallback_ttl = LaunchDarkly::Impl::DataSystem.fdv1_fallback_ttl(error.headers)
              end

              update = handle_error(error, envid, fallback, fallback_ttl)
              @lock.synchronize do
                # A failure ends the healthy period.
                @reset_timer&.cancel
                @reset_timer = nil
                yield update if update
              end

              # Stopping after the yield makes sure the update arrives before sync returns.
              stop if update && (update.unexpected_failure || update.fallback_to_fdv1)
            end

            client.query_params do
              selector = ss.selector
              {
                "filter" => @config.payload_filter_key,
                "basis" => (selector.state if selector&.defined?),
              }.compact
            end
          end

          unless @sse
            @logger.error { "[LDClient] Failed to create SSE client for streaming updates" }
            return
          end

          # Client auto-starts in background thread. Wait here until stop() is called.
          @stopped.wait
        end

        #
        # Stops the streaming synchronizer.
        #
        def stop
          @logger.info { "[LDClient] Stopping StreamingDataSourceV2 synchronizer" }
          @sse&.close
          @lock.synchronize do
            @reset_timer&.cancel
            @reset_timer = nil
            @stopped.set
          end
        end

        #
        # Processes a single SSE message and returns an Update if applicable.
        #
        # @param message [SSE::StreamEvent]
        # @param change_set_builder [LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder]
        # @param envid [String, nil]
        # @param fdv1_fallback_pending [Boolean] true when the connect-time
        #   response headers carried the FDv1 Fallback Directive. When set,
        #   the next Update that completes a payload transfer (TRANSFER_NONE
        #   or PAYLOAD_TRANSFERRED) or reports a goodbye is marked with
        #   fallback_to_fdv1: true, so the consumer can engage the FDv1
        #   Fallback Synchronizer after applying any in-flight ChangeSet.
        # @param fdv1_fallback_ttl [Integer, nil] the Fallback TTL of the
        #   pending directive, in seconds
        # @return [LaunchDarkly::Interfaces::DataSystem::Update, nil]
        #
        private def process_message(message, change_set_builder, envid, fdv1_fallback_pending: false, fdv1_fallback_ttl: nil)
          event_type = message.type

          # Handle heartbeat
          if event_type == LaunchDarkly::Interfaces::DataSystem::EventName::HEARTBEAT
            return nil
          end

          @logger.debug { "[LDClient] Stream received #{event_type} message: #{message.data}" }

          case event_type
          when LaunchDarkly::Interfaces::DataSystem::EventName::SERVER_INTENT
            server_intent = LaunchDarkly::Interfaces::DataSystem::ServerIntent.from_h(JSON.parse(message.data, symbolize_names: true))
            change_set_builder.start(server_intent.payload.code)

            if server_intent.payload.code == LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_NONE
              change_set_builder.expect_changes
              return LaunchDarkly::Interfaces::DataSystem::Update.new(
                state: LaunchDarkly::Interfaces::DataSource::Status::VALID,
                environment_id: envid,
                fallback_to_fdv1: fdv1_fallback_pending,
                fallback_ttl: fdv1_fallback_ttl
              )
            end
            nil

          when LaunchDarkly::Interfaces::DataSystem::EventName::PUT_OBJECT
            data = JSON.parse(message.data, symbolize_names: true)
            raise ArgumentError, "put-object data must be an object" unless data.is_a?(Hash)
            raise ArgumentError, "put-object kind must be a string" unless data[:kind].is_a?(String)

            unless LaunchDarkly::Impl::DataSystem::ProtocolV2.unsupported_kind?(data)
              put = LaunchDarkly::Impl::DataSystem::ProtocolV2::PutObject.from_h(data)
              change_set_builder.add_put(put.kind, put.key, put.version, put.object)
            end
            nil

          when LaunchDarkly::Interfaces::DataSystem::EventName::DELETE_OBJECT
            data = JSON.parse(message.data, symbolize_names: true)
            raise ArgumentError, "delete-object data must be an object" unless data.is_a?(Hash)
            raise ArgumentError, "delete-object kind must be a string" unless data[:kind].is_a?(String)

            unless LaunchDarkly::Impl::DataSystem::ProtocolV2.unsupported_kind?(data)
              delete_object = LaunchDarkly::Impl::DataSystem::ProtocolV2::DeleteObject.from_h(data)
              change_set_builder.add_delete(delete_object.kind, delete_object.key, delete_object.version)
            end
            nil

          when LaunchDarkly::Interfaces::DataSystem::EventName::GOODBYE
            goodbye = LaunchDarkly::Impl::DataSystem::ProtocolV2::Goodbye.from_h(JSON.parse(message.data, symbolize_names: true))
            @logger.info { "[LDClient] Goodbye was received from the LaunchDarkly connection with reason: '#{goodbye.reason}'." }
            # The goodbye's own directive takes precedence over a pending one from the connect headers.
            if goodbye.fallback_to_fdv1
              fdv1_fallback_pending = true
              fdv1_fallback_ttl = goodbye.fallback_ttl
            end
            if fdv1_fallback_pending
              LaunchDarkly::Interfaces::DataSystem::Update.new(
                state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED,
                fallback_to_fdv1: true,
                fallback_ttl: fdv1_fallback_ttl,
                environment_id: envid
              )
            end

          when LaunchDarkly::Interfaces::DataSystem::EventName::ERROR
            error = LaunchDarkly::Impl::DataSystem::ProtocolV2::Error.from_h(JSON.parse(message.data, symbolize_names: true))
            @logger.error { "[LDClient] Error on #{error.payload_id}: #{error.reason}" }

            # Reset any previous change events but continue with last server intent
            change_set_builder.reset
            nil

          when LaunchDarkly::Interfaces::DataSystem::EventName::PAYLOAD_TRANSFERRED
            selector = LaunchDarkly::Interfaces::DataSystem::Selector.from_h(JSON.parse(message.data, symbolize_names: true))
            change_set = change_set_builder.finish(selector)

            LaunchDarkly::Interfaces::DataSystem::Update.new(
              state: LaunchDarkly::Interfaces::DataSource::Status::VALID,
              change_set: change_set,
              environment_id: envid,
              fallback_to_fdv1: fdv1_fallback_pending,
              fallback_ttl: fdv1_fallback_ttl
            )

          else
            @logger.info { "[LDClient] Unexpected event found in stream: #{event_type}" }
            nil
          end
        end

        #
        # Handles errors that occur during streaming.
        #
        # @param error [Exception]
        # @param envid [String, nil]
        # @param fallback [Boolean]
        # @param fallback_ttl [Integer, nil]
        # @return [LaunchDarkly::Interfaces::DataSystem::Update, nil]
        #
        private def handle_error(error, envid, fallback, fallback_ttl = nil)
          return nil if @stopped.set?

          update = nil

          case error
          when SSE::Errors::HTTPStatusError
            error_info = LaunchDarkly::Interfaces::DataSource::ErrorInfo.new(
              LaunchDarkly::Interfaces::DataSource::ErrorInfo::ERROR_RESPONSE,
              error.status,
              Impl::Util.http_error_description(error.status, "stream connection"),
              Time.now
            )

            is_recoverable = Impl::Util.http_error_recoverable?(error.status)

            if fallback
              return LaunchDarkly::Interfaces::DataSystem::Update.new(
                state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED,
                error: error_info,
                fallback_to_fdv1: true,
                fallback_ttl: fallback_ttl,
                environment_id: envid,
                unexpected_failure: !is_recoverable
              )
            end

            update = LaunchDarkly::Interfaces::DataSystem::Update.new(
              state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED,
              error: error_info,
              environment_id: envid,
              unexpected_failure: !is_recoverable
            )

            return update unless is_recoverable

            @logger.warn { "[LDClient] #{Impl::Util.http_error_message(error.status, 'stream connection', 'will retry')}" }

          when SSE::Errors::HTTPContentTypeError, SSE::Errors::HTTPProxyError, SSE::Errors::ReadTimeoutError,
               SSE::Errors::StreamClosedByServerError
            @logger.warn { "[LDClient] Network error on stream connection: #{error}, will retry" }

            update = LaunchDarkly::Interfaces::DataSystem::Update.new(
              state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED,
              error: LaunchDarkly::Interfaces::DataSource::ErrorInfo.new(
                LaunchDarkly::Interfaces::DataSource::ErrorInfo::NETWORK_ERROR,
                0,
                error.to_s,
                Time.now
              ),
              environment_id: envid
            )

          else
            @logger.warn { "[LDClient] Unexpected error on stream connection: #{error}, will retry" }

            update = LaunchDarkly::Interfaces::DataSystem::Update.new(
              state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED,
              error: LaunchDarkly::Interfaces::DataSource::ErrorInfo.new(
                LaunchDarkly::Interfaces::DataSource::ErrorInfo::UNKNOWN,
                0,
                error.to_s,
                Time.now
              ),
              environment_id: envid
            )
          end

          update
        end

        private def log_connection_started
          @connection_attempt_start_time = Impl::Util.current_time_millis
          @connection_attempt_started_monotonic = Impl::Util.monotonic_seconds
        end

        private def log_connection_result(is_success)
          return unless @diagnostic_accumulator
          return if @connection_attempt_started_monotonic.nil?

          # The monotonic stamp is both the "attempt in flight" sentinel and the
          # duration base; the wall-clock value is only the reported timestamp.
          elapsed = ((Impl::Util.monotonic_seconds - @connection_attempt_started_monotonic) * 1_000).to_i
          @diagnostic_accumulator.record_stream_init(@connection_attempt_start_time, !is_success, elapsed)
          @connection_attempt_started_monotonic = nil
        end
      end

    end
  end
end
