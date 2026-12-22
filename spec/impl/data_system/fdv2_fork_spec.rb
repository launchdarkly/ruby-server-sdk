require "spec_helper"
require "override_test_components"
require "ldclient-rb/impl/data_system/fdv2"
require "ldclient-rb/data_system"

module LaunchDarkly
  module Impl
    module DataSystem
      describe "FDv2 fork snapshot" do
        let(:sdk_key) { "test-sdk-key" }
        let(:config) { LaunchDarkly::Config.new(logger: $null_log) }
        let(:context) { LaunchDarkly::LDContext.create({ key: "user-key", kind: "user" }) }
        let(:parent_selector) { Interfaces::DataSystem::Selector.new(state: "p:parent:7", version: 7) }
        let(:flag) { { key: "flag", version: 3, on: true, fallthrough: { variation: 1 }, variations: [false, true] } }

        # An initializer that counts its fetches and delivers the given flag with the given selector.
        class CountingInitializer < TestDataInitializer
          attr_reader :fetch_count

          def initialize(**kwargs)
            super(**kwargs)
            @fetch_count = Concurrent::AtomicFixnum.new(0)
          end

          def fetch(selector_store)
            @fetch_count.increment
            super
          end
        end

        # A synchronizer that records the selector of the store it gets, then delivers nothing until stopped.
        class SelectorRecordingSynchronizer
          include Interfaces::DataSystem::Synchronizer

          attr_reader :selectors

          def initialize
            @selectors = Queue.new
            @stop_event = Concurrent::Event.new
          end

          def build(_sdk_key, _config)
            @stop_event.reset
            self
          end

          def name
            "SelectorRecordingSynchronizer"
          end

          def sync(selector_store)
            @selectors << selector_store.selector
            @stop_event.wait
          end

          def stop
            @stop_event.set
          end
        end

        # An initializer that delivers its data together with the directive to use FDv1.
        class FDv1DirectiveInitializer < TestDataInitializer
          def fetch(selector_store)
            Interfaces::DataSystem::FetchResult.new(result: super.result, fallback_to_fdv1: true)
          end
        end

        # A synchronizer that delivers one valid update. The update carries the directive to use FDv1 when
        # fallback_to_fdv1 is true. Then it delivers nothing until stopped.
        class OneUpdateSynchronizer
          include Interfaces::DataSystem::Synchronizer

          def initialize(selector, fallback_to_fdv1: false)
            @selector = selector
            @fallback_to_fdv1 = fallback_to_fdv1
            @stop_event = Concurrent::Event.new
          end

          def build(_sdk_key, _config)
            @stop_event.reset
            self
          end

          def name
            "OneUpdateSynchronizer"
          end

          def sync(_selector_store)
            builder = Interfaces::DataSystem::ChangeSetBuilder.new
            builder.start(Interfaces::DataSystem::IntentCode::TRANSFER_NONE)
            yield Interfaces::DataSystem::Update.new(
              state: Interfaces::DataSource::Status::VALID,
              change_set: builder.finish(@selector),
              fallback_to_fdv1: @fallback_to_fdv1,
              environment_id: "env-from-sync"
            )
            @stop_event.wait
          end

          def stop
            @stop_event.set
          end
        end

        # A status listener that records the state of each status it gets.
        class StatusStateRecorder
          attr_reader :states

          def initialize
            @states = []
          end

          def update(status)
            @states << status.state
          end
        end

        def build_config(initializer, synchronizer, data_store: nil, fdv1_synchronizer: nil)
          builder = LaunchDarkly::DataSystem::ConfigBuilder.new
            .initializers([initializer])
          builder = builder.synchronizers([synchronizer]) if synchronizer
          builder = builder.fdv1_compatible_synchronizer(fdv1_synchronizer) if fdv1_synchronizer
          builder = builder.data_store(data_store, :read_write) if data_store
          builder.build
        end

        # Starts a data system that gets the flag and the parent selector from its initializer, and returns it once
        # the data is in the store.
        def start_parent(data_system_config)
          parent = FDv2.new(sdk_key, config, data_system_config)
          expect(parent.start.wait(2)).to be true
          parent
        end

        describe "#fork_snapshot" do
          # The synchronizer gives no data, as when a Puma master forks right after the client starts.
          it "returns the data and the selector of the store before a synchronizer gives data" do
            initializer = CountingInitializer.new(flags: { flag: flag }, selector: parent_selector)
            parent = start_parent(build_config(initializer, SelectorRecordingSynchronizer.new))
            begin
              snapshot = parent.fork_snapshot

              expect(snapshot.selector).to eq(parent_selector)
              expect(snapshot.collections[DataStore::FEATURES][:flag].version).to eq(3)
              expect(snapshot.persist).to be false
            ensure
              parent.stop
            end
          end

          it "returns a copy that later changes to the store do not affect" do
            initializer = CountingInitializer.new(flags: { flag: flag }, selector: parent_selector)
            parent = start_parent(build_config(initializer, SelectorRecordingSynchronizer.new))
            begin
              snapshot = parent.fork_snapshot
              memory_items = parent.instance_variable_get(:@store).instance_variable_get(:@memory_store).instance_variable_get(:@items)
              memory_items[DataStore::FEATURES].delete(:flag)

              expect(snapshot.collections[DataStore::FEATURES]).to have_key(:flag)
            ensure
              parent.stop
            end
          end

          it "returns nil when the store has no selector" do
            initializer = CountingInitializer.new(flags: { flag: flag }, selector: Interfaces::DataSystem::Selector.no_selector)
            parent = start_parent(build_config(initializer, SelectorRecordingSynchronizer.new))
            begin
              expect(parent.fork_snapshot).to be_nil
            ensure
              parent.stop
            end
          end

          it "returns nil when the store has no data" do
            parent = FDv2.new(sdk_key, config, build_config(CountingInitializer.new, SelectorRecordingSynchronizer.new))

            expect(parent.fork_snapshot).to be_nil
          end

          it "returns nil when a thread held the memory store write lock at fork time" do
            initializer = CountingInitializer.new(flags: { flag: flag }, selector: parent_selector)
            parent = start_parent(build_config(initializer, SelectorRecordingSynchronizer.new))
            lock = parent.instance_variable_get(:@store).instance_variable_get(:@memory_store).instance_variable_get(:@lock)
            # The test thread takes the write lock, as a stream thread does while it applies data.
            lock.acquire_write_lock
            begin
              expect(parent.fork_snapshot).to be_nil
            ensure
              lock.release_write_lock
              parent.stop
            end
          end

          it "returns nil after LaunchDarkly told the data system to use FDv1" do
            initializer = FDv1DirectiveInitializer.new(flags: { flag: flag }, selector: parent_selector)
            parent = start_parent(build_config(initializer, SelectorRecordingSynchronizer.new))
            begin
              # With no FDv1 synchronizer, the data system is interrupted until the Fallback TTL ends, and keeps the
              # data and the selector. The ready event fires when the store takes the initializer data. The main loop
              # reports the interruption after that, so wait.
              deadline = Time.now + 2
              until parent.data_source_status_provider.status.state == Interfaces::DataSource::Status::INTERRUPTED || Time.now > deadline
                sleep 0.01
              end
              expect(parent.data_source_status_provider.status.state).to eq(Interfaces::DataSource::Status::INTERRUPTED)
              expect(parent.instance_variable_get(:@store).selector).to eq(parent_selector)
              expect(parent.fork_snapshot).to be_nil
            ensure
              parent.stop
            end
          end

          it "returns the data again after the Fallback TTL of the directive to use FDv1 ends" do
            stub_const("LaunchDarkly::Impl::DataSystem::FDv2::FDV1_FALLBACK_TTL", 0.2)
            initializer = FDv1DirectiveInitializer.new(flags: { flag: flag }, selector: parent_selector)
            synchronizer = SelectorRecordingSynchronizer.new
            parent = start_parent(build_config(initializer, synchronizer))
            begin
              expect(parent.fork_snapshot).to be_nil
              # The FDv2 synchronizer starts when the Fallback TTL ends.
              expect(TestQueues.pop_within(synchronizer.selectors, 2)).to eq(parent_selector)
              snapshot = parent.fork_snapshot
              expect(snapshot).not_to be_nil
              expect(snapshot.selector).to eq(parent_selector)
            ensure
              parent.stop
            end
          end

          it "returns the data again after the Fallback TTL ends while the FDv1 synchronizer runs" do
            stub_const("LaunchDarkly::Impl::DataSystem::FDv2::FDV1_FALLBACK_TTL", 0.2)
            # The FDv1 synchronizer checks the Fallback TTL at this interval.
            stub_const("LaunchDarkly::Impl::DataSystem::FDv2::CONDITION_CHECK_INTERVAL", 0.05)
            initializer = FDv1DirectiveInitializer.new(flags: { flag: flag }, selector: parent_selector)
            synchronizer = SelectorRecordingSynchronizer.new
            fdv1_synchronizer = SelectorRecordingSynchronizer.new
            parent = start_parent(build_config(initializer, synchronizer, fdv1_synchronizer: fdv1_synchronizer))
            begin
              expect(TestQueues.pop_within(fdv1_synchronizer.selectors, 2)).to eq(parent_selector)
              expect(parent.fork_snapshot).to be_nil
              # The FDv2 synchronizer starts when the Fallback TTL ends.
              expect(TestQueues.pop_within(synchronizer.selectors, 2)).to eq(parent_selector)
              snapshot = parent.fork_snapshot
              expect(snapshot).not_to be_nil
              expect(snapshot.selector).to eq(parent_selector)
            ensure
              parent.stop
            end
          end

          it "returns nil after a synchronizer delivered the directive to use FDv1" do
            initializer = CountingInitializer.new(flags: { flag: flag }, selector: parent_selector)
            synchronizer = OneUpdateSynchronizer.new(Interfaces::DataSystem::Selector.new(state: "p:parent:8", version: 8), fallback_to_fdv1: true)
            parent = start_parent(build_config(initializer, synchronizer))
            begin
              # With no FDv1 synchronizer, the data system is interrupted after the directive.
              deadline = Time.now + 2
              until parent.data_source_status_provider.status.state == Interfaces::DataSource::Status::INTERRUPTED || Time.now > deadline
                sleep 0.01
              end
              expect(parent.data_source_status_provider.status.state).to eq(Interfaces::DataSource::Status::INTERRUPTED)
              expect(parent.instance_variable_get(:@store).selector.defined?).to be true
              expect(parent.fork_snapshot).to be_nil
            ensure
              parent.stop
            end
          end

          it "returns nil as soon as the store has a synchronizer update that carries the directive to use FDv1" do
            initializer = CountingInitializer.new(flags: { flag: flag }, selector: parent_selector)
            sync_selector = Interfaces::DataSystem::Selector.new(state: "p:parent:8", version: 8)
            synchronizer = OneUpdateSynchronizer.new(sync_selector, fallback_to_fdv1: true)
            parent = FDv2.new(sdk_key, config, build_config(initializer, synchronizer))
            store = parent.instance_variable_get(:@store)
            snapshots = Queue.new
            # The snapshot occurs right after the store takes the update, before the synchronizer loop acts on the
            # directive. The store already has the selector of the initializer at that time.
            allow(store).to receive(:apply).and_wrap_original do |original, change_set, *rest|
              original.call(change_set, *rest).tap do
                snapshots << parent.fork_snapshot if change_set.selector == sync_selector
              end
            end
            parent.start
            begin
              expect(TestQueues.pop_within(snapshots, 2)).to be_nil
            ensure
              parent.stop
            end
          end

          it "returns nil as soon as the store has the payload that carries the directive to use FDv1" do
            initializer = FDv1DirectiveInitializer.new(flags: { flag: flag }, selector: parent_selector)
            parent = FDv2.new(sdk_key, config, build_config(initializer, SelectorRecordingSynchronizer.new))
            store = parent.instance_variable_get(:@store)
            snapshots = Queue.new
            # The snapshot occurs right after the store takes the payload, before the main loop acts on the directive.
            allow(store).to receive(:apply).and_wrap_original do |original, *args|
              original.call(*args).tap { snapshots << parent.fork_snapshot }
            end
            parent.start
            begin
              expect(TestQueues.pop_within(snapshots, 2)).to be_nil
            ensure
              parent.stop
            end
          end

          it "returns nil after the data system stopped" do
            initializer = CountingInitializer.new(flags: { flag: flag }, selector: parent_selector)
            parent = start_parent(build_config(initializer, SelectorRecordingSynchronizer.new))
            parent.stop

            expect(parent.instance_variable_get(:@store).selector).to eq(parent_selector)
            expect(parent.fork_snapshot).to be_nil
          end

          it "includes the environment ID of the data system" do
            initializer = CountingInitializer.new(flags: { flag: flag }, selector: parent_selector)
            synchronizer = OneUpdateSynchronizer.new(parent_selector)
            parent = start_parent(build_config(initializer, synchronizer))
            begin
              deadline = Time.now + 2
              sleep 0.01 until parent.environment_id || Time.now > deadline
              expect(parent.fork_snapshot.environment_id).to eq("env-from-sync")
            ensure
              parent.stop
            end
          end

          it "waits for a change set that another thread is applying" do
            initializer = CountingInitializer.new(flags: { flag: flag }, selector: parent_selector)
            parent = start_parent(build_config(initializer, SelectorRecordingSynchronizer.new))
            store_lock = parent.instance_variable_get(:@store).instance_variable_get(:@lock)
            locked = Concurrent::Event.new
            release = Concurrent::Event.new
            # The thread holds the store lock, as Store#apply does while it changes the data and the selector.
            holder = Thread.new { store_lock.synchronize { locked.set; release.wait } }
            begin
              locked.wait(1)
              snapshotter = Thread.new { parent.fork_snapshot }
              expect(snapshotter.join(0.2)).to be_nil

              release.set
              expect(snapshotter.value.selector).to eq(parent_selector)
            ensure
              release.set
              holder.join
              parent.stop
            end
          end

          it "returns nil when a thread was applying a change set at fork time" do
            initializer = CountingInitializer.new(flags: { flag: flag }, selector: parent_selector)
            parent = start_parent(build_config(initializer, SelectorRecordingSynchronizer.new))
            store = parent.instance_variable_get(:@store)
            # Store#apply sets this flag while it changes the data and the selector. A fork in that interval leaves
            # the flag set in the child.
            store.instance_variable_set(:@updating, true)
            begin
              expect(parent.fork_snapshot).to be_nil
            ensure
              store.instance_variable_set(:@updating, false)
              parent.stop
            end
          end
        end

        describe "seeded data system" do
          def parent_snapshot(data_store: nil)
            initializer = CountingInitializer.new(flags: { flag: flag }, selector: parent_selector)
            parent = start_parent(build_config(initializer, SelectorRecordingSynchronizer.new, data_store: data_store))
            begin
              parent.fork_snapshot
            ensure
              parent.stop
            end
          end

          it "serves the seeded data before it starts" do
            initializer = CountingInitializer.new
            child = FDv2.new(sdk_key, config, build_config(initializer, SelectorRecordingSynchronizer.new), seed: parent_snapshot)

            expect(child.store.get(DataStore::FEATURES, "flag").version).to eq(3)
            expect(child.data_availability).to eq(DataAvailability::REFRESHED)
          end

          it "is ready when start returns" do
            child = FDv2.new(sdk_key, config, build_config(CountingInitializer.new, SelectorRecordingSynchronizer.new), seed: parent_snapshot)
            begin
              expect(child.start.set?).to be true
            ensure
              child.stop
            end
          end

          it "does not run the initializers" do
            initializer = CountingInitializer.new
            synchronizer = SelectorRecordingSynchronizer.new
            child = FDv2.new(sdk_key, config, build_config(initializer, synchronizer), seed: parent_snapshot)
            child.start
            begin
              # The synchronizer starts after the initializers would run.
              expect(TestQueues.pop_within(synchronizer.selectors, 2)).not_to be_nil
              expect(initializer.fetch_count.value).to eq(0)
            ensure
              child.stop
            end
          end

          it "gives the synchronizer a store with the seeded selector" do
            synchronizer = SelectorRecordingSynchronizer.new
            child = FDv2.new(sdk_key, config, build_config(CountingInitializer.new, synchronizer), seed: parent_snapshot)
            child.start
            begin
              expect(TestQueues.pop_within(synchronizer.selectors, 2)).to eq(parent_selector)
            ensure
              child.stop
            end
          end

          it "reports valid data before the synchronizer delivers data" do
            synchronizer = SelectorRecordingSynchronizer.new
            child = FDv2.new(sdk_key, config, build_config(CountingInitializer.new, synchronizer), seed: parent_snapshot)
            child.start
            begin
              TestQueues.pop_within(synchronizer.selectors, 2)
              expect(child.data_source_status_provider.status.state).to eq(Interfaces::DataSource::Status::VALID)
            ensure
              child.stop
            end
          end

          it "ignores the seed and runs the initializers when no synchronizer is configured" do
            # Without a synchronizer, nothing would update the inherited data.
            initializer = CountingInitializer.new(flags: { flag: flag.merge(version: 4) }, selector: parent_selector)
            child = FDv2.new(sdk_key, config, build_config(initializer, nil), seed: parent_snapshot)
            expect(child.store.initialized?).to be false
            begin
              expect(child.start.wait(2)).to be true
              expect(initializer.fetch_count.value).to eq(1)
              expect(child.store.get(DataStore::FEATURES, "flag").version).to eq(4)
            ensure
              child.stop
            end
          end

          it "takes the environment ID of the parent" do
            snapshot = parent_snapshot
            snapshot.environment_id = "env-parent"
            child = FDv2.new(sdk_key, config, build_config(CountingInitializer.new, SelectorRecordingSynchronizer.new), seed: snapshot)

            expect(child.environment_id).to eq("env-parent")
          end

          it "reports only the valid status to status listeners" do
            listener = StatusStateRecorder.new
            synchronizer = SelectorRecordingSynchronizer.new
            child = FDv2.new(sdk_key, config, build_config(CountingInitializer.new, synchronizer), seed: parent_snapshot)
            child.data_source_status_provider.add_listener(listener)
            child.start
            begin
              expect(child.data_source_status_provider.status.state).to eq(Interfaces::DataSource::Status::VALID)
              TestQueues.pop_within(synchronizer.selectors, 2)
              sleep 0.1
              expect(listener.states).to eq([Interfaces::DataSource::Status::VALID])
            ensure
              child.stop
            end
          end

          it "does not send flag change events for the seeded data" do
            listener = CollectingFlagChangeListener.new
            synchronizer = SelectorRecordingSynchronizer.new
            child = FDv2.new(sdk_key, config, build_config(CountingInitializer.new, synchronizer), seed: parent_snapshot)
            child.flag_change_broadcaster.add_listener(listener)
            child.start
            begin
              TestQueues.pop_within(synchronizer.selectors, 2)
              expect(listener.collect(0.5, 0.1)).to be_empty
            ensure
              child.stop
            end
          end

          it "serves from memory and does not write the seeded data to the persistent store" do
            snapshot = parent_snapshot(data_store: LaunchDarkly::InMemoryFeatureStore.new)
            persistent_store = LaunchDarkly::InMemoryFeatureStore.new
            allow(persistent_store).to receive(:init).and_call_original
            allow(persistent_store).to receive(:upsert).and_call_original

            child = FDv2.new(
              sdk_key, config,
              build_config(CountingInitializer.new, SelectorRecordingSynchronizer.new, data_store: persistent_store),
              seed: snapshot
            )

            expect(child.store.get(DataStore::FEATURES, "flag").version).to eq(3)
            expect(persistent_store).not_to have_received(:init)
            expect(persistent_store).not_to have_received(:upsert)
          end

          it "ignores the seed when offline" do
            offline_config = LaunchDarkly::Config.new(logger: $null_log, offline: true)
            child = FDv2.new(sdk_key, offline_config, build_config(CountingInitializer.new, SelectorRecordingSynchronizer.new), seed: parent_snapshot)

            expect(child.store.get(DataStore::FEATURES, "flag")).to be_nil
          end
        end
      end
    end
  end
end
