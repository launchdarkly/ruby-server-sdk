# frozen_string_literal: true

require "ldclient-rb/interfaces"
require "ldclient-rb/interfaces/data_system"
require "ldclient-rb/impl/data_system"
require "ldclient-rb/impl/data_system/protocolv2"
require "ldclient-rb/data_system/polling_data_source_builder"
require "ldclient-rb/impl/data_source/requestor"
require "ldclient-rb/impl/retry_state"
require "ldclient-rb/impl/util"
require "concurrent"
require "json"
require "uri"
require "http"

module LaunchDarkly
  module Impl
    module DataSystem
      FDV2_POLLING_ENDPOINT = "/sdk/poll"
      FDV1_POLLING_ENDPOINT = "/sdk/latest-all"

      LD_ENVID_HEADER = "X-LD-EnvID"
      LD_FD_FALLBACK_HEADER = "X-LD-FD-Fallback"
      LD_FD_FALLBACK_TTL_HEADER = "X-LD-FD-Fallback-TTL"

      #
      # Reports whether the response headers signal that the SDK should fall
      # back to the FDv1 protocol. Lookup is case-insensitive so callers do
      # not need to know whether the header map preserves canonical casing
      # (e.g. {HTTP::Headers}) or has been normalized to lowercase (e.g.
      # {HTTPPollingRequester#fetch}).
      #
      # @param headers [#[], Hash, nil]
      # @return [Boolean]
      #
      def self.fdv1_fallback_requested?(headers)
        return false if headers.nil?
        value = lookup_header(headers, LD_FD_FALLBACK_HEADER)
        # http gem returns arrays for repeated headers; normalize to a string.
        value = value.first if value.is_a?(Array)
        value.is_a?(String) && value.casecmp?('true')
      end

      #
      # Returns the Fallback TTL of the FDv1 Fallback Directive in the response headers.
      #
      # @param headers [#[], Hash, nil]
      # @return [Integer, nil] the TTL in whole seconds, or nil if there is no directive or its TTL header is missing or malformed
      #
      def self.fdv1_fallback_ttl(headers)
        return nil unless fdv1_fallback_requested?(headers)

        value = lookup_header(headers, LD_FD_FALLBACK_TTL_HEADER)
        value = value.first if value.is_a?(Array)
        Integer(value, 10, exception: false) if value.is_a?(String)
      end

      # The largest response body that discard_response_body reads to keep the connection.
      # A larger body costs more to read than a new connection costs to open.
      # The value is the same as the limit that http.rb 6.x uses before it reuses a connection.
      MAX_DISCARDED_BODY_BYTES = 1_048_576

      #
      # Reads and discards the body of a response that is returned without being parsed.
      # The persistent connection can be reused only after the body is fully read.
      # The body is read in chunks, and no chunk is kept.
      # If the body is longer than MAX_DISCARDED_BODY_BYTES, or if reading it fails,
      # the connection is closed so that the next request opens a new one.
      # The connection is also closed after a 304 response that has a Content-Length.
      #
      # @param response [HTTP::Response]
      # @param http_client [HTTP::Client]
      # @param logger [Logger]
      #
      def self.discard_response_body(response, http_client, logger)
        # A 304 response has no body, but its Content-Length can give the size of the unchanged payload.
        # The HTTP client then waits for that many bytes until the read times out. Do not read the body.
        # MAX_DISCARDED_BODY_BYTES does not apply: the server sends no bytes, so a read waits for any length.
        return close_http_client(http_client) if response.status.code == 304 && response.content_length.to_i > 0

        # Count the bytes that are read. The Content-Length of a response can be missing or wrong.
        bytes_read = 0
        response.body.each do |chunk|
          bytes_read += chunk.bytesize
          return close_http_client(http_client) if bytes_read > MAX_DISCARDED_BODY_BYTES
        end
      rescue StandardError => e
        logger.warn { "[LDClient] Error reading polling response body: #{e.inspect}" }
        close_http_client(http_client)
      end

      #
      # Closes an HTTP client so that its next request opens a new connection.
      #
      # @param http_client [HTTP::Client]
      #
      def self.close_http_client(http_client)
        http_client.close
      rescue StandardError
        # Ignored
      end

      #
      # Performs a case-insensitive header lookup that works with both
      # case-insensitive header containers (e.g. `HTTP::Headers`) and plain
      # Ruby hashes -- including hashes whose keys we have downcased
      # ourselves before reaching this code path.
      #
      # @param headers [#[], Hash]
      # @param name [String]
      # @return [String, Array, nil]
      #
      def self.lookup_header(headers, name)
        return nil if headers.nil?

        if headers.is_a?(Hash)
          # Plain hash: try canonical case, then exact lowercase, then a
          # case-insensitive scan as a final fallback.
          value = headers[name]
          return value unless value.nil?

          downcased = name.downcase
          value = headers[downcased]
          return value unless value.nil?

          headers.each_pair do |key, val|
            return val if key.to_s.downcase == downcased
          end
          return nil
        end

        # Non-hash container (e.g. HTTP::Headers). Lookup via [] is
        # already case-insensitive on those types.
        return headers[name] if headers.respond_to?(:[])

        nil
      end

      #
      # PollingDataSource is a data source that can retrieve information from
      # LaunchDarkly either as an Initializer or as a Synchronizer.
      #
      class PollingDataSource
        include LaunchDarkly::Interfaces::DataSystem::Initializer
        include LaunchDarkly::Interfaces::DataSystem::Synchronizer

        attr_reader :name

        # @return [Float] Polling interval in seconds
        attr_reader :poll_interval

        #
        # @param poll_interval [Float] Polling interval in seconds
        # @param requester [Requester] The requester to use for fetching data
        # @param logger [Logger] The logger
        #
        def initialize(poll_interval, requester, logger)
          @requester = requester
          @poll_interval = poll_interval
          @logger = logger
          @interrupt_event = Concurrent::Event.new
          @stop = Concurrent::Event.new
          @name = "PollingDataSourceV2"
        end

        #
        # Fetch returns a {LaunchDarkly::Interfaces::DataSystem::FetchResult}
        # wrapping a Basis (or an error) and the FDv1 Fallback Directive
        # signal carried on the server response.
        #
        # @param ss [LaunchDarkly::Interfaces::DataSystem::SelectorStore]
        # @return [LaunchDarkly::Interfaces::DataSystem::FetchResult]
        #
        def fetch(ss)
          poll(ss)
        ensure
          # Ensure the requester is stopped to avoid leaving open connections.
          @requester.stop if @requester.respond_to?(:stop)
        end

        #
        # sync begins the synchronization process for the data source, yielding
        # Update objects until the connection is closed or an unrecoverable error
        # occurs.
        #
        # @param ss [LaunchDarkly::Interfaces::DataSystem::SelectorStore]
        # @yieldparam update [LaunchDarkly::Interfaces::DataSystem::Update]
        #
        def sync(ss)
          @logger.info { "[LDClient] Starting PollingDataSourceV2 synchronizer" }

          # The number of successful polls in a row.
          successes = 0

          until @stop.set?
            result = @requester.fetch(ss.selector)
            fallback = LaunchDarkly::Impl::DataSystem.fdv1_fallback_requested?(result.headers)
            fallback_ttl = LaunchDarkly::Impl::DataSystem.fdv1_fallback_ttl(result.headers)
            envid = LaunchDarkly::Impl::DataSystem.lookup_header(result.headers, LD_ENVID_HEADER)

            if !result.success?
              successes = 0
              if result.exception.is_a?(LaunchDarkly::Impl::DataSource::UnexpectedResponseError)
                error_info = LaunchDarkly::Interfaces::DataSource::ErrorInfo.new(
                  LaunchDarkly::Interfaces::DataSource::ErrorInfo::ERROR_RESPONSE,
                  result.exception.status,
                  Impl::Util.http_error_description(result.exception.status, "polling request"),
                  Time.now
                )

                status_code = result.exception.status
                if Impl::Util.http_error_recoverable?(status_code)
                  yield LaunchDarkly::Interfaces::DataSystem::Update.new(
                    state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED,
                    error: error_info,
                    environment_id: envid,
                    fallback_to_fdv1: fallback,
                    fallback_ttl: fallback_ttl
                  )
                  break if @interrupt_event.wait(@poll_interval)
                  next
                end

                yield LaunchDarkly::Interfaces::DataSystem::Update.new(
                  state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED,
                  error: error_info,
                  environment_id: envid,
                  fallback_to_fdv1: fallback,
                  fallback_ttl: fallback_ttl,
                  unexpected_failure: true
                )
                break
              end

              error_info = LaunchDarkly::Interfaces::DataSource::ErrorInfo.new(
                LaunchDarkly::Interfaces::DataSource::ErrorInfo::NETWORK_ERROR,
                0,
                result.error,
                Time.now
              )

              yield LaunchDarkly::Interfaces::DataSystem::Update.new(
                state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED,
                error: error_info,
                environment_id: envid,
                fallback_to_fdv1: fallback,
                fallback_ttl: fallback_ttl
              )
            elsif result.value.is_a?(LaunchDarkly::Impl::DataSystem::ProtocolV2::Goodbye)
              goodbye = result.value
              @logger.info { "[LDClient] Goodbye was received from the LaunchDarkly connection with reason: '#{goodbye.reason}'." }
              # The goodbye's own directive takes precedence over the header's.
              if goodbye.fallback_to_fdv1
                fallback = true
                fallback_ttl = goodbye.fallback_ttl
              end
              if fallback
                yield LaunchDarkly::Interfaces::DataSystem::Update.new(
                  state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED,
                  environment_id: envid,
                  fallback_to_fdv1: true,
                  fallback_ttl: fallback_ttl
                )
                break
              end
            else
              successes += 1
              yield LaunchDarkly::Interfaces::DataSystem::Update.new(
                state: LaunchDarkly::Interfaces::DataSource::Status::VALID,
                change_set: result.value,
                environment_id: envid,
                fallback_to_fdv1: fallback,
                fallback_ttl: fallback_ttl,
                reset_threshold_met: successes == Impl::RetryState::POLLING_RESET_SUCCESSES
              )
            end

            break if @interrupt_event.wait(@poll_interval)
          end
        ensure
          # Ensure the requester is stopped to avoid leaving open connections.
          @requester.stop if @requester.respond_to?(:stop)
        end

        #
        # Stops the synchronizer.
        #
        def stop
          @logger.info { "[LDClient] Stopping PollingDataSourceV2 synchronizer" }
          @stop.set
          @interrupt_event.set
        end

        #
        # @param ss [LaunchDarkly::Interfaces::DataSystem::SelectorStore]
        # @return [LaunchDarkly::Interfaces::DataSystem::FetchResult]
        #
        private def poll(ss)
          # Default these so the rescue clause has defined values even when an
          # exception is raised before the header read below has had a chance to run.
          fallback = false
          fallback_ttl = nil
          result = @requester.fetch(ss.selector)
          fallback = LaunchDarkly::Impl::DataSystem.fdv1_fallback_requested?(result.headers)
          fallback_ttl = LaunchDarkly::Impl::DataSystem.fdv1_fallback_ttl(result.headers)

          unless result.success?
            if result.exception.is_a?(LaunchDarkly::Impl::DataSource::UnexpectedResponseError)
              status_code = result.exception.status
              http_error_message_result = Impl::Util.http_error_message(
                status_code, "polling request", "will retry"
              )
              @logger.warn { "[LDClient] #{http_error_message_result}" } if Impl::Util.http_error_recoverable?(status_code)
              return LaunchDarkly::Interfaces::DataSystem::FetchResult.new(
                result: LaunchDarkly::Result.fail(http_error_message_result, result.exception),
                fallback_to_fdv1: fallback,
                fallback_ttl: fallback_ttl
              )
            end

            return LaunchDarkly::Interfaces::DataSystem::FetchResult.new(
              result: LaunchDarkly::Result.fail(result.error || 'Failed to request payload', result.exception),
              fallback_to_fdv1: fallback,
              fallback_ttl: fallback_ttl
            )
          end

          if result.value.is_a?(LaunchDarkly::Impl::DataSystem::ProtocolV2::Goodbye)
            goodbye = result.value
            @logger.info { "[LDClient] Goodbye was received from the LaunchDarkly connection with reason: '#{goodbye.reason}'." }
            # The goodbye's own directive takes precedence over the header's.
            if goodbye.fallback_to_fdv1
              fallback = true
              fallback_ttl = goodbye.fallback_ttl
            end
            return LaunchDarkly::Interfaces::DataSystem::FetchResult.new(
              result: LaunchDarkly::Result.fail("Polling response sent goodbye: #{goodbye.reason}"),
              fallback_to_fdv1: fallback,
              fallback_ttl: fallback_ttl
            )
          end

          change_set = result.value
          env_id = LaunchDarkly::Impl::DataSystem.lookup_header(result.headers, LD_ENVID_HEADER)
          env_id = nil unless env_id.is_a?(String)

          basis = LaunchDarkly::Interfaces::DataSystem::Basis.new(
            change_set: change_set,
            persist: change_set.selector.defined?,
            environment_id: env_id
          )

          LaunchDarkly::Interfaces::DataSystem::FetchResult.new(
            result: LaunchDarkly::Result.success(basis),
            fallback_to_fdv1: fallback,
            fallback_ttl: fallback_ttl
          )
        rescue => e
          # An exception can fire after we have already read the response
          # headers (e.g. a malformed change_set whose selector is nil makes
          # change_set.selector.defined? raise). Carry the computed fallback
          # signal through so the directive is not silently dropped.
          msg = "Error: Exception encountered when updating flags. #{e}"
          @logger.error { "[LDClient] #{msg}" }
          @logger.debug { "[LDClient] Exception trace: #{e.backtrace}" }
          LaunchDarkly::Interfaces::DataSystem::FetchResult.new(
            result: LaunchDarkly::Result.fail(msg, e),
            fallback_to_fdv1: fallback,
            fallback_ttl: fallback_ttl
          )
        end
      end

      #
      # HTTPPollingRequester is a Requester that uses HTTP to make
      # requests to the FDv2 polling endpoint.
      #
      class HTTPPollingRequester
        include LaunchDarkly::DataSystem::Requester

        #
        # @param sdk_key [String]
        # @param http_config [HttpConfigOptions] HTTP connection settings
        # @param config [LaunchDarkly::Config] Used for global header settings
        #
        def initialize(sdk_key, http_config, config)
          @etag = nil
          @config = config
          @sdk_key = sdk_key
          @poll_uri = http_config.base_uri + FDV2_POLLING_ENDPOINT
          @http_client = Impl::Util.new_http_client(http_config)
            .use(:auto_inflate)
            .headers("Accept-Encoding" => "gzip")
        end

        #
        # @param selector [LaunchDarkly::Interfaces::DataSystem::Selector, nil]
        # @return [Result]
        #
        def fetch(selector)
          query_params = []
          query_params << ["filter", @config.payload_filter_key] unless @config.payload_filter_key.nil?

          if selector && selector.defined?
            query_params << ["basis", selector.state]
          end

          uri = @poll_uri
          if query_params.any?
            filter_query = URI.encode_www_form(query_params)
            uri = "#{uri}?#{filter_query}"
          end

          headers = {}
          Impl::Util.default_http_headers(@sdk_key, @config).each { |k, v| headers[k] = v }
          headers["If-None-Match"] = @etag unless @etag.nil?

          begin
            response = @http_client.request("GET", uri, headers: headers)
            status = response.status.code
            response_headers = response.headers.to_h.transform_keys(&:downcase)

            if status >= 400 || status == 304
              LaunchDarkly::Impl::DataSystem.discard_response_body(response, @http_client, @config.logger)
            end

            if status >= 400
              return LaunchDarkly::Result.fail(
                "HTTP error #{status}",
                LaunchDarkly::Impl::DataSource::UnexpectedResponseError.new(status),
                response_headers
              )
            end

            if status == 304
              return LaunchDarkly::Result.success(LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.no_changes, response_headers)
            end

            body = response.to_s
            data = JSON.parse(body, symbolize_names: true)
            etag = response_headers["etag"]

            @config.logger.debug { "[LDClient] #{uri} response status:[#{status}] ETag:[#{etag}]" }

            changeset_result = LaunchDarkly::Impl::DataSystem.polling_payload_to_changeset(data)
            if changeset_result.success?
              # A goodbye carries no data, so its ETag is not stored.
              @etag = etag unless changeset_result.value.is_a?(LaunchDarkly::Impl::DataSystem::ProtocolV2::Goodbye)
              LaunchDarkly::Result.success(changeset_result.value, response_headers)
            else
              LaunchDarkly::Result.fail(changeset_result.error, changeset_result.exception, response_headers)
            end
          rescue JSON::ParserError => e
            LaunchDarkly::Result.fail("Failed to parse JSON: #{e.message}", e, response_headers)
          rescue => e
            # The body of the response can be partly read. Close the connection so that the next request opens a new one.
            LaunchDarkly::Impl::DataSystem.close_http_client(@http_client)
            LaunchDarkly::Result.fail("Network error: #{e.message}", e)
          end
        end

        #
        # Closes the HTTP client and releases any persistent connections.
        #
        def stop
          begin
            @http_client.close if @http_client
          rescue
          end
        end
      end

      #
      # HTTPFDv1PollingRequester is a Requester that uses HTTP to make
      # requests to the FDv1 polling endpoint.
      #
      class HTTPFDv1PollingRequester
        include LaunchDarkly::DataSystem::Requester

        #
        # @param sdk_key [String]
        # @param http_config [HttpConfigOptions] HTTP connection settings
        # @param config [LaunchDarkly::Config] Used for global header settings and payload_filter_key
        #
        def initialize(sdk_key, http_config, config)
          @etag = nil
          @config = config
          @sdk_key = sdk_key
          @poll_uri = http_config.base_uri + FDV1_POLLING_ENDPOINT
          @http_client = Impl::Util.new_http_client(http_config)
            .use(:auto_inflate)
            .headers("Accept-Encoding" => "gzip")
        end

        #
        # @param selector [LaunchDarkly::Interfaces::DataSystem::Selector, nil]
        # @return [Result]
        #
        def fetch(selector)
          query_params = []
          query_params << ["filter", @config.payload_filter_key] unless @config.payload_filter_key.nil?

          uri = @poll_uri
          if query_params.any?
            filter_query = URI.encode_www_form(query_params)
            uri = "#{uri}?#{filter_query}"
          end

          headers = {}
          Impl::Util.default_http_headers(@sdk_key, @config).each { |k, v| headers[k] = v }
          headers["If-None-Match"] = @etag unless @etag.nil?

          begin
            response = @http_client.request("GET", uri, headers: headers)
            status = response.status.code
            response_headers = response.headers.to_h.transform_keys(&:downcase)

            if status >= 400 || status == 304
              LaunchDarkly::Impl::DataSystem.discard_response_body(response, @http_client, @config.logger)
            end

            if status >= 400
              return LaunchDarkly::Result.fail(
                "HTTP error #{status}",
                LaunchDarkly::Impl::DataSource::UnexpectedResponseError.new(status),
                response_headers
              )
            end

            if status == 304
              return LaunchDarkly::Result.success(LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.no_changes, response_headers)
            end

            body = response.to_s
            data = JSON.parse(body, symbolize_names: true)
            etag = response_headers["etag"]

            @config.logger.debug { "[LDClient] #{uri} response status:[#{status}] ETag:[#{etag}]" }

            changeset_result = LaunchDarkly::Impl::DataSystem.fdv1_polling_payload_to_changeset(data)
            if changeset_result.success?
              @etag = etag
              LaunchDarkly::Result.success(changeset_result.value, response_headers)
            else
              LaunchDarkly::Result.fail(changeset_result.error, changeset_result.exception, response_headers)
            end
          rescue JSON::ParserError => e
            LaunchDarkly::Result.fail("Failed to parse JSON: #{e.message}", e, response_headers)
          rescue => e
            # The body of the response can be partly read. Close the connection so that the next request opens a new one.
            LaunchDarkly::Impl::DataSystem.close_http_client(@http_client)
            LaunchDarkly::Result.fail("Network error: #{e.message}", e)
          end
        end

        #
        # Closes the HTTP client and releases any persistent connections.
        #
        def stop
          begin
            @http_client.close if @http_client
          rescue
          end
        end
      end

      #
      # Converts a polling payload into a ChangeSet.
      #
      # @param data [Hash] The polling payload
      # @return [LaunchDarkly::Result<LaunchDarkly::Interfaces::DataSystem::ChangeSet, String>] Result containing ChangeSet on success, or error message on failure
      #
      def self.polling_payload_to_changeset(data)
        unless data[:events].is_a?(Array)
          return LaunchDarkly::Result.fail("Invalid payload: 'events' key is missing or not a list")
        end

        builder = LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.new

        data[:events].each do |event|
          unless event.is_a?(Hash)
            return LaunchDarkly::Result.fail("Invalid payload: 'events' must be a list of objects")
          end

          next unless event[:event]

          case event[:event].to_sym
          when LaunchDarkly::Interfaces::DataSystem::EventName::SERVER_INTENT
            begin
              server_intent = LaunchDarkly::Interfaces::DataSystem::ServerIntent.from_h(event[:data])
            rescue ArgumentError => e
              return LaunchDarkly::Result.fail("Invalid JSON in server intent", e)
            end

            if server_intent.payload.code == LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_NONE
              return LaunchDarkly::Result.success(LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.no_changes)
            end

            builder.start(server_intent.payload.code)

          when LaunchDarkly::Interfaces::DataSystem::EventName::PUT_OBJECT
            unless event[:data].is_a?(Hash)
              return LaunchDarkly::Result.fail("Invalid payload: 'put-object' data must be an object")
            end
            unless event[:data][:kind].is_a?(String)
              return LaunchDarkly::Result.fail("Invalid payload: 'put-object' kind must be a string")
            end

            next if LaunchDarkly::Impl::DataSystem::ProtocolV2.unsupported_kind?(event[:data])

            begin
              put = LaunchDarkly::Impl::DataSystem::ProtocolV2::PutObject.from_h(event[:data])
            rescue ArgumentError => e
              return LaunchDarkly::Result.fail("Invalid JSON in put object", e)
            end

            builder.add_put(put.kind, put.key, put.version, put.object)

          when LaunchDarkly::Interfaces::DataSystem::EventName::DELETE_OBJECT
            unless event[:data].is_a?(Hash)
              return LaunchDarkly::Result.fail("Invalid payload: 'delete-object' data must be an object")
            end
            unless event[:data][:kind].is_a?(String)
              return LaunchDarkly::Result.fail("Invalid payload: 'delete-object' kind must be a string")
            end

            next if LaunchDarkly::Impl::DataSystem::ProtocolV2.unsupported_kind?(event[:data])

            begin
              delete_object = LaunchDarkly::Impl::DataSystem::ProtocolV2::DeleteObject.from_h(event[:data])
            rescue ArgumentError => e
              return LaunchDarkly::Result.fail("Invalid JSON in delete object", e)
            end

            builder.add_delete(delete_object.kind, delete_object.key, delete_object.version)

          when LaunchDarkly::Interfaces::DataSystem::EventName::GOODBYE
            unless event[:data].is_a?(Hash)
              return LaunchDarkly::Result.fail("Invalid payload: 'goodbye' data must be an object")
            end

            begin
              goodbye = LaunchDarkly::Impl::DataSystem::ProtocolV2::Goodbye.from_h(event[:data])
            rescue ArgumentError => e
              return LaunchDarkly::Result.fail("Invalid JSON in goodbye", e)
            end

            return LaunchDarkly::Result.success(goodbye)

          when LaunchDarkly::Interfaces::DataSystem::EventName::PAYLOAD_TRANSFERRED
            begin
              selector = LaunchDarkly::Interfaces::DataSystem::Selector.from_h(event[:data])
              changeset = builder.finish(selector)
              return LaunchDarkly::Result.success(changeset)
            rescue ArgumentError, RuntimeError => e
              return LaunchDarkly::Result.fail("Invalid JSON in payload transferred object", e)
            end
          end
        end

        LaunchDarkly::Result.fail("didn't receive any known protocol events in polling payload")
      end

      #
      # Converts an FDv1 polling payload into a ChangeSet.
      #
      # @param data [Hash] The FDv1 polling payload
      # @return [LaunchDarkly::Result<LaunchDarkly::Interfaces::DataSystem::ChangeSet, String>] Result containing ChangeSet on success, or error message on failure
      #
      def self.fdv1_polling_payload_to_changeset(data)
        builder = LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.new
        builder.start(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL)
        selector = LaunchDarkly::Interfaces::DataSystem::Selector.no_selector

        kind_mappings = [
          [LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG, :flags],
          [LaunchDarkly::Interfaces::DataSystem::ObjectKind::SEGMENT, :segments],
        ]

        kind_mappings.each do |kind, fdv1_key|
          kind_data = data[fdv1_key]
          next if kind_data.nil?

          unless kind_data.is_a?(Hash)
            return LaunchDarkly::Result.fail("Invalid format: #{fdv1_key} is not an object")
          end

          kind_data.each do |key, flag_or_segment|
            unless flag_or_segment.is_a?(Hash)
              return LaunchDarkly::Result.fail("Invalid format: #{key} is not an object")
            end

            version = flag_or_segment[:version]
            return LaunchDarkly::Result.fail("Invalid format: #{key} does not have a version set") if version.nil?

            builder.add_put(kind, key, version, flag_or_segment)
          end
        end

        LaunchDarkly::Result.success(builder.finish(selector))
      end

    end
  end
end
