require 'ld-eventsource'
require 'json'
require 'net/http'
require 'launchdarkly-server-sdk'
require './big_segment_store_fixture'
require './flag_change_listener'
require './hook'
require 'http'

class ClientEntity
  def initialize(log, config)
    @log = log

    opts = {}

    opts[:logger] = log

    # A per-component baseUri set below takes precedence over these.
    service_endpoints = config[:serviceEndpoints]
    if service_endpoints
      opts[:stream_uri] = service_endpoints[:streaming] if service_endpoints[:streaming]
      opts[:base_uri] = service_endpoints[:polling] if service_endpoints[:polling]
      opts[:events_uri] = service_endpoints[:events] if service_endpoints[:events]
    end

    data_system_config = config[:dataSystem]
    if data_system_config
      data_system = LaunchDarkly::DataSystem.custom

      # For FDv2, persistent store config is nested inside dataSystem.store
      persistent_store_config = data_system_config.dig(:store, :persistentDataStore)
      if persistent_store_config
        store, store_mode = build_persistent_store(persistent_store_config)
        data_system.data_store(store, store_mode)
      end

      init_configs = data_system_config[:initializers]
      if init_configs
        initializers = []
        init_configs.each do |init_config|
          polling = init_config[:polling]
          next unless polling

          initializers << build_polling_ds_builder(polling)
        end
        data_system.initializers(initializers)
      end

      sync_configs = data_system_config[:synchronizers]
      if sync_configs && !sync_configs.empty?
        synchronizer_builders = sync_configs.map { |sync_config| build_synchronizer_builder(sync_config) }.compact
        data_system.synchronizers(synchronizer_builders) unless synchronizer_builders.empty?
      end

      # The FDv1 Fallback Synchronizer is wired directly from a top-level
      # dataSystem.fdv1Fallback config block -- the test harness no longer
      # infers it from the FDv2 synchronizer chain.
      fdv1_fallback_config = data_system_config[:fdv1Fallback]
      if fdv1_fallback_config
        data_system.fdv1_compatible_synchronizer(build_fdv1_fallback_builder(fdv1_fallback_config))
      end

      if data_system_config[:payloadFilter]
        opts[:payload_filter_key] = data_system_config[:payloadFilter]
      end

      # Flag overrides are an option of the FDv2 data system configuration.
      data_system.overrides(build_override_source(config[:overrides])) if config[:overrides]

      opts[:data_system_config] = data_system.build
    elsif config[:overrides]
      raise ArgumentError, "flag overrides require the data system to be configured"
    elsif config[:streaming]
      streaming = config[:streaming]
      opts[:stream_uri] = streaming[:baseUri] unless streaming[:baseUri].nil?
      opts[:payload_filter_key] = streaming[:filter] unless streaming[:filter].nil?
      set_optional_time_prop(streaming, :initialRetryDelayMs, opts, :initial_reconnect_delay)
    elsif config[:polling]
      polling = config[:polling]
      opts[:stream] = false
      opts[:base_uri] = polling[:baseUri] unless polling[:baseUri].nil?
      opts[:payload_filter_key] = polling[:filter] unless polling[:filter].nil?
      set_optional_time_prop(polling, :pollIntervalMs, opts, :poll_interval)
    elsif config.dig(:serviceEndpoints, :streaming).nil?
      # With no data source block and no streaming endpoint, read only from the persistent store.
      opts[:use_ldd] = true
    end

    # Configure persistent data store for legacy (non-dataSystem) configurations
    if !data_system_config && config[:persistentDataStore]
      store, _store_mode = build_persistent_store(config[:persistentDataStore])
      opts[:feature_store] = store
    end

    if config[:events]
      events = config[:events]
      opts[:events_uri] = events[:baseUri] if events[:baseUri]
      opts[:capacity] = events[:capacity] if events[:capacity]
      opts[:diagnostic_opt_out] = !events[:enableDiagnostics]
      opts[:all_attributes_private] = !!events[:allAttributesPrivate]
      opts[:private_attributes] = events[:globalPrivateAttributes]
      set_optional_time_prop(events, :flushIntervalMs, opts, :flush_interval)
      opts[:omit_anonymous_contexts] = !!events[:omitAnonymousContexts]
      opts[:compress_events] = !!events[:enableGzip]
    else
      opts[:send_events] = false
    end

    if config[:bigSegments]
      big_segments = config[:bigSegments]
      big_config = { store: BigSegmentStoreFixture.new(big_segments[:callbackUri]) }

      big_config[:context_cache_size] = big_segments[:userCacheSize] if big_segments[:userCacheSize]
      set_optional_time_prop(big_segments, :userCacheTimeMs, big_config, :context_cache_time)
      set_optional_time_prop(big_segments, :statusPollIntervalMs, big_config, :status_poll_interval)
      set_optional_time_prop(big_segments, :staleAfterMs, big_config, :stale_after)

      opts[:big_segments] = LaunchDarkly::BigSegmentsConfig.new(**big_config)
    end

    if config[:tags]
      opts[:application] = {
        :id => config[:tags][:applicationId],
        :version => config[:tags][:applicationVersion],
      }
    end

    if config[:wrapper]
      # The harness sends an empty string for an unset name or version.
      wrapper = config[:wrapper]
      opts[:wrapper_name] = wrapper[:name] unless wrapper[:name].to_s.empty?
      opts[:wrapper_version] = wrapper[:version] unless wrapper[:version].to_s.empty?
    end

    if config[:hooks]
      opts[:hooks] = config[:hooks][:hooks].map do |hook|
        Hook.new(hook[:name], hook[:callbackUri], hook[:data] || {}, hook[:errors] || {})
      end
    end

    startWaitTimeMs = config[:startWaitTimeMs] || 5_000

    @client = LaunchDarkly::LDClient.new(
      config[:credential],
      LaunchDarkly::Config.new(opts),
      startWaitTimeMs / 1_000.0)

    @listeners = ListenerRegistry.new(@client.flag_tracker)
    @parent_components = []
  end

  def initialized?
    @client.initialized?
  end

  def evaluate(params)
    response = {}

    if params[:detail]
      detail = @client.variation_detail(params[:flagKey], params[:context], params[:defaultValue])
      response[:value] = detail.value
      response[:variationIndex] = detail.variation_index
      response[:reason] = detail.reason
    else
      response[:value] = @client.variation(params[:flagKey], params[:context], params[:defaultValue])
    end

    response
  end

  def evaluate_all(params)
    opts = {}
    opts[:client_side_only] = params[:clientSideOnly] || false
    opts[:with_reasons] = params[:withReasons] || false
    opts[:details_only_for_tracked_flags] = params[:detailsOnlyForTrackedFlags] || false

    @client.all_flags_state(params[:context], opts)
  end

  def migration_variation(params)
    default_stage = params[:defaultStage]
    default_stage = default_stage.to_sym if default_stage.respond_to? :to_sym
    stage, _ = @client.migration_variation(params[:key], params[:context], default_stage)
    stage
  end

  def migration_operation(params)
    builder = LaunchDarkly::Migrations::MigratorBuilder.new(@client)
    builder.read_execution_order(params[:readExecutionOrder].to_sym)
    builder.track_latency(params[:trackLatency])
    builder.track_errors(params[:trackErrors])

    callback = ->(endpoint) {
      ->(payload) {
        response = HTTP.post(endpoint, body: payload)

        if response.status.success?
          LaunchDarkly::Result.success(response.body.to_s)
        else
          LaunchDarkly::Result.fail("requested failed with status code #{response.status}")
        end
      }
    }

    consistency = nil
    if params[:trackConsistency]
      consistency = ->(lhs, rhs) { lhs == rhs }
    end

    builder.read(callback.call(params[:oldEndpoint]), callback.call(params[:newEndpoint]), consistency)
    builder.write(callback.call(params[:oldEndpoint]), callback.call(params[:newEndpoint]))

    migrator = builder.build

    return migrator if migrator.is_a? String

    if params[:operation] == LaunchDarkly::Migrations::OP_READ.to_s
      result = migrator.read(params[:key], params[:context], params[:defaultStage].to_sym, params[:payload])
      result.success? ? result.value : result.error
    else
      result = migrator.write(params[:key], params[:context], params[:defaultStage].to_sym, params[:payload])
      result.authoritative.success? ? result.authoritative.value : result.authoritative.error
    end
  end

  def context_comparison(params)
    context1 = build_context_from_params(params[:context1])
    context2 = build_context_from_params(params[:context2])

    context1 == context2
  end

  def secure_mode_hash(params)
    @client.secure_mode_hash(params[:context])
  end

  def track(params)
    @client.track(params[:eventKey], params[:context], params[:data], params[:metricValue])
  end

  def identify(params)
    @client.identify(params[:context])
  end

  def flush_events
    @client.flush
  end

  def get_big_segment_store_status
    status = @client.big_segment_store_status_provider.status
    { available: status.available, stale: status.stale }
  end

  def log
    @log
  end

  def register_flag_change_listener(params)
    @listeners.register_flag_change_listener(params[:listenerId], params[:callbackUri])
  end

  def register_flag_value_change_listener(params)
    context = LaunchDarkly::LDContext.create(params[:context])
    @listeners.register_flag_value_change_listener(
      params[:listenerId],
      params[:flagKey],
      context,
      params[:callbackUri]
    )
  end

  def unregister_listener(params)
    @listeners.unregister(params[:listenerId])
  end

  #
  # Simulates a fork: the client re-initializes as it does in a child process, in this process.
  #
  # After a real fork, the components from before postfork keep running in the parent process, and
  # the child has none of their threads. Here they keep running in this process. The client does
  # not stop them, so this entity stops them when it closes.
  #
  # Listeners of a parent process do not exist in a child, so this entity removes them. New listeners
  # go on the flag tracker of the new data system.
  #
  def postfork
    @listeners.close_all
    @parent_components << [:@data_system, :@event_processor, :@big_segment_store_manager].map do |name|
      @client.instance_variable_get(name)
    end
    @client.postfork
    @listeners = ListenerRegistry.new(@client.flag_tracker)
  end

  def close
    begin
      @listeners.close_all
    ensure
      @client.close
    end
  ensure
    @parent_components.flatten.compact.each { |component| stop_parent_component(component) }
    @log.info("Test ended")
  end

  #
  # Stops a component from before postfork. The old and new big segment store managers share the
  # big segment store, and the client already stopped it. Thus only the poll task of an old manager
  # stops here.
  #
  private def stop_parent_component(component)
    if component.is_a?(LaunchDarkly::Impl::BigSegmentStoreManager)
      component.instance_variable_get(:@poll_worker)&.stop
    else
      component.stop
    end
  rescue => e
    @log.warn("Couldn't stop a component from before postfork: #{e.message}")
  end

  #
  # Helper to convert millisecond time properties to seconds.
  # Only sets the output if the input value is present.
  #
  # @param params_in [Hash] Input parameters hash
  # @param name_in [Symbol] Key name in input hash (e.g., :pollIntervalMs)
  # @param params_out [Hash] Output parameters hash
  # @param name_out [Symbol] Key name in output hash (e.g., :poll_interval)
  #
  private def set_optional_time_prop(params_in, name_in, params_out, name_out)
    value = params_in[name_in]
    params_out[name_out] = value / 1_000.0 if value
  end

  private def build_context_from_params(params)
    return build_single_context_from_attribute_definitions(params[:single]) unless params[:single].nil?

    contexts = params[:multi].map do |param|
      build_single_context_from_attribute_definitions(param)
    end

    LaunchDarkly::LDContext.create_multi(contexts)
  end

  private def build_single_context_from_attribute_definitions(params)
    context = {kind: params[:kind], key: params[:key]}

    params[:attributes]&.each do |attribute|
      context[attribute[:name]] = attribute[:value]
    end

    if params[:privateAttributes]
      context[:_meta] = {
        privateAttributes: params[:privateAttributes].map do |attribute|
          # LDContext.create re-parses each _meta private attribute as a
          # reference string, so hand it the raw path rather than a Reference
          # object. For a literal name this is the escaped single-component
          # form (e.g. "/address/street" -> "/~1address~1street").
          if attribute[:literal]
            LaunchDarkly::Reference.create_literal(attribute[:value]).raw_path
          else
            LaunchDarkly::Reference.create(attribute[:value]).raw_path
          end
        end,
      }
    end

    LaunchDarkly::LDContext.create(context)
  end

  #
  # Builds a synchronizer builder from the contract test configuration.
  #
  # @param sync_config [Hash, nil] The synchronizer configuration (primary or secondary)
  # @return [Object, nil] Returns the configured builder or nil
  #
  private def build_synchronizer_builder(sync_config)
    return nil unless sync_config

    streaming = sync_config[:streaming]
    if streaming
      build_streaming_ds_builder(streaming)
    elsif sync_config[:polling]
      build_polling_ds_builder(sync_config[:polling])
    end
  end

  #
  # Builds a streaming data source builder with the configured parameters.
  #
  # @param streaming_config [Hash] The streaming configuration
  # @return [Object] Returns the configured streaming builder
  #
  private def build_streaming_ds_builder(streaming_config)
    builder = LaunchDarkly::DataSystem.streaming_ds_builder
    builder.base_uri(streaming_config[:baseUri]) if streaming_config[:baseUri]
    builder.initial_reconnect_delay(streaming_config[:initialRetryDelayMs] / 1_000.0) if streaming_config[:initialRetryDelayMs]
    builder
  end

  #
  # Builds a polling data source builder with the configured parameters.
  #
  # @param polling_config [Hash] The polling configuration
  # @return [Object] Returns the configured polling builder
  #
  private def build_polling_ds_builder(polling_config)
    builder = LaunchDarkly::DataSystem.polling_ds_builder
    builder.base_uri(polling_config[:baseUri]) if polling_config[:baseUri]
    builder.poll_interval(polling_config[:pollIntervalMs] / 1_000.0) if polling_config[:pollIntervalMs]
    builder
  end

  #
  # Builds an FDv1 fallback polling data source builder from the dedicated
  # `dataSystem.fdv1Fallback` config block. This block has the same shape as
  # a polling config (`baseUri`, `pollIntervalMs`).
  #
  # @param fdv1_fallback_config [Hash] The FDv1 fallback configuration
  # @return [Object] Returns the configured FDv1 fallback builder
  #
  private def build_fdv1_fallback_builder(fdv1_fallback_config)
    builder = LaunchDarkly::DataSystem.fdv1_fallback_ds_builder
    builder.base_uri(fdv1_fallback_config[:baseUri]) if fdv1_fallback_config[:baseUri]
    builder.poll_interval(fdv1_fallback_config[:pollIntervalMs] / 1_000.0) if fdv1_fallback_config[:pollIntervalMs]
    builder
  end

  #
  # Builds the file-based override source from the `overrides` block of the contract test
  # configuration.
  #
  # @param overrides_config [Hash] the overrides configuration
  # @return [Object] a builder for LaunchDarkly::DataSystem::ConfigBuilder#overrides
  #
  private def build_override_source(overrides_config)
    options = { paths: overrides_config[:filePaths] }
    if overrides_config[:duplicateKeysHandling]
      options[:duplicate_keys_handling] = overrides_config[:duplicateKeysHandling].to_sym
    end
    options[:change_detection] = overrides_config[:changeDetection].to_sym if overrides_config[:changeDetection]
    set_optional_time_prop(overrides_config, :pollIntervalMs, options, :poll_interval)
    LaunchDarkly::Integrations::FileData.override_source(options)
  end

  #
  # Builds a persistent data store from the contract test configuration.
  #
  # @param persistent_store_config [Hash] The persistentDataStore configuration
  # @return [Array<Object, Symbol>] Returns [store, store_mode]
  #
  private def build_persistent_store(persistent_store_config)
    store_config = {}
    store_config[:prefix] = persistent_store_config[:store][:prefix] if persistent_store_config[:store][:prefix]

    case persistent_store_config[:cache][:mode]
    when 'off'
      store_config[:expiration] = 0
    when 'infinite'
      # NOTE: We don't actually support infinite cache mode, so we'll just set it to nil for now. This uses a default
      # 15 second expiration time in the SDK, which is long enough to pass any test.
      store_config[:expiration] = nil
    when 'ttl'
      store_config[:expiration] = persistent_store_config[:cache][:ttl]
    end

    store = case persistent_store_config[:store][:type]
            when 'redis'
              store_config[:redis_url] = persistent_store_config[:store][:dsn]
              LaunchDarkly::Integrations::Redis.new_feature_store(store_config)
            when 'consul'
              # The DSN is a bare host:port. The Consul client needs a URL.
              dsn = persistent_store_config[:store][:dsn]
              store_config[:url] = dsn.include?('://') ? dsn : "http://#{dsn}" if dsn
              LaunchDarkly::Integrations::Consul.new_feature_store(store_config)
            when 'dynamodb'
              # The store recovery tests need a failed write to raise an error at once. By default, the
              # client retries a failed request, and a retry can hide a short store outage.
              client = Aws::DynamoDB::Client.new(
                region: 'us-east-1',
                credentials: Aws::Credentials.new('dummy', 'dummy', 'dummy'),
                endpoint: persistent_store_config[:store][:dsn],
                retry_mode: 'standard',
                max_attempts: 1
              )
              store_config[:existing_client] = client
              LaunchDarkly::Integrations::DynamoDB.new_feature_store('sdk-contract-tests', store_config)
            end

    store_mode = persistent_store_config[:mode] == 'read' ?
      LaunchDarkly::Interfaces::DataSystem::DataStoreMode::READ_ONLY :
      LaunchDarkly::Interfaces::DataSystem::DataStoreMode::READ_WRITE

    [store, store_mode]
  end
end
