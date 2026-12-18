# frozen_string_literal: true

require "concurrent"
require "set"
require "ldclient-rb/impl/data_store"
require "ldclient-rb/impl/data_store/in_memory_feature_store"
require "ldclient-rb/impl/dependency_tracker"
require "ldclient-rb/interfaces/data_system"

module LaunchDarkly
  module Impl
    module DataStore
      #
      # Store is a dual-mode persistent/in-memory store that serves requests for
      # data from the evaluation algorithm.
      #
      # At any given moment one of two stores is active: in-memory, or persistent.
      # Once the in-memory store has data (either from initializers or a
      # synchronizer), the persistent store is no longer read from. From that point
      # forward, calls to get data will serve from the memory store.
      #
      class Store
        include LaunchDarkly::Interfaces::DataSystem::SelectorStore

        # The values that readers use without @lock. Each instance is frozen. Writers replace the
        # whole instance.
        ReadState = Struct.new(:active_store, :selector, :status_provider, keyword_init: true)
        private_constant :ReadState

        #
        # The data and selector that a forked child process takes from the store it inherits.
        #
        # collections holds the items of each data kind, keyed by item key. selector identifies the data. persist
        # tells if the data may be written to a persistent store. environment_id is the environment ID that the data
        # system of the parent process received from LaunchDarkly, or nil. The store does not set it.
        #
        ForkSnapshot = Struct.new(:collections, :selector, :persist, :environment_id, keyword_init: true)

        #
        # Initialize a new Store.
        #
        # @param flag_change_broadcaster [LaunchDarkly::Impl::Broadcaster] Broadcaster for flag change events
        # @param change_set_broadcaster [LaunchDarkly::Impl::Broadcaster] Broadcaster for changeset events
        # @param logger [Logger] The logger instance
        #
        def initialize(flag_change_broadcaster, change_set_broadcaster, logger)
          @logger = logger
          @persistent_store = nil
          @persistent_store_writable = false

          # Source of truth for flag evaluations once initialized
          @memory_store = InMemoryFeatureStoreV2.new(logger)

          # Used to track dependencies between items in the store. Items are keyed by string,
          # the form in which the data model names prerequisites and segments.
          @dependency_tracker = LaunchDarkly::Impl::DependencyTracker.new(logger)

          # A second dependency graph, such as the override layer's, whose items may depend on
          # items in this store. Set once when the data system is built, before any data.
          @external_dependencies = nil

          # Broadcasters for events
          @flag_change_broadcaster = flag_change_broadcaster
          @change_set_broadcaster = change_set_broadcaster

          # True if the data in the memory store may be persisted to the persistent store
          @persist = false

          # The values that readers use without @lock: the active store, the selector and the
          # status provider. The active store starts as the memory store, and initialization
          # swaps it.
          @read_state = Concurrent::AtomicReference.new(
            ReadState.new(
              active_store: @memory_store,
              selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector,
              status_provider: nil
            ).freeze
          )

          # True while apply changes the data. A forked child uses this to find data that a thread was changing
          # at fork time.
          @updating = false

          # True after a write to the persistent store failed, until a full write succeeds. The persistent store
          # then does not have all of the data in memory. A child seeded with this data would not repair it.
          @persistent_store_behind = false

          # Serializes writers: apply, commit, with_persistence, set_external_dependencies and
          # close. apply and commit hold it across the persistent store write, so changesets and
          # their writes happen in the order they arrive.
          #
          # Readers do not take this lock, so an evaluation never waits for a persistent store
          # write. A reader gets the frozen ReadState from @read_state once and reads its fields.
          # A writer builds a new ReadState and sets it. A writer never changes a ReadState in
          # place. Thus a reader never sees a new active store with an old selector. The atomic
          # reference also makes each new ReadState visible to readers on other threads. The
          # memory store has its own lock for item reads.
          @lock = Mutex.new
        end

        #
        # Configure the store with a persistent store for read-only or read-write access.
        #
        # @param persistent_store [LaunchDarkly::Interfaces::FeatureStore] The persistent store implementation
        # @param writable [Boolean] Whether the persistent store should be written to
        # @param status_provider [LaunchDarkly::Impl::DataStore::StatusProviderV2, nil] Optional status provider for the persistent store
        # @return [Store] self for method chaining
        #
        def with_persistence(persistent_store, writable, status_provider = nil)
          @lock.synchronize do
            @persistent_store = persistent_store
            @persistent_store_writable = writable

            # Initially use persistent store as active until memory store has data
            update_read_state(active_store: persistent_store, status_provider: status_provider)
          end

          self
        end

        # (see LaunchDarkly::Interfaces::DataSystem::SelectorStore#selector)
        def selector
          @read_state.get.selector
        end

        #
        # Close the store and any persistent store if configured.
        #
        # @return [Exception, nil] Exception if close failed, nil otherwise
        #
        def close
          @lock.synchronize do
            return nil if @persistent_store.nil?

            begin
              @persistent_store.stop if @persistent_store.respond_to?(:stop)
            rescue => e
              return e
            end
          end

          nil
        end

        #
        # Apply a changeset to the store.
        #
        # @param change_set [LaunchDarkly::Interfaces::DataSystem::ChangeSet] The changeset to apply
        # @param persist [Boolean] Whether the changes should be persisted to the persistent store
        # @return [Boolean] true if the store applied the changeset, false if it failed
        #
        def apply(change_set, persist)
          collections = changes_to_store_data(change_set.changes)

          @lock.synchronize do
            @updating = true
            begin
              case change_set.intent_code
              when LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL
                return false unless set_basis(collections, change_set.selector, persist)
              when LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_CHANGES
                return false unless apply_delta(collections, change_set.selector, persist)
              when LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_NONE
                # No-op, no changes to apply
                return true
              end

              # Notify changeset listeners
              @change_set_broadcaster.broadcast(change_set)
              true
            rescue => e
              @logger.error { "[LDClient] Couldn't apply changeset: #{e.message}" }
              false
            ensure
              @updating = false
            end
          end
        end

        #
        # Returns a copy of the data and the selector, for a forked child process to seed a new store with.
        #
        # The method takes the lock of this store, so the data and the selector are from the same changeset. In a
        # forked child, Ruby releases a Mutex that a thread of the parent held at fork time. The memory store uses a
        # different lock, which stays held in the child. Thus the method does not lock the memory store. All writes
        # to the memory store occur while the lock of this store is held, so the memory store does not change during
        # the copy.
        #
        # @return [ForkSnapshot, nil] the snapshot, or nil if the store has no selector, has no data in memory, or
        #   was being changed at fork time
        #
        def fork_snapshot
          @lock.synchronize do
            selector = @read_state.get.selector
            return nil unless selector.defined?

            if @updating
              @logger.warn { "[LDClient] Flag data was being updated when the process forked; the inherited data is not used" }
              return nil
            end

            if @persistent_store_behind
              @logger.warn { "[LDClient] The persistent store does not have all of the flag data; the inherited data is not used" }
              return nil
            end

            collections = @memory_store.fork_snapshot
            if collections.nil?
              if @memory_store.initialized?
                @logger.warn { "[LDClient] Flag data was being updated when the process forked; the inherited data is not used" }
              end
              return nil
            end

            ForkSnapshot.new(collections: collections, selector: selector, persist: @persist)
          end
        end

        #
        # Seeds an empty store with a snapshot from the store of a parent process.
        #
        # The store makes the memory store active and takes the selector of the snapshot. It does not send change
        # events, and it does not write to the persistent store, because the parent process already did these.
        #
        # @param snapshot [ForkSnapshot] The snapshot from {#fork_snapshot}
        # @return [Boolean] true if the store took the data. If false, the store is not changed.
        #
        def seed(snapshot)
          @lock.synchronize do
            # Build the dependency graph first. If it fails, the memory store is not changed.
            begin
              reset_dependency_tracker(snapshot.collections)
            rescue => e
              @dependency_tracker.reset
              @logger.error { "[LDClient] Couldn't use the flag data inherited from the parent process: #{e.message}" }
              return false
            end

            unless @memory_store.set_basis(snapshot.collections)
              @dependency_tracker.reset
              return false
            end

            @persist = snapshot.persist
            update_read_state(active_store: @memory_store, selector: snapshot.selector)
            disable_persistent_cache
            true
          end
        end

        #
        # Commit persists the data in the memory store to the persistent store, if configured.
        #
        # @return [Exception, nil] Exception if commit failed, nil otherwise
        #
        def commit
          @lock.synchronize do
            return nil unless should_persist?

            begin
              # Get all data from memory store and write to persistent store. Include the deleted
              # items, so that the persistent store keeps the version of each deletion and an older
              # update cannot add the item again.
              all_data = {}
              [FEATURES, SEGMENTS].each do |kind|
                all_data[kind] = @memory_store.all_including_deleted(kind)
              end
              @persistent_store.init(all_data)
              @persistent_store_behind = false
            rescue => e
              # The caller logs the error.
              @persistent_store_behind = true
              return e
            end
          end

          nil
        end

        #
        # Get the currently active store for reading data.
        #
        # @return [LaunchDarkly::Interfaces::FeatureStore] The active store (memory or persistent)
        #
        def get_active_store
          @read_state.get.active_store
        end

        #
        # Check if the active store is initialized.
        #
        # @return [Boolean]
        #
        def initialized?
          get_active_store.initialized?
        end

        def memory_initialized?
          @memory_store.initialized?
        end

        #
        # Retrieves an item from the active store.
        #
        # @param kind [LaunchDarkly::Impl::DataStore::DataKind]
        # @param key [String, Symbol]
        # @return [Object, nil] the item, or nil if it is unknown or deleted
        #
        def get(kind, key)
          get_active_store.get(kind, key)
        end

        #
        # Retrieves all items of a kind from the active store.
        #
        # @param kind [LaunchDarkly::Impl::DataStore::DataKind]
        # @return [Hash{Symbol => Object}]
        #
        def all(kind)
          get_active_store.all(kind)
        end

        #
        # Registers a second dependency graph whose items may depend on items in this store. A
        # change to an item in this store then also notifies the external items that depend on
        # it, directly or through any chain of dependencies in either graph.
        #
        # @param dependencies [#add_affected_items, nil] a graph answering `add_affected_items(items_out, { kind:, key: })`
        # @return [void]
        #
        def set_external_dependencies(dependencies)
          @lock.synchronize do
            @external_dependencies = dependencies
          end
        end

        #
        # Get the data store status provider for the persistent store, if configured.
        #
        # @return [LaunchDarkly::Impl::DataStore::StatusProviderV2, nil] The data store status provider for the persistent store, if configured
        #
        def get_data_store_status_provider
          @read_state.get.status_provider
        end

        #
        # Set the basis of the store. Any existing data is discarded.
        #
        # @param collections [Hash{Object => Hash{Symbol => Hash}}] Hash of data kinds to collections of items
        # @param selector [LaunchDarkly::Interfaces::DataSystem::Selector, nil] The selector
        # @param persist [Boolean] Whether to persist the data
        # @return [Boolean] true if the memory store accepted the data
        #
        private def set_basis(collections, selector, persist)
          # Take snapshot for change detection if we have flag listeners
          old_data = nil
          if @flag_change_broadcaster.has_listeners?
            old_data = {}
            [FEATURES, SEGMENTS].each do |kind|
              old_data[kind] = @memory_store.all(kind)
            end
          end

          ok = @memory_store.set_basis(collections)
          return false unless ok

          # Update dependency tracker
          reset_dependency_tracker(collections)

          # Update state. Switch to the memory store as active, together with the new selector.
          @persist = persist
          update_read_state(
            active_store: @memory_store,
            selector: selector || LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
          )

          # In-memory store is now authoritative. Disable the persistent-store cache
          # so we don't hold a duplicate copy of every flag. Done before the
          # persistent_store.init below so the wrapper can skip its cache-population
          # loop on this very call.
          disable_persistent_cache

          # Persist to persistent store if configured and writable. A failed write does not fail the
          # changeset, because the memory store already has the data.
          if should_persist?
            begin
              @persistent_store.init(collections)
              @persistent_store_behind = false
            rescue => e
              log_persistent_write_failure(e)
            end
          end

          # Send change events if we had listeners
          if old_data
            affected_items = compute_changed_items_for_full_data_set(old_data, collections)
            send_change_events(affected_items)
          end

          true
        end

        #
        # Apply a delta update to the store.
        #
        # @param collections [Hash{Object => Hash{Symbol => Hash}}] Hash of data kinds to collections with updates
        # @param selector [LaunchDarkly::Interfaces::DataSystem::Selector, nil] The selector
        # @param persist [Boolean] Whether to persist the changes
        # @return [Boolean] true if the memory store accepted the changes
        #
        private def apply_delta(collections, selector, persist)
          ok = @memory_store.apply_delta(collections)
          return false unless ok

          has_listeners = @flag_change_broadcaster.has_listeners?
          affected_items = Set.new

          collections.each do |kind, collection|
            collection.each do |key, item|
              @dependency_tracker.update_dependencies_from(kind, key.to_s, item)
              if has_listeners
                add_affected_items(affected_items, { kind: kind, key: key })
              end
            end
          end

          # Update state
          @persist = persist
          update_read_state(selector: selector || LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)

          # A failed write does not fail the changeset, because the memory store already has the
          # data. The other items are still written, because a failure can apply to one item only.
          if should_persist?
            collections.each do |kind, kind_data|
              kind_data.each do |_key, item|
                begin
                  @persistent_store.upsert(kind, item)
                rescue => e
                  log_persistent_write_failure(e)
                end
              end
            end
          end

          # Send change events
          send_change_events(affected_items) unless affected_items.empty?

          true
        end

        #
        # Replaces the read state with a copy that has the given fields changed. The caller holds
        # @lock. The update is a compare-and-set, so a change from a caller without @lock cannot
        # silently replace this one.
        #
        # @param changes [Hash] fields of ReadState to change
        # @return [void]
        #
        private def update_read_state(**changes)
          @read_state.update { |state| ReadState.new(**state.to_h, **changes).freeze }
        end

        #
        # Disable the persistent store's in-memory cache, if it has one. The FDv2 in-memory
        # store is now the source of truth, so the cache is dead weight and would just
        # hold a duplicate copy of every flag.
        #
        # @return [void]
        #
        private def disable_persistent_cache
          return if @persistent_store.nil?
          return unless @persistent_store.respond_to?(:disable_cache)

          begin
            @persistent_store.disable_cache
          rescue => e
            @logger.warn { "[LDClient] Failed to disable persistent store cache: #{e.message}" }
          end
        end

        #
        # Logs a failed write to the persistent store. The SDK continues to serve evaluations from
        # the memory store. If the store supports status monitoring, the store wrapper marks the store
        # unavailable. When the store is available again, the outage recovery writes the memory
        # store to it.
        #
        # The store also records that the persistent store does not have all of the data in memory.
        # A forked child process then does not use the inherited data, because the child does not
        # write the data to the persistent store again.
        #
        # @param error [Exception] the error from the persistent store
        # @return [void]
        #
        private def log_persistent_write_failure(error)
          @persistent_store_behind = true
          @logger.error { "[LDClient] Failed to write to the persistent store: #{error.message}" }
        end

        #
        # Returns whether data should be persisted to the persistent store.
        #
        # @return [Boolean]
        #
        private def should_persist?
          @persist && !@persistent_store.nil? && @persistent_store_writable
        end

        #
        # Convert a list of Changes to the pre-existing format used by FeatureStore.
        #
        # @param changes [Array<LaunchDarkly::Interfaces::DataSystem::Change>] List of changes
        # @return [Hash{DataKind => Hash{Symbol => Hash}}] Hash suitable for FeatureStore operations
        #
        private def changes_to_store_data(changes)
          all_data = {
            FEATURES => {},
            SEGMENTS => {},
          }

          changes.each do |change|
            kind = change.kind == LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG ? FEATURES : SEGMENTS
            if change.action == LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT && !change.object.nil?
              all_data[kind][change.key] = change.object
            elsif change.action == LaunchDarkly::Interfaces::DataSystem::ChangeType::DELETE
              # The key in an item is a string, as in the items that LaunchDarkly sends. A persistent
              # store compares this key with the keys that it reads back from its database.
              all_data[kind][change.key] = { key: change.key.to_s, deleted: true, version: change.version }
            end
          end

          all_data
        end

        #
        # Reset dependency tracker with new full data set.
        #
        # @param all_data [Hash{DataKind => Hash{Symbol => Hash}}] Hash of data kinds to items
        # @return [void]
        #
        private def reset_dependency_tracker(all_data)
          @dependency_tracker.reset
          all_data.each do |kind, items|
            items.each do |key, item|
              @dependency_tracker.update_dependencies_from(kind, key.to_s, item)
            end
          end
        end

        #
        # Adds the item and everything that depends on it to the set, following this store's own
        # dependency graph and the external one. Every item reached through either graph is
        # expanded through both, so a dependency chain may cross between them any number of
        # times. Keys are compared as strings, so a change keyed by symbol reaches the same
        # dependents as one keyed by string. Without an external graph, the store's own tracker
        # expands the item in one traversal, as it did before external graphs existed.
        #
        # @param items_out [Set<Hash>] Set of {kind:, key:} hashes
        # @param initial_modified_item [Hash] {kind:, key:} hash
        # @return [void]
        #
        private def add_affected_items(items_out, initial_modified_item)
          start = { kind: initial_modified_item[:kind], key: initial_modified_item[:key].to_s }
          if @external_dependencies.nil?
            @dependency_tracker.add_affected_items(items_out, start)
            return
          end

          pending = [start]
          until pending.empty?
            current = pending.pop
            # Each graph gets its own working set: a tracker does not expand an item that is
            # already present, so a shared set would stop the second graph at the start.
            via_store = Set.new
            @dependency_tracker.add_affected_items(via_store, current)
            via_external = Set.new
            @external_dependencies&.add_affected_items(via_external, current)
            (via_store | via_external).each do |reached|
              item = { kind: reached[:kind], key: reached[:key].to_s }
              next if items_out.include?(item)

              items_out.add(item)
              pending << item
            end
          end
        end

        #
        # Send flag change events for affected items.
        #
        # @param affected_items [Set<Hash>] Set of {kind:, key:} hashes
        # @return [void]
        #
        private def send_change_events(affected_items)
          affected_items.each do |item|
            if item[:kind] == FEATURES
              @flag_change_broadcaster.broadcast(LaunchDarkly::Interfaces::FlagChange.new(item[:key].to_s))
            end
          end
        end

        #
        # Compute which items changed between old and new data sets.
        #
        # @param old_data [Hash{DataKind => Hash{Symbol => Hash}}] Old data hash
        # @param new_data [Hash{DataKind => Hash{Symbol => Hash}}] New data hash
        # @return [Set<Hash>] Set of {kind:, key:} hashes
        #
        private def compute_changed_items_for_full_data_set(old_data, new_data)
          affected_items = Set.new

          [FEATURES, SEGMENTS].each do |kind|
            old_items = old_data[kind] || {}
            new_items = new_data[kind] || {}

            # Get all keys from both old and new data
            all_keys = Set.new(old_items.keys) | Set.new(new_items.keys)

            all_keys.each do |key|
              old_item = old_items[key]
              new_item = new_items[key]

              # If either is missing or versions differ, it's a change
              if old_item.nil? || new_item.nil?
                add_affected_items(affected_items, { kind: kind, key: key })
              elsif old_item[:version] != new_item[:version]
                add_affected_items(affected_items, { kind: kind, key: key })
              end
            end
          end

          affected_items
        end
      end
    end
  end
end
