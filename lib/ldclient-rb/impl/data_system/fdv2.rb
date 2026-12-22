# frozen_string_literal: true

require "concurrent"
require "ldclient-rb/config"
require "ldclient-rb/impl/data_system"
require "ldclient-rb/impl/data_system/synchronizer_list"
require "ldclient-rb/impl/data_store/store"
require "ldclient-rb/impl/data_store/feature_store_client_wrapper"
require "ldclient-rb/impl/data_source/status_provider"
require "ldclient-rb/impl/data_store/status_provider"
require "ldclient-rb/impl/broadcaster"
require "ldclient-rb/impl/overrides"
require "ldclient-rb/impl/repeating_task"
require "ldclient-rb/impl/retry_state"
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

        # Park the current synchronizer after an unexpected failure.
        PARK = :park

        # Switch to the FDv1 fallback synchronizer, if there is one, until the Fallback TTL ends.
        FDV1 = :fdv1

        # The Fallback TTL has ended, so the other synchronizers may run again.
        FDV1_FALLBACK_ENDED = :fdv1_fallback_ended
      end

      # FDv2 is an implementation of the DataSystem interface that uses the Flag Delivery V2 protocol
      # for obtaining and keeping data up-to-date. Additionally, it operates with an optional persistent
      # store in read-only or read/write mode.
      class FDv2
        include LaunchDarkly::Impl::DataSystem

        # How often the fallback, recovery, and Fallback TTL deadlines are checked, in seconds.
        CONDITION_CHECK_INTERVAL = 10

        # The Fallback TTL of an FDv1 fallback directive, in seconds, before jitter.
        FDV1_FALLBACK_TTL = 60 * 60

        MONOTONIC_CLOCK = -> { Impl::Util.monotonic_seconds }
        private_constant :MONOTONIC_CLOCK

        # Initialize a new FDv2 data system.
        #
        # @param sdk_key [String] The SDK key
        # @param config [LaunchDarkly::Config] Configuration for initializers and synchronizers
        # @param data_system_config [LaunchDarkly::DataSystemConfig] FDv2 data system configuration
        # @param clock [#call] returns seconds on a monotonic clock; injectable for tests
        # @param seed [LaunchDarkly::Impl::DataStore::Store::ForkSnapshot, nil] Data and selector from the data system
        #   of a parent process, from {#fork_snapshot}. When present, the store starts with this data, the
        #   initializers do not run, and the synchronizers resume from its selector.
        def initialize(sdk_key, config, data_system_config, clock: MONOTONIC_CLOCK, seed: nil)
          @sdk_key = sdk_key
          @config = config
          @data_system_config = data_system_config
          @logger = config.logger
          @clock = clock

          unless config.payload_filter_key.nil?
            @logger.warn { "[LDClient] Payload filtering is not supported with the FDv2 data system; the configured payload filter has no effect on FDv2 requests" }
          end

          @synchronizer_builders = data_system_config.synchronizers || []
          @fdv1_fallback_synchronizer_builder = data_system_config.fdv1_fallback_synchronizer
          @disabled = @config.offline?
          # True while LaunchDarkly directs this data system to use FDv1, until the Fallback TTL ends. Then the data
          # system gives no snapshot to a child process, and the child starts as a new data system does.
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
            @data_source_broadcaster,
            clock: clock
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
        # The data system gives no snapshot while LaunchDarkly directs it to use FDv1, until the Fallback TTL ends. A
        # seeded child skips the initializers and opens the FDv2 synchronizers, which the directive told this process
        # to stop using.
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

            # Seeded data already has a selector, so the initializers do not run. The status is already VALID. See
            # #start.
            fallback_ttl = @seeded ? nil : run_initializers
            run_synchronizers(fallback_ttl)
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
        # spins up.
        #
        # @return [Float, nil] the Fallback TTL, in seconds, when an initializer requested FDv1 fallback, or else nil
        #
        def run_initializers
          return nil unless @data_system_config.initializers

          @data_system_config.initializers.each do |initializer_builder|
            return nil if @stop_event.set?

            begin
              initializer = initializer_builder.build(@sdk_key, @config)
              @logger.info { "[LDClient] Attempting to initialize via #{initializer.name}" }

              fetch_result = initializer.fetch(@store)
              fallback = fetch_result.fallback_to_fdv1
              # Record the directive before the store takes the payload. A process that forks after the store
              # changes must not seed a child that opens FDv2 sources.
              # With no synchronizers, the data system does not fall back, so the directive has no effect.
              @fdv1_directed = true if fallback && !@synchronizer_builders.empty?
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
                  return fallback ? fdv1_fallback_ttl : nil
                end
              else
                @logger.warn { "[LDClient] Initializer #{initializer.name} failed: #{basis_result.error}" }
                if fallback
                  # Record the underlying initializer error so that, if no FDv1 fallback is
                  # configured, the subsequent INTERRUPTED status carries it as last_error.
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
              return fdv1_fallback_ttl if fallback
            rescue => e
              @logger.error { "[LDClient] Initializer failed with exception: #{e.message}" }
            end
          end

          @ready_event.set if @store.memory_initialized?
          nil
        end

        #
        # Run synchronizers to keep data up-to-date.
        #
        # @param fallback_ttl [Float, nil] the Fallback TTL, in seconds, if an initializer requested FDv1 fallback
        # @return [void]
        #
        def run_synchronizers(fallback_ttl)
          # The FDv1 fallback only stands in for configured FDv2 synchronizers. Without an FDv2
          # synchronizer, the SDK ignores the FDv1 Fallback Directive and does not start the fallback.
          if @synchronizer_builders.empty?
            @logger.warn { "[LDClient] Initializer requested FDv1 fallback, but no FDv2 synchronizer is configured; not falling back" } unless fallback_ttl.nil?
            @ready_event.set
            return
          end

          # Start synchronizer loop in a separate thread
          sync_thread = Thread.new { synchronizer_loop(fallback_ttl) }
          sync_thread.name = "FDv2-synchronizers"
          @threads << sync_thread
        end

        #
        # Synchronizer loop that manages synchronizers and fallbacks.
        #
        # @param fallback_ttl [Float, nil] the Fallback TTL, in seconds, if an initializer requested FDv1 fallback
        # @return [void]
        #
        def synchronizer_loop(fallback_ttl)
          begin
            synchronizers = SynchronizerList.new(@synchronizer_builders, @fdv1_fallback_synchronizer_builder)
            unless fallback_ttl.nil?
              if synchronizers.has_fdv1_fallback?
                @logger.warn { "[LDClient] Falling back to FDv1 protocol, retrying the configured synchronizers in #{fallback_ttl.round}s" }
              else
                @logger.warn { "[LDClient] Initializer requested FDv1 fallback but none configured, retrying the configured synchronizers in #{fallback_ttl.round}s" }
                @data_source_status_provider.update_status(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED, nil)
              end
              synchronizers.fall_back_to_fdv1(fallback_ttl)
            end
            synchronizers.next

            until @stop_event.set?
              if synchronizers.current_index < 0
                # Nothing is eligible, so wait for an unpark or the end of the FDv1 fallback.
                unpark_time = synchronizers.earliest_unpark_time
                fallback_end_time = synchronizers.fdv1_fallback_end_time
                if unpark_time
                  wake_time = fallback_end_time ? [unpark_time, fallback_end_time].min : unpark_time
                  delay = wake_time - Impl::Util.monotonic_seconds
                  @logger.warn { "[LDClient] All synchronizers are backing off; the next attempt is in #{delay.round}s" }
                elsif fallback_end_time
                  delay = fallback_end_time - Impl::Util.monotonic_seconds
                  @logger.warn { "[LDClient] No synchronizer is available until the FDv1 fallback ends in #{delay.round}s" }
                else
                  @logger.warn { "[LDClient] No synchronizers are eligible" }
                  break
                end
                @data_source_status_provider.update_status(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED, nil)
                break if @stop_event.wait([delay, 0].max)

                @logger.info { "[LDClient] Fallback TTL elapsed, restarting FDv2 data sources" } if end_fdv1_fallback?(synchronizers)
                # Select the most-preferred eligible synchronizer.
                synchronizers.reset
                synchronizers.next
                next
              end

              index = synchronizers.current_index
              sync = nil
              begin
                @lock.synchronize do
                  sync = synchronizers.current_builder.build(@sdk_key, @config)
                  if sync.respond_to?(:set_diagnostic_accumulator) && @diagnostic_accumulator
                    sync.set_diagnostic_accumulator(@diagnostic_accumulator)
                  end
                  @active_synchronizer = sync
                end
              rescue => e
                @data_source_status_provider.update_status(
                  LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED,
                  LaunchDarkly::Interfaces::DataSource::ErrorInfo.new(
                    LaunchDarkly::Interfaces::DataSource::ErrorInfo::UNKNOWN,
                    0,
                    "Failed to build synchronizer: #{e.message}",
                    Time.now
                  )
                )
                delay = synchronizers.park_current
                @logger.error { "[LDClient] Failed to build synchronizer at index #{index}; backing off for #{delay.round}s: #{e.message}" }
                break if @stop_event.wait(synchronizers.failover_delay)

                synchronizers.next
                next
              end

              @logger.info { "[LDClient] Synchronizer[#{index}] #{sync.name} is starting" }

              sync_result = consume_synchronizer_results(sync, synchronizers)

              break if @stop_event.set?

              case sync_result
              when SyncResult::PARK
                # The synchronizer is already parked.
                break if @stop_event.wait(synchronizers.failover_delay)
              when SyncResult::RECOVER
                @logger.info { "[LDClient] Recovery condition met, returning to primary synchronizer" }
                synchronizers.reset
              when SyncResult::FDV1_FALLBACK_ENDED
                @logger.info { "[LDClient] Fallback TTL elapsed, restarting FDv2 data sources" }
                synchronizers.reset
              when SyncResult::FALLBACK
                @logger.info { "[LDClient] Fallback condition met" }
              end
              synchronizers.next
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
        # @param synchronizers [SynchronizerList] The synchronizer list, whose current synchronizer is this one
        # @return [Symbol] One of the {SyncResult} values
        #
        def consume_synchronizer_results(synchronizer, synchronizers)
          started_at = @clock.call
          action_queue = Queue.new
          timer = LaunchDarkly::Impl::RepeatingTask.new(CONDITION_CHECK_INTERVAL, CONDITION_CHECK_INTERVAL, -> { action_queue.push("check") }, @logger, "FDv2-sync-cond-timer")

          # Start reader thread
          sync_reader = Thread.new do
            begin
              synchronizer.sync(@store) do |update|
                action_queue.push(update)
              end
            rescue => e
              @logger.error { "[LDClient] Error running synchronizer '#{synchronizer.name}': #{e.message}" }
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
                  return SyncResult::FDV1_FALLBACK_ENDED if end_fdv1_fallback?(synchronizers)

                  # Check condition periodically. One atomic read pairs the status with
                  # its monotonic time-in-state, so a verdict can never pair a stale
                  # state with a fresh duration.
                  current_status, seconds_in_state = @data_source_status_provider.status_and_seconds_in_state
                  # Time in the state is measured from no earlier than this synchronizer's start.
                  seconds_in_state = [seconds_in_state, @clock.call - started_at].min
                  return SyncResult::RECOVER if synchronizers.has_more_preferred_eligible? && recovery_condition(current_status, seconds_in_state)
                  return SyncResult::FALLBACK if synchronizers.has_other_eligible? && fallback_condition(current_status, seconds_in_state)
                end
                next
              end

              @logger.info { "[LDClient] Synchronizer #{synchronizer.name} update: #{update.state}" }
              return SyncResult::FALLBACK if @stop_event.set?

              synchronizers.reset_current_park_count if update.reset_threshold_met
              # A VALID reset with no change set carries no data, so it changes neither the status nor readiness.
              valid = update.state == LaunchDarkly::Interfaces::DataSource::Status::VALID
              next if update.reset_threshold_met && valid && update.change_set.nil? && !update.fallback_to_fdv1

              # Record the directive before the store takes the payload. A process that forks after the store
              # changes must not seed a child that opens FDv2 sources.
              @fdv1_directed = true if update.fallback_to_fdv1

              # Handle the update
              if update.change_set.nil? || @store.apply(update.change_set, true)
                valid = update.state == LaunchDarkly::Interfaces::DataSource::Status::VALID
                record_environment_id(update.environment_id) if valid

                # Update status. An OFF from a synchronizer is reported as INTERRUPTED.
                state = update.state == LaunchDarkly::Interfaces::DataSource::Status::OFF ? LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED : update.state
                @data_source_status_provider.update_status(state, update.error)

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

              # An OFF counts as an unexpected failure.
              unexpected = update.unexpected_failure || update.state == LaunchDarkly::Interfaces::DataSource::Status::OFF

              # The directive may ride along on a VALID update, whose change set has already been applied above.
              if update.fallback_to_fdv1
                ttl = fdv1_fallback_ttl
                if synchronizers.current_fdv1_fallback?
                  # The FDv1 fallback is already running, so the directive only replaces the Fallback TTL.
                  synchronizers.extend_fdv1_fallback(ttl)
                  @logger.debug { "[LDClient] FDv1 fallback requested again, retrying the configured synchronizers in #{ttl.round}s" }
                else
                  park_current(synchronizers, synchronizer.name, update.error) if unexpected
                  synchronizers.fall_back_to_fdv1(ttl)
                  if synchronizers.has_fdv1_fallback?
                    @logger.warn { "[LDClient] Falling back to FDv1 protocol, retrying the configured synchronizers in #{ttl.round}s" }
                  else
                    @logger.warn { "[LDClient] Synchronizer requested FDv1 fallback but none configured, retrying the configured synchronizers in #{ttl.round}s" }
                    @data_source_status_provider.update_status(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED, nil)
                  end
                  return SyncResult::FDV1
                end
              end

              if unexpected
                park_current(synchronizers, synchronizer.name, update.error)
                return SyncResult::PARK
              end
            end
          rescue => e
            @logger.error { "[LDClient] Error running synchronizer '#{synchronizer.name}': #{e.message}" }
            error_info = LaunchDarkly::Interfaces::DataSource::ErrorInfo.new(LaunchDarkly::Interfaces::DataSource::ErrorInfo::UNKNOWN, 0, e.message, Time.now)
            @data_source_status_provider.update_status(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED, error_info)
            park_current(synchronizers, synchronizer.name, error_info)
            return SyncResult::PARK
          ensure
            synchronizer.stop
            timer.stop
            sync_reader.join(0.5) if sync_reader.alive?
          end

          # The synchronizer ended on its own, which is an unexpected failure unless the data system is stopping.
          unless @stop_event.set?
            error_info = LaunchDarkly::Interfaces::DataSource::ErrorInfo.new(
              LaunchDarkly::Interfaces::DataSource::ErrorInfo::UNKNOWN,
              0,
              "Synchronizer shut down unexpectedly",
              Time.now
            )
            @data_source_status_provider.update_status(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED, error_info)
            park_current(synchronizers, synchronizer.name, error_info)
          end
          SyncResult::PARK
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
        # Parks the current synchronizer after an unexpected failure, and logs it.
        #
        # @param synchronizers [SynchronizerList]
        # @param name [String] the name of the current synchronizer
        # @param error [LaunchDarkly::Interfaces::DataSource::ErrorInfo, nil] the error that caused the park
        #
        def park_current(synchronizers, name, error)
          delay = synchronizers.park_current
          detail = error&.message || "unknown error"
          @logger.warn { "[LDClient] Synchronizer #{name} is backing off for #{delay.round}s after an unexpected error (#{detail}); it will be retried" }
        end

        #
        # Ends the FDv1 fallback when its Fallback TTL has passed. After that, the data system uses FDv2 again, so a
        # child process can keep its data.
        #
        # @param synchronizers [SynchronizerList]
        # @return [Boolean] true if the fallback ended
        #
        private def end_fdv1_fallback?(synchronizers)
          return false unless synchronizers.maybe_end_fdv1_fallback

          @fdv1_directed = false
          true
        end

        #
        # @return [Float] the Fallback TTL to use, in seconds
        #
        def fdv1_fallback_ttl
          RetryState.jittered(FDV1_FALLBACK_TTL)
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
