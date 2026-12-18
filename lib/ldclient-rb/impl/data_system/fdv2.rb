# frozen_string_literal: true

require "concurrent"
require "ldclient-rb/config"
require "ldclient-rb/impl/data_system"
require "ldclient-rb/impl/data_store/store"
require "ldclient-rb/impl/data_store/feature_store_client_wrapper"
require "ldclient-rb/impl/data_source/status_provider"
require "ldclient-rb/impl/data_store/status_provider"
require "ldclient-rb/impl/broadcaster"
require "ldclient-rb/impl/overrides"
require "ldclient-rb/impl/repeating_task"
require "ldclient-rb/impl/util"
require "ldclient-rb/interfaces/data_system"

module LaunchDarkly
  module Impl
    module DataSystem
      #
      # Represents the possible outcomes from consuming synchronizer results.
      #
      # Used by {FDv2#consume_synchronizer_results} to indicate what action the
      # synchronizer loop should take next.
      #
      module SyncResult
        # Temporarily move to the next synchronizer in the list.
        # The current synchronizer remains available for future recovery.
        FALLBACK = :fallback

        # Return to the first synchronizer in the list.
        # Used when recovery conditions are met on a fallback synchronizer.
        RECOVER = :recover

        # Permanently remove the current synchronizer from the list.
        # Used for unrecoverable failures (OFF state, exceptions).
        REMOVE = :remove

        # Switch to the FDv1 protocol fallback.
        # Replaces the synchronizer list with the FDv1 fallback synchronizer.
        FDV1 = :fdv1
      end

      # FDv2 is an implementation of the DataSystem interface that uses the Flag Delivery V2 protocol
      # for obtaining and keeping data up-to-date. Additionally, it operates with an optional persistent
      # store in read-only or read/write mode.
      class FDv2
        include LaunchDarkly::Impl::DataSystem

        # Initialize a new FDv2 data system.
        #
        # @param sdk_key [String] The SDK key
        # @param config [LaunchDarkly::Config] Configuration for initializers and synchronizers
        # @param data_system_config [LaunchDarkly::DataSystemConfig] FDv2 data system configuration
        # @param seed [LaunchDarkly::Impl::DataStore::Store::ForkSnapshot, nil] Data and selector from the data system
        #   of a parent process, from {#fork_snapshot}. When present, the store starts with this data, the
        #   initializers do not run, and the synchronizers resume from its selector.
        def initialize(sdk_key, config, data_system_config, seed: nil)
          @sdk_key = sdk_key
          @config = config
          @data_system_config = data_system_config
          @logger = config.logger

          unless config.payload_filter_key.nil?
            @logger.warn { "[LDClient] Payload filtering is not supported with the FDv2 data system; the configured payload filter has no effect on FDv2 requests" }
          end

          # The synchronizer loop removes builders from this list. A copy keeps the configuration intact, so a data
          # system that postfork builds from the same configuration gets every synchronizer.
          @synchronizer_builders = (data_system_config.synchronizers || []).dup
          @fdv1_fallback_synchronizer_builder = data_system_config.fdv1_fallback_synchronizer
          @disabled = @config.offline?
          # True after LaunchDarkly tells this data system to use FDv1. Then the data system gives no snapshot to a
          # child process, and the child starts as a new data system does.
          @fdv1_directed = false

          # Diagnostic accumulator provided by client for streaming metrics
          @diagnostic_accumulator = nil

          # Shared executor for all broadcasters
          @shared_executor = Concurrent::SingleThreadExecutor.new

          # Set up event listeners
          @flag_change_broadcaster = LaunchDarkly::Impl::Broadcaster.new(@shared_executor, @logger)
          @change_set_broadcaster = LaunchDarkly::Impl::Broadcaster.new(@shared_executor, @logger)
          @data_source_broadcaster = LaunchDarkly::Impl::Broadcaster.new(@shared_executor, @logger)
          @data_store_broadcaster = LaunchDarkly::Impl::Broadcaster.new(@shared_executor, @logger)

          # Inside the block passed to define_singleton_method, self is the listener, not this
          # FDv2 instance, so the block calls the recovery method through a bound Method object.
          outage_recovery = method(:persistent_store_outage_recovery)
          recovery_listener = Object.new
          recovery_listener.define_singleton_method(:update) do |data_store_status|
            outage_recovery.call(data_store_status)
          end
          @data_store_broadcaster.add_listener(recovery_listener)

          # Create the store
          @store = LaunchDarkly::Impl::DataStore::Store.new(@flag_change_broadcaster, @change_set_broadcaster, @logger)

          # Status providers
          @data_source_status_provider = LaunchDarkly::Impl::DataSource::StatusProviderV2.new(
            @data_source_broadcaster
          )
          @data_store_status_provider = LaunchDarkly::Impl::DataStore::StatusProviderV2.new(nil, @data_store_broadcaster)

          # Configure persistent store if provided
          if @data_system_config.data_store
            @data_store_status_provider = LaunchDarkly::Impl::DataStore::StatusProviderV2.new(
              @data_system_config.data_store,
              @data_store_broadcaster
            )
            writable = @data_system_config.data_store_mode == :read_write
            wrapper = LaunchDarkly::Impl::DataStore::FeatureStoreClientWrapperV2.new(
              @data_system_config.data_store,
              @data_store_status_provider,
              @logger
            )
            @store.with_persistence(wrapper, writable, @data_store_status_provider)
          end

          @environment_id = nil
          @environment_id_lock = Mutex.new

          # The seed goes in after the persistent store, so that the memory store becomes the active store. A seeded
          # data system skips the initializers. Without a synchronizer, nothing would update the inherited data, so
          # the data system ignores the seed and runs the initializers.
          @seeded = !seed.nil? && !@disabled && !@synchronizer_builders.empty? && @store.seed(seed)
          if @seeded
            @logger.info { "[LDClient] Using the flag data inherited from the parent process" }
            record_environment_id(seed.environment_id)
          end

          # Threading
          @stop_event = Concurrent::Event.new
          @ready_event = Concurrent::Event.new
          @lock = Mutex.new
          @active_synchronizer = nil
          @threads = []

          # Track configuration
          @configured_with_data_sources = (@data_system_config.initializers && !@data_system_config.initializers.empty?) ||
            !@synchronizer_builders.empty?

          # The following are nil unless an override source is configured. The layer holds override
          # entries. The overlay serves them in preference to the store's data at the store read
          # boundary. The source populates the layer at runtime. The override system is separate
          # from the initializer and synchronizer pipeline and never affects data availability.
          @override_layer = nil
          @overlay = nil
          @override_source = nil
          @override_sink = nil
          if @data_system_config.overrides && @disabled
            @logger.warn { "[LDClient] Offline mode is enabled; the override source is not started and no overrides are served" }
          elsif @data_system_config.overrides
            # An invalid override source configuration raises here, so LDClient.new reports it
            # the same way as other invalid component configuration.
            @override_source = @data_system_config.overrides.build(@sdk_key, @config)
            @override_layer = LaunchDarkly::Impl::Overrides::Layer.new
            @overlay = LaunchDarkly::Impl::Overrides::Overlay.new(@store, @override_layer)
            # A LaunchDarkly change to a flag or segment that an override entry depends on must
            # notify that entry's flag as well. The store reaches those entries through the
            # layer's dependency graph.
            @store.set_external_dependencies(@override_layer)
          end
        end

        # (see DataSystem#start)
        def start
          if @disabled
            @logger.warn { "[LDClient] Data system is disabled, SDK will return application-defined default values" }
            @ready_event.set
            return @ready_event
          end

          @stop_event.reset
          @ready_event.reset

          # The override source starts before the run loop, so a source that loads synchronously has
          # its overrides in place before the client begins evaluating.
          start_override_source if @override_source

          # Seeded data has a selector, so the client can evaluate with it at once. Seeded data is equivalent to
          # data from a successful initializer. The status is VALID before the main thread starts, so status
          # listeners do not see INITIALIZING after the client is initialized.
          if @seeded
            @data_source_status_provider.update_status(LaunchDarkly::Interfaces::DataSource::Status::VALID, nil)
            @ready_event.set
          end

          # Start the main coordination thread
          main_thread = Thread.new { run_main_loop }
          main_thread.name = "FDv2-main"
          @threads << main_thread

          @ready_event
        end

        # (see DataSystem#stop)
        def stop
          if @override_source
            # The sink stops accepting snapshots first, so a snapshot that the source supplies while
            # it stops cannot update the layer or notify listeners while the system shuts down. The
            # sink does not exist if the system was never started.
            @override_sink&.close
            stop_override_source("Error stopping override source")
          end

          @stop_event.set

          @lock.synchronize do
            if @active_synchronizer
              begin
                @active_synchronizer.stop
              rescue => e
                @logger.error { "[LDClient] Error stopping active data source: #{e.message}" }
              end
            end
          end

          # Wait for all threads to complete
          @threads.each do |thread|
            next unless thread.alive?

            thread.join(5.0) # 5 second timeout
            @logger.warn { "[LDClient] Thread #{thread.name} did not terminate in time" } if thread.alive?
          end

          # Close the store
          @store.close

          # Shutdown the shared executor
          @shared_executor.shutdown
        end

        #
        # Returns a copy of the data and the selector, for the data system of a forked child process.
        #
        # Call this method only in a forked child, before {#stop} and before any other thread uses this data system.
        # See {LaunchDarkly::Impl::DataStore::Store#fork_snapshot}.
        #
        # The data system gives no snapshot after LaunchDarkly told it to use FDv1. A seeded child skips the
        # initializers and opens the FDv2 synchronizers, which the directive told this process to stop using.
        #
        # The data system also gives no snapshot after {#stop}. The data of a stopped data system gets no more
        # updates, so it can be very old when the process forks.
        #
        # @return [LaunchDarkly::Impl::DataStore::Store::ForkSnapshot, nil]
        #
        def fork_snapshot
          if @stop_event.set?
            @logger.info { "[LDClient] The client was closed before the process forked, so the inherited flag data is not used" }
            return nil
          end

          if @fdv1_directed
            @logger.info { "[LDClient] The parent process uses FDv1, so the inherited flag data is not used" }
            return nil
          end

          snapshot = @store.fork_snapshot
          snapshot.environment_id = @environment_id_lock.synchronize { @environment_id } if snapshot
          snapshot
        end

        # (see DataSystem#set_diagnostic_accumulator)
        def set_diagnostic_accumulator(diagnostic_accumulator)
          @diagnostic_accumulator = diagnostic_accumulator
        end

        # (see DataSystem#store)
        def store
          return @overlay if @overlay

          @store.get_active_store
        end

        # (see DataSystem#override_items)
        def override_items(kind)
          return {} if @override_layer.nil?

          @override_layer.all(kind)
        end

        # (see DataSystem#data_source_status_provider)
        def data_source_status_provider
          @data_source_status_provider
        end

        # (see DataSystem#data_store_status_provider)
        def data_store_status_provider
          @data_store_status_provider
        end

        # (see DataSystem#flag_change_broadcaster)
        def flag_change_broadcaster
          @flag_change_broadcaster
        end

        # (see DataSystem#environment_id)
        def environment_id
          @environment_id_lock.synchronize { @environment_id }
        end

        # (see DataSystem#data_availability)
        def data_availability
          return DataAvailability::REFRESHED if @store.selector.defined?
          return DataAvailability::CACHED if !@configured_with_data_sources || @store.initialized?

          DataAvailability::DEFAULTS
        end

        # (see DataSystem#target_availability)
        def target_availability
          return DataAvailability::REFRESHED if @configured_with_data_sources

          DataAvailability::CACHED
        end

        private

        #
        # Starts the override source. The source has no effect on initialization, and a source that
        # fails to start does not prevent the client from operating: the failure is logged, the
        # source is stopped, and the client runs without overrides. The SDK's own file-based source
        # does not raise from start; it logs a failed load and retries it. A custom source could
        # raise, and an application in an incident is better served by a client that runs without
        # its overrides than by one that does not start.
        #
        def start_override_source
          @override_sink = LaunchDarkly::Impl::Overrides::Sink.new(@override_layer, @store, @flag_change_broadcaster, @logger)
          begin
            @override_source.start(@override_sink)
          rescue StandardError, ScriptError => e
            # ScriptError covers the NotImplementedError that the interface's default start raises
            # for a source that does not implement it.
            LaunchDarkly::Impl::Util.log_exception(@logger, "Unable to start the override source; the client runs without overrides", e)
            stop_override_source("Error stopping override source after it failed to start")
            # The source may have supplied a snapshot before it failed. Clearing the layer removes
            # it, so the client runs without overrides as logged, and a late snapshot from the
            # stopped source is ignored.
            @override_sink.close_and_clear
          end
        end

        #
        # Stops the override source and forgets it. A custom source can raise from stop, including
        # the NotImplementedError of the interface's default stop; that is logged and not raised,
        # so the rest of the system still stops, or still starts after a failed start.
        #
        def stop_override_source(failure_message)
          source = @override_source
          @override_source = nil
          begin
            source.stop
          rescue StandardError, ScriptError => e
            @logger.error { "[LDClient] #{failure_message}: #{e.message}" }
          end
        end

        #
        # Main coordination loop that manages initializers and synchronizers.
        #
        # @return [void]
        #
        def run_main_loop
          begin
            @data_source_status_provider.update_status(
              LaunchDarkly::Interfaces::DataSource::Status::INITIALIZING,
              nil
            )

            # Run initializers first. If an initializer signals the
            # server-directed FDv1 Fallback Directive, switch terminally to
            # the FDv1 Fallback Synchronizer (or transition to OFF if none
            # is configured) before entering the synchronizer phase. Seeded data
            # already has a selector, so the initializers do not run.
            if @seeded
              # The status is already VALID. See #start.
            elsif run_initializers
              if @fdv1_fallback_synchronizer_builder
                @logger.warn { "[LDClient] Falling back to FDv1 protocol" }
                @synchronizer_builders = [@fdv1_fallback_synchronizer_builder]
              else
                @logger.warn { "[LDClient] Initializer requested FDv1 fallback but none configured" }
                @synchronizer_builders = []
                @data_source_status_provider.update_status(
                  LaunchDarkly::Interfaces::DataSource::Status::OFF,
                  @data_source_status_provider.status.last_error
                )
              end
            end

            # Run synchronizers
            run_synchronizers
          rescue => e
            @logger.error { "[LDClient] Error in FDv2 main loop: #{e.message}" }
            @ready_event.set
          end
        end

        #
        # Run initializers to get initial data.
        #
        # Each initializer is tried in order until one succeeds, the system
        # is stopped, or an initializer signals the server-directed FDv1
        # Fallback Directive. When fallback is signalled alongside a valid
        # payload, that payload is applied before returning so evaluations
        # can serve the server-provided data while the FDv1 synchronizer
        # spins up. The method returns true when fallback was requested so
        # that the caller can switch the synchronizer list.
        #
        # @return [Boolean] true when an initializer requested FDv1 fallback.
        #
        def run_initializers
          return false unless @data_system_config.initializers

          @data_system_config.initializers.each do |initializer_builder|
            return false if @stop_event.set?

            begin
              initializer = initializer_builder.build(@sdk_key, @config)
              @logger.info { "[LDClient] Attempting to initialize via #{initializer.name}" }

              fetch_result = initializer.fetch(@store)
              fallback = fetch_result.fallback_to_fdv1
              # Record the directive before the store takes the payload. A process that forks after the store
              # changes must not seed a child that opens FDv2 sources.
              @fdv1_directed = true if fallback
              basis_result = fetch_result.result

              if basis_result.success?
                basis = basis_result.value

                # Apply the basis to the store regardless of whether fallback was signalled.
                # If the server returned a valid payload alongside the directive we still want
                # evaluations to serve that data while the FDv1 synchronizer spins up.
                applied = @store.apply(basis.change_set, basis.persist)
                if applied
                  @logger.info { "[LDClient] Initialized via #{initializer.name}" }
                  record_environment_id(basis.environment_id)
                else
                  # The store rejected the data. Try the next initializer.
                  @logger.warn { "[LDClient] Initializer #{initializer.name} returned data that the store could not apply" }
                end

                # Set ready event if and only if a selector is defined for the changeset.
                if applied && basis.change_set.selector && basis.change_set.selector.defined?
                  @data_source_status_provider.update_status(
                    LaunchDarkly::Interfaces::DataSource::Status::VALID,
                    nil
                  )
                  @ready_event.set
                  return fallback
                end
              else
                @logger.warn { "[LDClient] Initializer #{initializer.name} failed: #{basis_result.error}" }
                if fallback
                  # Record the underlying initializer error so that, if no FDv1 fallback is
                  # configured, the subsequent transition to OFF carries it as last_error.
                  @data_source_status_provider.update_status(
                    LaunchDarkly::Interfaces::DataSource::Status::INITIALIZING,
                    LaunchDarkly::Interfaces::DataSource::ErrorInfo.new(
                      LaunchDarkly::Interfaces::DataSource::ErrorInfo::UNKNOWN,
                      0,
                      basis_result.error || "",
                      Time.now
                    )
                  )
                end
              end

              # The fallback directive takes precedence over the regular failover algorithm,
              # so do not fall through to the next initializer when it is set.
              return true if fallback
            rescue => e
              @logger.error { "[LDClient] Initializer failed with exception: #{e.message}" }
            end
          end

          @ready_event.set if @store.memory_initialized?
          false
        end

        #
        # Run synchronizers to keep data up-to-date.
        #
        # @return [void]
        #
        def run_synchronizers
          # If no synchronizers configured, just set ready and return
          if @synchronizer_builders.empty?
            @ready_event.set
            return
          end

          # Start synchronizer loop in a separate thread
          sync_thread = Thread.new { synchronizer_loop }
          sync_thread.name = "FDv2-synchronizers"
          @threads << sync_thread
        end

        #
        # Synchronizer loop that manages synchronizers and fallbacks.
        #
        # @return [void]
        #
        def synchronizer_loop
          # Track the current index in the synchronizer array
          current_index = 0

          begin
            while !@stop_event.set? && current_index < @synchronizer_builders.length
              synchronizer_builder = @synchronizer_builders[current_index]
              is_primary = current_index == 0

              begin
                @lock.synchronize do
                  sync = synchronizer_builder.build(@sdk_key, @config)
                  if sync.respond_to?(:set_diagnostic_accumulator) && @diagnostic_accumulator
                    sync.set_diagnostic_accumulator(@diagnostic_accumulator)
                  end
                  @active_synchronizer = sync
                end

                @logger.info { "[LDClient] Synchronizer[#{current_index}] #{@active_synchronizer.name} is starting" }

                sync_result = consume_synchronizer_results(@active_synchronizer, check_recovery: !is_primary)

                break if @stop_event.set?

                case sync_result
                when SyncResult::FDV1
                  if @fdv1_fallback_synchronizer_builder
                    @logger.warn { "[LDClient] Falling back to FDv1 protocol" }
                    @synchronizer_builders = [@fdv1_fallback_synchronizer_builder]
                    current_index = 0
                    next
                  end
                  # No FDv1 fallback configured: the data system must HALT
                  # rather than fall through to the next FDv2 synchronizer.
                  # Continuing to retry would reopen the connection that just
                  # delivered the directive.
                  @logger.warn { "[LDClient] Synchronizer requested FDv1 fallback but none configured; halting data system" }
                  @data_source_status_provider.update_status(
                    LaunchDarkly::Interfaces::DataSource::Status::OFF,
                    @data_source_status_provider.status.last_error
                  )
                  break
                when SyncResult::RECOVER
                  @logger.info { "[LDClient] Recovery condition met, returning to primary synchronizer" }
                  current_index = 0
                when SyncResult::REMOVE
                  @logger.info { "[LDClient] Removing synchronizer from list due to permanent failure" }
                  @synchronizer_builders.delete_at(current_index)
                else
                  @logger.info { "[LDClient] Fallback condition met" }
                  current_index += 1
                end

                current_index = 0 if current_index >= @synchronizer_builders.length

                if @synchronizer_builders.length == 0
                  @logger.warn { "[LDClient] No more synchronizers available" }
                  @data_source_status_provider.update_status(
                    LaunchDarkly::Interfaces::DataSource::Status::OFF,
                    @data_source_status_provider.status.last_error
                  )
                  break
                end
              rescue => e
                @logger.error { "[LDClient] Failed to build synchronizer: #{e.message}" }
                # Nothing will update the data after this, so do not leave the
                # status at VALID from an initializer or an earlier synchronizer.
                @data_source_status_provider.update_status(
                  LaunchDarkly::Interfaces::DataSource::Status::OFF,
                  LaunchDarkly::Interfaces::DataSource::ErrorInfo.new(
                    LaunchDarkly::Interfaces::DataSource::ErrorInfo::UNKNOWN,
                    0,
                    "Failed to build synchronizer: #{e.message}",
                    Time.now
                  )
                )
                break
              end
            end
          rescue => e
            @logger.error { "[LDClient] Error in synchronizer loop: #{e.message}" }
          ensure
            # Ensure we always set the ready event when exiting
            @ready_event.set
            @lock.synchronize do
              @active_synchronizer&.stop
              @active_synchronizer = nil
            end
          end
        end

        #
        # Consume results from a synchronizer until a condition is met or it fails.
        #
        # @param synchronizer [Object] The synchronizer
        # @param check_recovery [Boolean] Whether to check recovery condition (healthy too long)
        # @return [Symbol] One of {SyncResult::FALLBACK}, {SyncResult::RECOVER}, {SyncResult::REMOVE}, or {SyncResult::FDV1}
        #
        def consume_synchronizer_results(synchronizer, check_recovery: false)
          action_queue = Queue.new
          timer = LaunchDarkly::Impl::RepeatingTask.new(10, 10, -> { action_queue.push("check") }, @logger, "FDv2-sync-cond-timer")

          # Start reader thread
          sync_reader = Thread.new do
            begin
              synchronizer.sync(@store) do |update|
                action_queue.push(update)
              end
            ensure
              action_queue.push("quit")
            end
          end
          sync_reader.name = "FDv2-sync-reader"

          begin
            timer.start

            loop do
              update = action_queue.pop

              if update.is_a?(String)
                break if update == "quit"

                if update == "check"
                  # Check condition periodically. One atomic read pairs the status with
                  # its monotonic time-in-state, so a verdict can never pair a stale
                  # state with a fresh duration.
                  current_status, seconds_in_state = @data_source_status_provider.status_and_seconds_in_state
                  return SyncResult::RECOVER if check_recovery && recovery_condition(current_status, seconds_in_state)
                  return SyncResult::FALLBACK if fallback_condition(current_status, seconds_in_state)
                end
                next
              end

              @logger.info { "[LDClient] Synchronizer #{synchronizer.name} update: #{update.state}" }
              return SyncResult::FALLBACK if @stop_event.set?

              # Record the directive before the store takes the payload. A process that forks after the store
              # changes must not seed a child that opens FDv2 sources.
              @fdv1_directed = true if update.fallback_to_fdv1

              # Handle the update
              if update.change_set.nil? || @store.apply(update.change_set, true)
                valid = update.state == LaunchDarkly::Interfaces::DataSource::Status::VALID
                record_environment_id(update.environment_id) if valid

                # Update status
                @data_source_status_provider.update_status(update.state, update.error)

                @ready_event.set if valid
              else
                # The store rejected the data. Do not report the data source as valid.
                @data_source_status_provider.update_status(
                  LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED,
                  LaunchDarkly::Interfaces::DataSource::ErrorInfo.new(
                    LaunchDarkly::Interfaces::DataSource::ErrorInfo::STORE_ERROR,
                    0,
                    "Synchronizer #{synchronizer.name} returned data that the store could not apply",
                    Time.now
                  )
                )
              end

              return SyncResult::FDV1 if update.fallback_to_fdv1

              return SyncResult::REMOVE if update.state == LaunchDarkly::Interfaces::DataSource::Status::OFF
            end
          rescue => e
            @logger.error { "[LDClient] Error consuming synchronizer results: #{e.message}" }
            return SyncResult::REMOVE
          ensure
            synchronizer.stop
            timer.stop
            sync_reader.join(0.5) if sync_reader.alive?
          end

          SyncResult::REMOVE
        end

        #
        # Retains the environment ID reported by a successful connection to LaunchDarkly.
        #
        # @param environment_id [String, nil]
        # @return [void]
        #
        def record_environment_id(environment_id)
          return unless environment_id.is_a?(String) && !environment_id.empty?

          @environment_id_lock.synchronize { @environment_id = environment_id }
        end

        #
        # Determine if we should fallback to the next synchronizer.
        #
        # @param status [LaunchDarkly::Interfaces::DataSource::Status] Current data source status
        # @param seconds_in_state [Float] monotonic seconds spent in status.state
        # @return [Boolean] true if fallback condition is met
        #
        def fallback_condition(status, seconds_in_state)
          interrupted_at_runtime = status.state == LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED &&
            seconds_in_state > 60  # 1 minute
          cannot_initialize = status.state == LaunchDarkly::Interfaces::DataSource::Status::INITIALIZING &&
            seconds_in_state > 10  # 10 seconds

          interrupted_at_runtime || cannot_initialize
        end

        #
        # Determine if we should recover to the primary synchronizer.
        #
        # @param status [LaunchDarkly::Interfaces::DataSource::Status] Current data source status
        # @param seconds_in_state [Float] monotonic seconds spent in status.state
        # @return [Boolean] true if recovery condition is met (healthy for too long)
        #
        def recovery_condition(status, seconds_in_state)
          status.state == LaunchDarkly::Interfaces::DataSource::Status::VALID &&
            seconds_in_state > 300  # 5 minutes
        end

        #
        # Monitor the data store status. If the store comes online and
        # potentially has stale data, we should write our known state to it.
        #
        # @param data_store_status [LaunchDarkly::Interfaces::DataStore::Status] The store status
        # @return [void]
        #
        def persistent_store_outage_recovery(data_store_status)
          # stop closes the store before it shuts down the executor that delivers status changes, so
          # a status queued before stop can arrive after the store is closed.
          return if @stop_event.set?
          return unless data_store_status.available
          return unless data_store_status.stale

          err = @store.commit
          @logger.error { "[LDClient] Failed to reinitialize data store: #{err.message}" } if err
        end
      end
    end
  end
end
