require "spec_helper"
require "ldclient-rb/impl/data_system/fdv2"
require "ldclient-rb/integrations/test_data_v2"
require "ldclient-rb/data_system"
require "ldclient-rb/impl/data_system"

module LaunchDarkly
  module Impl
    module DataSystem
      # Helper class that wraps a data source in a builder interface for testing
      class MockBuilder
        def initialize(data_source)
          @data_source = data_source
        end

        def build(_sdk_key, _config)
          @data_source
        end
      end

      describe FDv2 do
        let(:sdk_key) { "test-sdk-key" }
        let(:config) { LaunchDarkly::Config.new(logger: $null_log) }

        describe "selectorless initialization" do
          def full_payload(changes = [])
            types = LaunchDarkly::Interfaces::DataSystem
            change_set = types::ChangeSet.new(
              intent_code: types::IntentCode::TRANSFER_FULL,
              changes: changes,
              selector: types::Selector.no_selector
            )
            basis = types::Basis.new(change_set: change_set, persist: false, environment_id: nil)
            types::FetchResult.new(result: LaunchDarkly::Result.success(basis))
          end

          it "signals readiness after initializer exhaustion without waiting for a synchronizer" do
            types = LaunchDarkly::Interfaces::DataSystem
            poll = double("selectorless-poll", name: "selectorless-poll")
            allow(poll).to receive(:fetch).and_return(full_payload)
            failed_poll = double("failing-poll", name: "failing-poll")
            stopped = Concurrent::Event.new
            sync_started = Concurrent::Event.new
            synchronizer = double("pending-synchronizer", name: "pending-synchronizer")
            allow(synchronizer).to receive(:sync) do
              sync_started.set
              stopped.wait
            end
            allow(synchronizer).to receive(:stop) { stopped.set }
            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers([MockBuilder.new(poll), MockBuilder.new(failed_poll)])
              .synchronizers([MockBuilder.new(synchronizer)])
              .build
            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            ready = fdv2.instance_variable_get(:@ready_event)
            failed_poll_called = Concurrent::Event.new
            allow(failed_poll).to receive(:fetch) do
              expect(ready.set?).to be false
              failed_poll_called.set
              types::FetchResult.new(result: LaunchDarkly::Result.fail("poll failed"))
            end

            fdv2.start
            begin
              expect(sync_started.wait(1)).to be true
              expect(ready.wait(1)).to be true
              expect(failed_poll_called.set?).to be true
              expect(fdv2.instance_variable_get(:@store).initialized?).to be true
            ensure
              fdv2.stop
            end
          end

          it "applies populated selectorless data before signaling readiness" do
            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("flag").on(true))
            changes = td.test_data_ds_builder.build(sdk_key, config).fetch(nil).result.value.change_set.changes
            poll = double("selectorless-poll", name: "selectorless-poll")
            allow(poll).to receive(:fetch).and_return(full_payload(changes))
            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers([MockBuilder.new(poll)])
              .synchronizers([])
              .build
            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            begin
              fdv2.send(:run_initializers)
              expect(fdv2.instance_variable_get(:@ready_event).set?).to be true
              store = fdv2.instance_variable_get(:@store)
              expect(store.memory_initialized?).to be true
              expect(store.get_active_store.get(LaunchDarkly::Impl::DataStore::FEATURES, "flag").key).to eq("flag")
            ensure
              fdv2.stop
            end
          end

          it "does not signal readiness from previously initialized persistent data" do
            types = LaunchDarkly::Interfaces::DataSystem
            persistent_store = LaunchDarkly::InMemoryFeatureStore.new
            persistent_store.init({})
            poll = double("failing-poll", name: "failing-poll")
            allow(poll).to receive(:fetch).and_return(types::FetchResult.new(result: LaunchDarkly::Result.fail("poll failed")))
            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers([MockBuilder.new(poll)])
              .synchronizers([])
              .data_store(persistent_store, types::DataStoreMode::READ_ONLY)
              .build
            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            begin
              fdv2.send(:run_initializers)
              store = fdv2.instance_variable_get(:@store)
              expect(store.initialized?).to be true
              expect(store.memory_initialized?).to be false
              expect(fdv2.instance_variable_get(:@ready_event).set?).to be false
            ensure
              fdv2.stop
            end
          end

          it "still stops initialization immediately when a basis is received" do
            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("flag").on(true))
            skipped = double("skipped-poll")
            expect(skipped).not_to receive(:fetch)
            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers([td.test_data_ds_builder, MockBuilder.new(skipped)])
              .synchronizers([])
              .build
            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            begin
              fdv2.send(:run_initializers)
              expect(fdv2.instance_variable_get(:@ready_event).set?).to be true
            ensure
              fdv2.stop
            end
          end
        end

        describe "two-phase initialization" do
          it "initializes from initializer then syncs from synchronizer" do
            td_initializer = LaunchDarkly::Integrations::TestDataV2.data_source
            td_initializer.update(td_initializer.flag("flagkey").on(true))

            td_synchronizer = LaunchDarkly::Integrations::TestDataV2.data_source
            # Set this to true, and then to false to ensure the version number exceeded
            # the initializer version number. Otherwise, they start as the same version
            # and the latest value is ignored.
            td_synchronizer.update(td_synchronizer.flag("flagkey").on(true))
            td_synchronizer.update(td_synchronizer.flag("flagkey").on(false))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers([td_initializer.test_data_ds_builder])
              .synchronizers([td_synchronizer.test_data_ds_builder])
              .build

            fdv2 = FDv2.new(sdk_key, config, data_system_config)

            initialized = Concurrent::Event.new
            modified = Concurrent::Event.new
            changes = []
            count = 0

            listener = Object.new
            listener.define_singleton_method(:update) do |flag_change|
              count += 1
              changes << flag_change

              initialized.set if count == 2
              modified.set if count == 3
            end

            fdv2.flag_change_broadcaster.add_listener(listener)

            ready_event = fdv2.start
            expect(ready_event.wait(2)).to be true
            expect(initialized.wait(1)).to be true

            td_synchronizer.update(td_synchronizer.flag("flagkey").on(true))
            expect(modified.wait(1)).to be true

            expect(changes.length).to eq(3)
            expect(changes[0].key).to eq("flagkey")
            expect(changes[1].key).to eq("flagkey")
            expect(changes[2].key).to eq("flagkey")

            fdv2.stop
          end
        end

        describe "stopping FDv2" do
          it "prevents flag updates after stop" do
            td = LaunchDarkly::Integrations::TestDataV2.data_source
            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(nil)
              .synchronizers([td.test_data_ds_builder])
              .build

            fdv2 = FDv2.new(sdk_key, config, data_system_config)

            changed = Concurrent::Event.new
            changes = []

            listener = Object.new
            listener.define_singleton_method(:update) do |flag_change|
              changes << flag_change
              changed.set
            end

            fdv2.flag_change_broadcaster.add_listener(listener)

            ready_event = fdv2.start
            expect(ready_event.wait(1)).to be true

            fdv2.stop

            td.update(td.flag("flagkey").on(false))
            expect(changed.wait(1)).to be_falsey, "Flag change listener was erroneously called"
            expect(changes.length).to eq(0)
          end
        end

        describe "data availability" do
          it "reports refreshed availability when data is loaded" do
            td = LaunchDarkly::Integrations::TestDataV2.data_source
            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(nil)
              .synchronizers([td.test_data_ds_builder])
              .build

            fdv2 = FDv2.new(sdk_key, config, data_system_config)

            ready_event = fdv2.start
            expect(ready_event.wait(1)).to be true

            expect(DataAvailability.at_least?(fdv2.data_availability, DataAvailability::REFRESHED)).to be true
            expect(DataAvailability.at_least?(fdv2.target_availability, DataAvailability::REFRESHED)).to be true

            fdv2.stop
          end
        end

        describe "environment ID" do
          def basis_with_environment_id(environment_id)
            LaunchDarkly::Interfaces::DataSystem::FetchResult.new(
              result: LaunchDarkly::Result.success(
                LaunchDarkly::Interfaces::DataSystem::Basis.new(
                  change_set: LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.empty(
                    LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "state", version: 1)
                  ),
                  persist: true,
                  environment_id: environment_id
                )
              )
            )
          end

          def mock_initializer(fetch_result)
            initializer = double("initializer")
            allow(initializer).to receive(:name).and_return("mock-initializer")
            allow(initializer).to receive(:fetch).and_return(fetch_result)
            initializer
          end

          def mock_synchronizer(updates)
            synchronizer = double("synchronizer")
            allow(synchronizer).to receive(:name).and_return("mock-synchronizer")
            allow(synchronizer).to receive(:stop)
            allow(synchronizer).to receive(:sync) { |_store, &block| updates.each { |update| block.call(update) } }
            synchronizer
          end

          def with_data_system(initializers, synchronizers)
            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(initializers)
              .synchronizers(synchronizers)
              .build

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            begin
              fdv2.start.wait(2)
              yield fdv2
            ensure
              fdv2.stop
            end
          end

          it "is not available before initialization" do
            td = LaunchDarkly::Integrations::TestDataV2.data_source
            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(nil)
              .synchronizers([td.test_data_ds_builder])
              .build

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            expect(fdv2.environment_id).to be_nil
          end

          it "is retained from the initializer basis" do
            with_data_system([MockBuilder.new(mock_initializer(basis_with_environment_id("env-abc")))], []) do |fdv2|
              expect(fdv2.environment_id).to eq("env-abc")
            end
          end

          it "is retained from a valid synchronizer update" do
            update = LaunchDarkly::Interfaces::DataSystem::Update.new(
              state: LaunchDarkly::Interfaces::DataSource::Status::VALID,
              environment_id: "env-abc"
            )

            with_data_system(nil, [MockBuilder.new(mock_synchronizer([update]))]) do |fdv2|
              expect(fdv2.environment_id).to eq("env-abc")
            end
          end

          it "ignores updates without a usable environment ID" do
            interrupted = LaunchDarkly::Interfaces::DataSystem::Update.new(
              state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED,
              environment_id: "env-from-error"
            )
            valid = LaunchDarkly::Interfaces::DataSystem::Update.new(
              state: LaunchDarkly::Interfaces::DataSource::Status::VALID,
              environment_id: ""
            )

            with_data_system(nil, [MockBuilder.new(mock_synchronizer([interrupted, valid]))]) do |fdv2|
              expect(fdv2.environment_id).to be_nil
            end
          end
        end

        describe "secondary synchronizer fallback" do
          it "starts the secondary synchronizer after parking a primary that ends on its own" do
            # Shortens the wait between parking the primary and starting the secondary.
            stub_const("LaunchDarkly::Impl::DataSystem::SynchronizerList::FAILOVER_DELAY", 0.01)
            mock_primary = double("primary_synchronizer")
            allow(mock_primary).to receive(:name).and_return("mock-primary")
            allow(mock_primary).to receive(:stop)
            # Return empty - sync yields nothing (synchronizer fails)
            allow(mock_primary).to receive(:sync)

            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("flagkey").on(true))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers([td.test_data_ds_builder])
              .synchronizers(
                [
                  MockBuilder.new(mock_primary),
                  td.test_data_ds_builder,
                ])
              .build

            changed = Concurrent::Event.new
            changes = []
            count = 0

            listener = Object.new
            listener.define_singleton_method(:update) do |flag_change|
              count += 1
              changes << flag_change
              changed.set if count == 2
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.flag_change_broadcaster.add_listener(listener)

            ready_event = fdv2.start
            expect(ready_event.wait(2)).to be true

            td.update(td.flag("flagkey").on(false))
            expect(changed.wait(2)).to be true

            expect(changes.length).to eq(2)
            expect(changes[0].key).to eq("flagkey")
            expect(changes[1].key).to eq("flagkey")

            fdv2.stop
          end
        end

        context "when a synchronizer is parked" do
          it "restarts the synchronizer after its park ends" do
            # Shortens the park and the wait after it.
            stub_const("LaunchDarkly::Impl::RetryState::EXTENDED_INITIAL_DELAY", 0.2)
            stub_const("LaunchDarkly::Impl::RetryState::EXTENDED_CEILING_DELAY", 0.2)
            stub_const("LaunchDarkly::Impl::DataSystem::SynchronizerList::FAILOVER_DELAY", 0.01)
            # Removes the jitter, so that the primary unparks before the secondary.
            allow(Random).to receive(:rand).and_return(0.0)

            # A synchronizer that reports an unexpected failure.
            failing = double("failing_synchronizer", name: "failing", stop: nil)
            allow(failing).to receive(:sync).and_yield(
              LaunchDarkly::Interfaces::DataSystem::Update.new(
                state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED,
                unexpected_failure: true
              )
            )

            # A synchronizer that delivers a flag that the initializer did not.
            td_restarted = LaunchDarkly::Integrations::TestDataV2.data_source
            td_restarted.update(td_restarted.flag("restarted-flag").on(true))

            # The primary fails, and then delivers the flag after its park.
            primary_builder = double("primary_builder")
            allow(primary_builder).to receive(:build).and_return(failing, td_restarted.test_data_ds_builder.build(sdk_key, config))

            # The secondary fails every time.
            secondary_builder = double("secondary_builder", build: failing)

            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("flagkey").on(true))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers([td.test_data_ds_builder])
              .synchronizers([primary_builder, secondary_builder])
              .build

            restarted = Concurrent::Event.new
            flag_listener = Object.new
            flag_listener.define_singleton_method(:update) do |flag_change|
              restarted.set if flag_change.key == "restarted-flag"
            end

            states = []
            status_listener = Object.new
            status_listener.define_singleton_method(:update) do |status|
              states << status.state
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.flag_change_broadcaster.add_listener(flag_listener)
            fdv2.data_source_status_provider.add_listener(status_listener)

            fdv2.start
            begin
              # Wait for the primary to run again after both synchronizers are parked.
              expect(restarted.wait(2)).to be true

              # Each synchronizer failed once before the primary ran again.
              expect(primary_builder).to have_received(:build).twice
              expect(secondary_builder).to have_received(:build).once

              # The data system never reported OFF.
              expect(states).not_to include(LaunchDarkly::Interfaces::DataSource::Status::OFF)
            ensure
              fdv2.stop
            end
          end

          it "resets the park delay when the synchronizer meets its reset threshold" do
            # The park delay starts at 50 ms and doubles with each park, up to the default ceiling.
            stub_const("LaunchDarkly::Impl::RetryState::EXTENDED_INITIAL_DELAY", 0.05)
            stub_const("LaunchDarkly::Impl::DataSystem::SynchronizerList::FAILOVER_DELAY", 0.01)

            # A synchronizer that meets its reset threshold, and then reports an unexpected failure.
            failing = double("failing_synchronizer", name: "failing", stop: nil)
            allow(failing).to receive(:sync)
              .and_yield(LaunchDarkly::Interfaces::DataSystem::Update.new(state: LaunchDarkly::Interfaces::DataSource::Status::VALID, reset_threshold_met: true))
              .and_yield(LaunchDarkly::Interfaces::DataSystem::Update.new(state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED, unexpected_failure: true))

            # A synchronizer that delivers a flag.
            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("restarted-flag").on(true))

            # The first six runs fail, and the seventh delivers the flag.
            builder = double("builder")
            allow(builder).to receive(:build).and_return(*([failing] * 6), td.test_data_ds_builder.build(sdk_key, config))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(nil)
              .synchronizers([builder])
              .build

            flag_seen = Concurrent::Event.new
            flag_listener = Object.new
            flag_listener.define_singleton_method(:update) do |_flag_change|
              flag_seen.set
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.flag_change_broadcaster.add_listener(flag_listener)

            fdv2.start
            begin
              # Wait for the seventh run. Without the resets, the six parks would take over 1.5 seconds.
              expect(flag_seen.wait(1)).to be true

              # The synchronizer ran seven times.
              expect(builder).to have_received(:build).exactly(7).times
            ensure
              fdv2.stop
            end
          end
        end

        context "when a synchronizer fails to build" do
          it "parks it and builds it again after its park ends" do
            # Shortens the park.
            stub_const("LaunchDarkly::Impl::RetryState::EXTENDED_INITIAL_DELAY", 0.2)
            stub_const("LaunchDarkly::Impl::RetryState::EXTENDED_CEILING_DELAY", 0.2)

            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("built-flag").on(true))

            builds = 0
            builder = double("builder")
            allow(builder).to receive(:build) do
              builds += 1
              # The first build fails.
              raise "build failed" if builds == 1

              # The build after the park delivers the flag.
              td.test_data_ds_builder.build(sdk_key, config)
            end

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(nil)
              .synchronizers([builder])
              .build

            flag_seen = Concurrent::Event.new
            flag_listener = Object.new
            flag_listener.define_singleton_method(:update) do |_flag_change|
              flag_seen.set
            end

            errors = []
            status_listener = Object.new
            status_listener.define_singleton_method(:update) do |status|
              errors << status.last_error&.message
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.flag_change_broadcaster.add_listener(flag_listener)
            fdv2.data_source_status_provider.add_listener(status_listener)

            fdv2.start
            begin
              # Wait for the flag from the second build.
              expect(flag_seen.wait(2)).to be true

              # The synchronizer was built twice.
              expect(builds).to eq(2)

              # The status reported the build error.
              expect(errors.compact).to include(a_string_including("build failed"))
            ensure
              fdv2.stop
            end
          end
        end

        context "when an unexpected failure also reports a retry reset" do
          it "parks the synchronizer and restarts it after its park ends" do
            # Shortens the park.
            stub_const("LaunchDarkly::Impl::RetryState::EXTENDED_INITIAL_DELAY", 0.2)
            stub_const("LaunchDarkly::Impl::RetryState::EXTENDED_CEILING_DELAY", 0.2)
            # Shortens the wait after a park.
            stub_const("LaunchDarkly::Impl::DataSystem::SynchronizerList::FAILOVER_DELAY", 0.01)

            stopped = Concurrent::Event.new
            failing = double("failing_synchronizer", name: "failing")
            allow(failing).to receive(:stop) { stopped.set }
            allow(failing).to receive(:sync) do |_store, &block|
              # One update reports both an unexpected failure and the retry reset.
              block.call(LaunchDarkly::Interfaces::DataSystem::Update.new(
                state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED,
                unexpected_failure: true,
                reset_threshold_met: true
              ))
              # The synchronizer keeps running until it is stopped.
              stopped.wait
            end

            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("restarted-flag").on(true))

            builder = double("builder")
            # The first run fails, and the run after the park delivers the flag.
            allow(builder).to receive(:build).and_return(failing, td.test_data_ds_builder.build(sdk_key, config))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(nil)
              .synchronizers([builder])
              .build

            flag_seen = Concurrent::Event.new
            flag_listener = Object.new
            flag_listener.define_singleton_method(:update) do |_flag_change|
              flag_seen.set
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.flag_change_broadcaster.add_listener(flag_listener)

            fdv2.start
            begin
              # Wait for the flag from the run after the park.
              expect(flag_seen.wait(2)).to be true
            ensure
              fdv2.stop
            end
          end
        end

        context "when a synchronizer raises from sync after being stopped" do
          it "still restarts the synchronizer after its park ends" do
            # Shortens the park.
            stub_const("LaunchDarkly::Impl::RetryState::EXTENDED_INITIAL_DELAY", 0.2)
            stub_const("LaunchDarkly::Impl::RetryState::EXTENDED_CEILING_DELAY", 0.2)

            stopped = Concurrent::Event.new
            raising = double("raising_synchronizer", name: "raising")
            allow(raising).to receive(:stop) { stopped.set }
            allow(raising).to receive(:sync) do |_store, &block|
              block.call(LaunchDarkly::Interfaces::DataSystem::Update.new(state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED, unexpected_failure: true))
              # The synchronizer raises a moment after it is stopped, while the data system waits for its thread.
              stopped.wait
              # Shorter than the data system's 0.5s join timeout.
              sleep 0.05
              raise IOError, "closed stream"
            end

            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("restarted-flag").on(true))

            builder = double("builder")
            # The first run raises after its unexpected failure, and the run after the park delivers the flag.
            allow(builder).to receive(:build).and_return(raising, td.test_data_ds_builder.build(sdk_key, config))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(nil)
              .synchronizers([builder])
              .build

            flag_seen = Concurrent::Event.new
            flag_listener = Object.new
            flag_listener.define_singleton_method(:update) do |_flag_change|
              flag_seen.set
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.flag_change_broadcaster.add_listener(flag_listener)

            fdv2.start
            begin
              # Wait for the flag from the run after the park.
              expect(flag_seen.wait(2)).to be true
            ensure
              fdv2.stop
            end
          end
        end

        context "when a condition is met" do
          it "falls back to the next synchronizer" do
            # Shortens the interval at which the conditions are checked.
            stub_const("LaunchDarkly::Impl::DataSystem::FDv2::CONDITION_CHECK_INTERVAL", 0.05)
            now = 1_000.0

            primary_started = Concurrent::Event.new
            primary_stopped = Concurrent::Event.new
            primary = double("primary_synchronizer", name: "primary")
            # The primary reports a normal failure, and keeps running until it is stopped.
            allow(primary).to receive(:sync) do |_store, &block|
              primary_started.set
              block.call(LaunchDarkly::Interfaces::DataSystem::Update.new(state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED))
              primary_stopped.wait
            end
            allow(primary).to receive(:stop) { primary_stopped.set }
            primary_builder = double("primary_builder", build: primary)

            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("fallback-flag").on(true))
            # The secondary delivers the flag.
            secondary_builder = double("secondary_builder", build: td.test_data_ds_builder.build(sdk_key, config))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(nil)
              .synchronizers([primary_builder, secondary_builder])
              .build

            flag_seen = Concurrent::Event.new
            flag_listener = Object.new
            flag_listener.define_singleton_method(:update) do |_flag_change|
              flag_seen.set
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config, clock: -> { now })
            fdv2.flag_change_broadcaster.add_listener(flag_listener)

            fdv2.start
            begin
              # Wait for the primary to start.
              expect(primary_started.wait(1)).to be true
              # Move past the 10 seconds that the primary has to initialize.
              now += 11

              # Wait for the flag from the secondary.
              expect(flag_seen.wait(2)).to be true

              # Each synchronizer ran once.
              expect(primary_builder).to have_received(:build).once
              expect(secondary_builder).to have_received(:build).once
            ensure
              fdv2.stop
            end
          end

          it "recovers to the primary" do
            # Shortens the interval at which the conditions are checked.
            stub_const("LaunchDarkly::Impl::DataSystem::FDv2::CONDITION_CHECK_INTERVAL", 0.05)
            now = 1_000.0

            primary_started = Concurrent::Event.new
            primary_stopped = Concurrent::Event.new
            interrupted = double("interrupted_synchronizer", name: "interrupted")
            # The synchronizer reports a normal failure, and keeps running until it is stopped.
            allow(interrupted).to receive(:sync) do |_store, &block|
              primary_started.set
              block.call(LaunchDarkly::Interfaces::DataSystem::Update.new(state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED))
              primary_stopped.wait
            end
            allow(interrupted).to receive(:stop) { primary_stopped.set }

            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("primary-flag").on(true))

            primary_builder = double("primary_builder")
            # The primary reports a normal failure, and then delivers the flag after recovery.
            allow(primary_builder).to receive(:build).and_return(interrupted, td.test_data_ds_builder.build(sdk_key, config))

            secondary_stopped = Concurrent::Event.new
            secondary = double("secondary_synchronizer", name: "secondary")
            # The secondary is healthy, and keeps running until it is stopped.
            allow(secondary).to receive(:sync) do |_store, &block|
              block.call(LaunchDarkly::Interfaces::DataSystem::Update.new(state: LaunchDarkly::Interfaces::DataSource::Status::VALID))
              secondary_stopped.wait
            end
            allow(secondary).to receive(:stop) { secondary_stopped.set }
            secondary_builder = double("secondary_builder", build: secondary)

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(nil)
              .synchronizers([primary_builder, secondary_builder])
              .build

            flag_seen = Concurrent::Event.new
            flag_listener = Object.new
            flag_listener.define_singleton_method(:update) do |_flag_change|
              flag_seen.set
            end

            valid_seen = Concurrent::Event.new
            status_listener = Object.new
            status_listener.define_singleton_method(:update) do |status|
              valid_seen.set if status.state == LaunchDarkly::Interfaces::DataSource::Status::VALID
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config, clock: -> { now })
            fdv2.flag_change_broadcaster.add_listener(flag_listener)
            fdv2.data_source_status_provider.add_listener(status_listener)

            fdv2.start
            begin
              # Wait for the primary to start.
              expect(primary_started.wait(1)).to be true
              # Move past the 10 seconds that the primary has to initialize.
              now += 11

              # Wait for the VALID status from the secondary.
              expect(valid_seen.wait(2)).to be true
              # Move past the 5 minutes of health that recovery needs.
              now += 301

              # Wait for the flag from the primary.
              expect(flag_seen.wait(2)).to be true

              # The primary ran before the secondary and after it.
              expect(primary_builder).to have_received(:build).twice

              # The secondary ran once.
              expect(secondary_builder).to have_received(:build).once
            ensure
              fdv2.stop
            end
          end
        end

        describe "synchronizer that cannot be built" do
          it "reports INTERRUPTED after an initializer reported VALID" do
            failing_builder = Object.new
            failing_builder.define_singleton_method(:build) { |_sdk_key, _config| raise "cannot build" }

            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("flagkey").on(true))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers([td.test_data_ds_builder])
              .synchronizers([failing_builder])
              .build

            interrupted = Concurrent::Event.new
            listener = Object.new
            listener.define_singleton_method(:update) do |status|
              interrupted.set if status.state == LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.data_source_status_provider.add_listener(listener)

            expect(fdv2.start.wait(2)).to be true
            expect(interrupted.wait(5)).to be true

            status = fdv2.data_source_status_provider.status
            expect(status.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
            expect(status.last_error.kind).to eq(LaunchDarkly::Interfaces::DataSource::ErrorInfo::UNKNOWN)
            expect(status.last_error.message).to include("cannot build")

            fdv2.stop
          end
        end

        describe "FDv1 fallback on polling error with header" do
          it "falls back to FDv1 when synchronizer signals fallback_to_fdv1" do
            mock_primary = double("primary_synchronizer")
            allow(mock_primary).to receive(:name).and_return("mock-primary")
            allow(mock_primary).to receive(:stop)

            # Simulate a synchronizer that yields an OFF state with fallback_to_fdv1=true
            update = LaunchDarkly::Interfaces::DataSystem::Update.new(
              state: LaunchDarkly::Interfaces::DataSource::Status::OFF,
              fallback_to_fdv1: true
            )
            allow(mock_primary).to receive(:sync).and_yield(update)

            # Create FDv1 fallback data source with actual data
            td_fdv1 = LaunchDarkly::Integrations::TestDataV2.data_source
            td_fdv1.update(td_fdv1.flag("fdv1flag").on(true))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(nil)
              .synchronizers([MockBuilder.new(mock_primary)])
              .fdv1_compatible_synchronizer(td_fdv1.test_data_ds_builder)
              .build

            changed = Concurrent::Event.new
            changes = []

            listener = Object.new
            listener.define_singleton_method(:update) do |flag_change|
              changes << flag_change
              changed.set
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.flag_change_broadcaster.add_listener(listener)

            ready_event = fdv2.start
            expect(ready_event.wait(1)).to be true

            # Update flag in FDv1 data source to verify it's being used
            td_fdv1.update(td_fdv1.flag("fdv1flag").on(false))
            expect(changed.wait(10)).to be true

            # Verify we got flag changes from FDv1
            expect(changes.length).to be > 0
            expect(changes.any? { |change| change.key == "fdv1flag" }).to be true

            fdv2.stop
          end
        end

        describe "FDv1 fallback on polling success with header" do
          it "falls back to FDv1 even when primary yields valid data with fallback_to_fdv1" do
            mock_primary = double("primary_synchronizer")
            allow(mock_primary).to receive(:name).and_return("mock-primary")
            allow(mock_primary).to receive(:stop)

            update = LaunchDarkly::Interfaces::DataSystem::Update.new(
              state: LaunchDarkly::Interfaces::DataSource::Status::VALID,
              fallback_to_fdv1: true
            )
            allow(mock_primary).to receive(:sync).and_yield(update)

            # Create FDv1 fallback data source
            td_fdv1 = LaunchDarkly::Integrations::TestDataV2.data_source
            td_fdv1.update(td_fdv1.flag("fdv1fallbackflag").on(true))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(nil)
              .synchronizers([MockBuilder.new(mock_primary)])
              .fdv1_compatible_synchronizer(td_fdv1.test_data_ds_builder)
              .build

            changed = Concurrent::Event.new
            changes = []
            count = 0

            listener = Object.new
            listener.define_singleton_method(:update) do |flag_change|
              count += 1
              changes << flag_change
              changed.set
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.flag_change_broadcaster.add_listener(listener)

            ready_event = fdv2.start
            expect(ready_event.wait(2)).to be true

            # Wait for first flag change (from FDv1 synchronizer starting)
            expect(changed.wait(3)).to be true
            changed = Concurrent::Event.new  # Reset for second change

            # Trigger a flag update in FDv1
            td_fdv1.update(td_fdv1.flag("fdv1fallbackflag").on(false))
            expect(changed.wait(2)).to be true

            # Verify FDv1 is active and we got both changes
            expect(changes.length).to eq(2)
            expect(changes.all? { |change| change.key == "fdv1fallbackflag" }).to be true

            fdv2.stop
          end
        end

        describe "FDv1 fallback with initializer" do
          it "falls back to FDv1 and replaces initialized data" do
            # Initialize with some data
            td_initializer = LaunchDarkly::Integrations::TestDataV2.data_source
            td_initializer.update(td_initializer.flag("initialflag").on(true))

            # Create mock primary that signals fallback
            mock_primary = double("primary_synchronizer")
            allow(mock_primary).to receive(:name).and_return("mock-primary")
            allow(mock_primary).to receive(:stop)

            update = LaunchDarkly::Interfaces::DataSystem::Update.new(
              state: LaunchDarkly::Interfaces::DataSource::Status::OFF,
              fallback_to_fdv1: true
            )
            allow(mock_primary).to receive(:sync).and_yield(update)

            # Create FDv1 fallback with different data
            td_fdv1 = LaunchDarkly::Integrations::TestDataV2.data_source
            td_fdv1.update(td_fdv1.flag("fdv1replacementflag").on(true))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers([td_initializer.test_data_ds_builder])
              .synchronizers([MockBuilder.new(mock_primary)])
              .fdv1_compatible_synchronizer(td_fdv1.test_data_ds_builder)
              .build

            changed = Concurrent::Event.new
            changes = Concurrent::Array.new

            listener = Object.new
            listener.define_singleton_method(:update) do |flag_change|
              changes << flag_change
              changed.set if flag_change.key == "fdv1replacementflag"
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.flag_change_broadcaster.add_listener(listener)

            ready_event = fdv2.start
            expect(ready_event.wait(2)).to be true
            expect(changed.wait(3)).to be true

            # Verify we got changes for both flags
            flag_keys = changes.map { |change| change.key }
            expect(flag_keys).to include("initialflag")
            expect(flag_keys).to include("fdv1replacementflag")

            fdv2.stop
          end
        end

        describe "no fallback without header" do
          it "does not fall back to FDv1 when fallback_to_fdv1 is false" do
            mock_primary = double("primary_synchronizer")
            allow(mock_primary).to receive(:name).and_return("mock-primary")
            allow(mock_primary).to receive(:stop)

            update = LaunchDarkly::Interfaces::DataSystem::Update.new(
              state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED,
              fallback_to_fdv1: false
            )
            allow(mock_primary).to receive(:sync).and_yield(update)

            # Create mock secondary
            mock_secondary = double("secondary_synchronizer")
            allow(mock_secondary).to receive(:name).and_return("mock-secondary")
            allow(mock_secondary).to receive(:stop)

            valid_update = LaunchDarkly::Interfaces::DataSystem::Update.new(
              state: LaunchDarkly::Interfaces::DataSource::Status::VALID,
              fallback_to_fdv1: false
            )
            allow(mock_secondary).to receive(:sync).and_yield(valid_update)

            # Create FDv1 fallback (should not be used)
            td_fdv1 = LaunchDarkly::Integrations::TestDataV2.data_source
            td_fdv1.update(td_fdv1.flag("fdv1-should-not-appear").on(true))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(nil)
              .synchronizers(
                [
                  MockBuilder.new(mock_primary),
                  MockBuilder.new(mock_secondary),
                ])
              .fdv1_compatible_synchronizer(td_fdv1.test_data_ds_builder)
              .build

            fdv2 = FDv2.new(sdk_key, config, data_system_config)

            ready_event = fdv2.start
            expect(ready_event.wait(2)).to be true

            # Give it a moment to process
            sleep 0.5

            # The primary should have been called, then secondary
            expect(mock_primary).to have_received(:sync)
            expect(mock_secondary).to have_received(:sync)

            fdv2.stop
          end
        end

        describe "stays on FDv1 after fallback" do
          it "does not retry FDv2 after falling back to FDv1" do
            mock_primary = double("primary_synchronizer")
            allow(mock_primary).to receive(:name).and_return("mock-primary")
            allow(mock_primary).to receive(:stop)

            update = LaunchDarkly::Interfaces::DataSystem::Update.new(
              state: LaunchDarkly::Interfaces::DataSource::Status::OFF,
              fallback_to_fdv1: true
            )
            allow(mock_primary).to receive(:sync).and_yield(update)

            # Create FDv1 fallback
            td_fdv1 = LaunchDarkly::Integrations::TestDataV2.data_source
            td_fdv1.update(td_fdv1.flag("fdv1flag").on(true))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(nil)
              .synchronizers([MockBuilder.new(mock_primary)])
              .fdv1_compatible_synchronizer(td_fdv1.test_data_ds_builder)
              .build

            fdv2 = FDv2.new(sdk_key, config, data_system_config)

            ready_event = fdv2.start
            expect(ready_event.wait(2)).to be true

            # Give it time to settle
            sleep 1.0

            # Primary should only be called once (not retried after fallback)
            expect(mock_primary).to have_received(:sync).once

            # Verify FDv1 is serving data
            store = fdv2.store
            flag = store.get(LaunchDarkly::Impl::DataStore::FEATURES, :fdv1flag)
            expect(flag).not_to be_nil

            fdv2.stop
          end
        end

        describe "FDv1 fallback signalled by initializer" do
          # Stub initializer that returns whatever FetchResult we provide, exactly once.
          class StubInitializer
            include LaunchDarkly::Interfaces::DataSystem::Initializer

            def initialize(fetch_result)
              @fetch_result = fetch_result
            end

            def name
              "StubInitializer"
            end

            def fetch(_selector_store)
              @fetch_result
            end
          end

          class StubInitializerBuilder
            def initialize(fetch_result)
              @fetch_result = fetch_result
            end

            def build(_sdk_key, _config)
              StubInitializer.new(@fetch_result)
            end
          end

          it "switches to the FDv1 fallback synchronizer when an initializer requests fallback" do
            # Initializer returns a successful payload AND fallback_to_fdv1 -- the SDK should
            # apply the payload, then run only the FDv1 fallback synchronizer.
            td_initializer = LaunchDarkly::Integrations::TestDataV2.data_source
            td_initializer.update(td_initializer.flag("initialflag").on(true))
            initializer_fetch = td_initializer.test_data_ds_builder.build(sdk_key, config).fetch(nil)
            fallback_fetch = LaunchDarkly::Interfaces::DataSystem::FetchResult.new(
              result: initializer_fetch.result,
              fallback_to_fdv1: true
            )

            # Mock primary synchronizer must not be invoked because the directive switches the
            # synchronizer list to the FDv1 fallback before sync runs.
            mock_primary = double("primary_synchronizer")
            allow(mock_primary).to receive(:name).and_return("mock-primary")
            allow(mock_primary).to receive(:stop)
            allow(mock_primary).to receive(:sync)

            td_fdv1 = LaunchDarkly::Integrations::TestDataV2.data_source
            td_fdv1.update(td_fdv1.flag("fdv1flag").on(true))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers([StubInitializerBuilder.new(fallback_fetch)])
              .synchronizers([MockBuilder.new(mock_primary)])
              .fdv1_compatible_synchronizer(td_fdv1.test_data_ds_builder)
              .build

            changed = Concurrent::Event.new
            seen_keys = []

            listener = Object.new
            listener.define_singleton_method(:update) do |flag_change|
              seen_keys << flag_change.key
              changed.set if seen_keys.include?("fdv1flag")
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.flag_change_broadcaster.add_listener(listener)

            ready_event = fdv2.start
            expect(ready_event.wait(2)).to be true
            expect(changed.wait(2)).to be true

            # Initializer payload must have been applied -- the FDv1 fallback synchronizer is then
            # responsible for continued updates.
            expect(seen_keys).to include("initialflag")
            expect(seen_keys).to include("fdv1flag")
            expect(mock_primary).not_to have_received(:sync)

            fdv2.stop
          end

          it "waits out the Fallback TTL when no FDv1 fallback is configured" do
            # Shortens the Fallback TTL.
            stub_const("LaunchDarkly::Impl::DataSystem::FDv2::FDV1_FALLBACK_TTL", 0.2)

            # An initializer error accompanied by fallback_to_fdv1.
            error_fetch = LaunchDarkly::Interfaces::DataSystem::FetchResult.new(
              result: LaunchDarkly::Result.fail(
                "boom",
                LaunchDarkly::Impl::DataSource::UnexpectedResponseError.new(500)
              ),
              fallback_to_fdv1: true
            )

            # An FDv2 synchronizer that delivers a flag.
            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("fdv2flag").on(true))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers([StubInitializerBuilder.new(error_fetch)])
              .synchronizers([td.test_data_ds_builder])
              .build

            flag_seen = Concurrent::Event.new
            flag_listener = Object.new
            flag_listener.define_singleton_method(:update) do |_flag_change|
              flag_seen.set
            end

            states = []
            status_listener = Object.new
            status_listener.define_singleton_method(:update) do |status|
              states << status.state
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.flag_change_broadcaster.add_listener(flag_listener)
            fdv2.data_source_status_provider.add_listener(status_listener)

            started = Impl::Util.monotonic_seconds
            fdv2.start
            begin
              # Wait for the flag from the FDv2 synchronizer.
              expect(flag_seen.wait(2)).to be true

              # The flag arrived after the jittered Fallback TTL, which is at least half of the TTL.
              expect(Impl::Util.monotonic_seconds - started).to be >= 0.1

              # The data system never reported OFF.
              expect(states).not_to include(LaunchDarkly::Interfaces::DataSource::Status::OFF)
            ensure
              fdv2.stop
            end
          end

          it "waits out the server's Fallback TTL" do
            # An initializer error accompanied by fallback_to_fdv1 with a 0.2-second TTL.
            error_fetch = LaunchDarkly::Interfaces::DataSystem::FetchResult.new(
              result: LaunchDarkly::Result.fail(
                "boom",
                LaunchDarkly::Impl::DataSource::UnexpectedResponseError.new(500)
              ),
              fallback_to_fdv1: true,
              fallback_ttl: 0.2
            )

            # An FDv2 synchronizer that delivers a flag.
            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("fdv2flag").on(true))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers([StubInitializerBuilder.new(error_fetch)])
              .synchronizers([td.test_data_ds_builder])
              .build

            flag_seen = Concurrent::Event.new
            flag_listener = Object.new
            flag_listener.define_singleton_method(:update) do |_flag_change|
              flag_seen.set
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.flag_change_broadcaster.add_listener(flag_listener)

            started = Impl::Util.monotonic_seconds
            fdv2.start
            begin
              # Wait for the flag from the FDv2 synchronizer.
              expect(flag_seen.wait(2)).to be true

              # The flag arrived after the server's Fallback TTL, which is not jittered.
              expect(Impl::Util.monotonic_seconds - started).to be >= 0.2
            ensure
              fdv2.stop
            end
          end

          context "with no FDv2 synchronizer configured" do
            # The synchronizer phase runs on its own thread after the ready event, so the tests
            # wait on this event to make sure that the FDv1 fallback does not start later.
            let(:fdv1_built) { Concurrent::Event.new }
            let(:fdv1_builder) do
              builder = double("fdv1_fallback_builder")
              allow(builder).to receive(:build) { fdv1_built.set }
              builder
            end

            it "applies the initializer payload and does not build the FDv1 fallback" do
              td_initializer = LaunchDarkly::Integrations::TestDataV2.data_source
              td_initializer.update(td_initializer.flag("initialflag").on(true))
              initializer_fetch = td_initializer.test_data_ds_builder.build(sdk_key, config).fetch(nil)
              fallback_fetch = LaunchDarkly::Interfaces::DataSystem::FetchResult.new(
                result: initializer_fetch.result,
                fallback_to_fdv1: true
              )

              data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
                .initializers([StubInitializerBuilder.new(fallback_fetch)])
                .synchronizers(nil)
                .fdv1_compatible_synchronizer(fdv1_builder)
                .build

              fdv2 = FDv2.new(sdk_key, config, data_system_config)

              ready_event = fdv2.start
              begin
                expect(ready_event.wait(2)).to be true
                expect(fdv2.store.get(LaunchDarkly::Impl::DataStore::FEATURES, "initialflag")).not_to be_nil
                expect(fdv2.data_source_status_provider.status.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
                expect(fdv1_built.wait(0.5)).to be false
                expect(fdv1_builder).not_to have_received(:build)
              ensure
                fdv2.stop
              end
            end

            it "signals readiness without building the FDv1 fallback when the initializer fails" do
              error_fetch = LaunchDarkly::Interfaces::DataSystem::FetchResult.new(
                result: LaunchDarkly::Result.fail(
                  "boom",
                  LaunchDarkly::Impl::DataSource::UnexpectedResponseError.new(500)
                ),
                fallback_to_fdv1: true
              )

              data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
                .initializers([StubInitializerBuilder.new(error_fetch)])
                .synchronizers(nil)
                .fdv1_compatible_synchronizer(fdv1_builder)
                .build

              fdv2 = FDv2.new(sdk_key, config, data_system_config)

              ready_event = fdv2.start
              begin
                # Readiness does not wait for the Fallback TTL.
                expect(ready_event.wait(0.5)).to be true
                expect(fdv2.data_source_status_provider.status.state).not_to eq(LaunchDarkly::Interfaces::DataSource::Status::OFF)
                expect(fdv1_built.wait(0.5)).to be false
                expect(fdv1_builder).not_to have_received(:build)
              ensure
                fdv2.stop
              end
            end
          end
        end

        context "during a fallback to FDv1" do
          it "keeps the FDv1 synchronizer running when another directive arrives" do
            # A primary that requests a fallback to FDv1.
            primary = double("primary_synchronizer", name: "primary", stop: nil)
            allow(primary).to receive(:sync).and_yield(
              LaunchDarkly::Interfaces::DataSystem::Update.new(state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED, fallback_to_fdv1: true)
            )

            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("fdv1flag").on(true))
            change_set = td.test_data_ds_builder.build(sdk_key, config).fetch(nil).result.value.change_set

            fdv1_stopped = Concurrent::Event.new
            fdv1 = double("fdv1_synchronizer", name: "fdv1")
            allow(fdv1).to receive(:sync) do |_store, &block|
              # The FDv1 synchronizer reports another directive, then delivers a flag.
              block.call(LaunchDarkly::Interfaces::DataSystem::Update.new(state: LaunchDarkly::Interfaces::DataSource::Status::VALID, fallback_to_fdv1: true))
              block.call(LaunchDarkly::Interfaces::DataSystem::Update.new(state: LaunchDarkly::Interfaces::DataSource::Status::VALID, change_set: change_set))
              fdv1_stopped.wait
            end
            allow(fdv1).to receive(:stop) { fdv1_stopped.set }
            fdv1_builder = double("fdv1_builder", build: fdv1)

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(nil)
              .synchronizers([MockBuilder.new(primary)])
              .fdv1_compatible_synchronizer(fdv1_builder)
              .build

            flag_seen = Concurrent::Event.new
            flag_listener = Object.new
            flag_listener.define_singleton_method(:update) do |_flag_change|
              flag_seen.set
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.flag_change_broadcaster.add_listener(flag_listener)

            fdv2.start
            begin
              # Wait for the flag that the FDv1 synchronizer delivers after the second directive.
              expect(flag_seen.wait(2)).to be true

              # The FDv1 synchronizer kept running instead of being built again.
              expect(fdv1_builder).to have_received(:build).once
            ensure
              fdv2.stop
            end
          end

          it "keeps polling after a directive on an error" do
            # A primary that requests a fallback to FDv1.
            primary = double("primary_synchronizer", name: "primary", stop: nil)
            allow(primary).to receive(:sync).and_yield(
              LaunchDarkly::Interfaces::DataSystem::Update.new(state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED, fallback_to_fdv1: true)
            )

            # A 503 that carries another directive.
            failure = LaunchDarkly::Result.fail(
              "error",
              LaunchDarkly::Impl::DataSource::UnexpectedResponseError.new(503),
              { LD_FD_FALLBACK_HEADER => "true" }
            )

            # A successful response that delivers a flag.
            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("fdv1flag").on(true))
            success = LaunchDarkly::Result.success(td.test_data_ds_builder.build(sdk_key, config).fetch(nil).result.value.change_set, {})

            # The first FDv1 poll gets the 503, and every later poll succeeds.
            requester = double("requester", stop: nil)
            allow(requester).to receive(:fetch).and_return(failure, success)

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(nil)
              .synchronizers([MockBuilder.new(primary)])
              .fdv1_compatible_synchronizer(MockBuilder.new(PollingDataSource.new(0.01, requester, $null_log)))
              .build

            flag_seen = Concurrent::Event.new
            flag_listener = Object.new
            flag_listener.define_singleton_method(:update) do |_flag_change|
              flag_seen.set
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.flag_change_broadcaster.add_listener(flag_listener)

            fdv2.start
            begin
              # Wait for the flag from the poll after the 503. A parked synchronizer would not poll again in time.
              expect(flag_seen.wait(2)).to be true
            ensure
              fdv2.stop
            end
          end

          it "returns to the FDv2 synchronizers when the Fallback TTL ends" do
            # Shortens the interval at which the end of the Fallback TTL is checked.
            stub_const("LaunchDarkly::Impl::DataSystem::FDv2::CONDITION_CHECK_INTERVAL", 0.05)

            requesting = double("requesting_synchronizer", name: "requesting", stop: nil)
            # The synchronizer requests a fallback to FDv1 for 0.2 seconds.
            allow(requesting).to receive(:sync).and_yield(
              LaunchDarkly::Interfaces::DataSystem::Update.new(state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED, fallback_to_fdv1: true, fallback_ttl: 0.2)
            )

            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("fdv2flag").on(true))

            primary_builder = double("primary_builder")
            # The primary requests the fallback, and then delivers the flag after the fallback ends.
            allow(primary_builder).to receive(:build).and_return(requesting, td.test_data_ds_builder.build(sdk_key, config))

            fdv1_stopped = Concurrent::Event.new
            fdv1 = double("fdv1_synchronizer", name: "fdv1")
            # The FDv1 synchronizer keeps running until it is stopped.
            allow(fdv1).to receive(:sync) { fdv1_stopped.wait }
            allow(fdv1).to receive(:stop) { fdv1_stopped.set }
            fdv1_builder = double("fdv1_builder", build: fdv1)

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(nil)
              .synchronizers([primary_builder])
              .fdv1_compatible_synchronizer(fdv1_builder)
              .build

            flag_seen = Concurrent::Event.new
            flag_listener = Object.new
            flag_listener.define_singleton_method(:update) do |_flag_change|
              flag_seen.set
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.flag_change_broadcaster.add_listener(flag_listener)

            fdv2.start
            begin
              # Wait for the flag from the primary after the Fallback TTL ends.
              expect(flag_seen.wait(2)).to be true

              # The FDv1 synchronizer ran once.
              expect(fdv1_builder).to have_received(:build).once

              # The primary ran before the fallback and after it.
              expect(primary_builder).to have_received(:build).twice
            ensure
              fdv2.stop
            end
          end

          it "returns to the FDv2 synchronizers when the Fallback TTL of a later directive ends" do
            # Shortens the interval at which the end of the Fallback TTL is checked.
            stub_const("LaunchDarkly::Impl::DataSystem::FDv2::CONDITION_CHECK_INTERVAL", 0.05)

            requesting = double("requesting_synchronizer", name: "requesting", stop: nil)
            # The synchronizer requests a fallback to FDv1 for the default Fallback TTL.
            allow(requesting).to receive(:sync).and_yield(
              LaunchDarkly::Interfaces::DataSystem::Update.new(state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED, fallback_to_fdv1: true)
            )

            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("fdv2flag").on(true))

            primary_builder = double("primary_builder")
            # The primary requests the fallback, and then delivers the flag after the fallback ends.
            allow(primary_builder).to receive(:build).and_return(requesting, td.test_data_ds_builder.build(sdk_key, config))

            fdv1_stopped = Concurrent::Event.new
            fdv1 = double("fdv1_synchronizer", name: "fdv1")
            allow(fdv1).to receive(:sync) do |_store, &block|
              # The FDv1 synchronizer requests the fallback again for 0.2 seconds, and then keeps running until it is stopped.
              block.call(LaunchDarkly::Interfaces::DataSystem::Update.new(state: LaunchDarkly::Interfaces::DataSource::Status::VALID, fallback_to_fdv1: true, fallback_ttl: 0.2))
              fdv1_stopped.wait
            end
            allow(fdv1).to receive(:stop) { fdv1_stopped.set }

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(nil)
              .synchronizers([primary_builder])
              .fdv1_compatible_synchronizer(double("fdv1_builder", build: fdv1))
              .build

            flag_seen = Concurrent::Event.new
            flag_listener = Object.new
            flag_listener.define_singleton_method(:update) do |_flag_change|
              flag_seen.set
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.flag_change_broadcaster.add_listener(flag_listener)

            fdv2.start
            begin
              # Wait for the flag from the primary after the later directive's Fallback TTL ends.
              expect(flag_seen.wait(2)).to be true
            ensure
              fdv2.stop
            end
          end
        end

        describe "payload filter key" do
          let(:data_system_config) do
            LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers([])
              .synchronizers([])
              .build
          end

          it "warns when a payload filter key is configured" do
            logger = double.as_null_object
            expect(logger).to receive(:warn)

            FDv2.new(sdk_key, LaunchDarkly::Config.new(logger: logger, payload_filter_key: "microservice-1"), data_system_config)
          end

          it "does not warn when no payload filter key is configured" do
            logger = double.as_null_object
            expect(logger).not_to receive(:warn)

            FDv2.new(sdk_key, LaunchDarkly::Config.new(logger: logger), data_system_config)
          end
        end

        describe "failed store apply" do
          let(:types) { LaunchDarkly::Interfaces::DataSystem }

          # The store cannot decode this flag, because rules must be an array.
          def undecodable_change_set
            change = types::Change.new(
              action: types::ChangeType::PUT,
              kind: types::ObjectKind::FLAG,
              key: :bad,
              version: 1,
              object: { key: "bad", version: 1, rules: "x" }
            )
            types::ChangeSet.new(
              intent_code: types::IntentCode::TRANSFER_FULL,
              changes: [change],
              selector: types::Selector.new(state: "p:1", version: 1)
            )
          end

          it "moves to the next initializer when the store rejects a basis" do
            bad_initializer = double("bad-initializer", name: "bad-initializer")
            basis = types::Basis.new(change_set: undecodable_change_set, persist: false, environment_id: nil)
            allow(bad_initializer).to receive(:fetch).and_return(
              types::FetchResult.new(result: LaunchDarkly::Result.success(basis))
            )
            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("flagkey").on(true))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers([MockBuilder.new(bad_initializer), td.test_data_ds_builder])
              .synchronizers(nil)
              .build
            fdv2 = FDv2.new(sdk_key, config, data_system_config)

            begin
              expect(fdv2.start.wait(2)).to be true
              expect(fdv2.store.get(LaunchDarkly::Impl::DataStore::FEATURES, "flagkey")).not_to be_nil
              expect(fdv2.data_source_status_provider.status.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            ensure
              fdv2.stop
            end
          end

          it "does not report valid or signal readiness when the store rejects every basis" do
            bad_initializer = double("bad-initializer", name: "bad-initializer")
            basis = types::Basis.new(change_set: undecodable_change_set, persist: false, environment_id: nil)
            allow(bad_initializer).to receive(:fetch).and_return(
              types::FetchResult.new(result: LaunchDarkly::Result.success(basis))
            )

            # A pending synchronizer keeps the data system from declaring itself ready
            # once the initializers are exhausted.
            stopped = Concurrent::Event.new
            synchronizer = double("pending-synchronizer", name: "pending-synchronizer")
            allow(synchronizer).to receive(:sync) { stopped.wait }
            allow(synchronizer).to receive(:stop) { stopped.set }

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers([MockBuilder.new(bad_initializer)])
              .synchronizers([MockBuilder.new(synchronizer)])
              .build
            fdv2 = FDv2.new(sdk_key, config, data_system_config)

            begin
              expect(fdv2.start.wait(0.5)).to be false
              expect(fdv2.data_source_status_provider.status.state).not_to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            ensure
              fdv2.stop
            end
          end

          it "records a store error and does not signal readiness when the store rejects a synchronizer update" do
            stopped = Concurrent::Event.new
            applied = Concurrent::Event.new
            synchronizer = double("bad-synchronizer", name: "bad-synchronizer")
            allow(synchronizer).to receive(:stop) { stopped.set }

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(nil)
              .synchronizers([MockBuilder.new(synchronizer)])
              .build
            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            allow(synchronizer).to receive(:sync) do |_store, &block|
              block.call(types::Update.new(
                state: LaunchDarkly::Interfaces::DataSource::Status::VALID,
                change_set: undecodable_change_set
              ))
              applied.set
              stopped.wait
            end

            begin
              ready_event = fdv2.start
              expect(applied.wait(2)).to be true
              # Let the data system consume the update before it checks the status.
              sleep 0.2
              status = fdv2.data_source_status_provider.status
              # An interruption before the first valid update keeps the state at INITIALIZING.
              expect(status.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INITIALIZING)
              expect(status.last_error.kind).to eq(LaunchDarkly::Interfaces::DataSource::ErrorInfo::STORE_ERROR)
              expect(ready_event.set?).to be false
            ensure
              fdv2.stop
            end
          end

          it "does not report valid or signal readiness from a later retry reset" do
            stopped = Concurrent::Event.new
            synchronizer = double("bad-synchronizer", name: "bad-synchronizer")
            allow(synchronizer).to receive(:stop) { stopped.set }
            allow(synchronizer).to receive(:sync) do |_store, &block|
              # The store rejects this update.
              block.call(types::Update.new(state: LaunchDarkly::Interfaces::DataSource::Status::VALID, change_set: undecodable_change_set))
              # The synchronizer then reports its retry reset with no change set.
              block.call(types::Update.new(state: LaunchDarkly::Interfaces::DataSource::Status::VALID, reset_threshold_met: true))
              # This failure marks the point at which the data system has handled the reset.
              block.call(types::Update.new(
                state: LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED,
                error: LaunchDarkly::Interfaces::DataSource::ErrorInfo.new(LaunchDarkly::Interfaces::DataSource::ErrorInfo::UNKNOWN, 0, "marker", Time.now)
              ))
              stopped.wait
            end

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(nil)
              .synchronizers([MockBuilder.new(synchronizer)])
              .build

            marker_seen = Concurrent::Event.new
            status_listener = Object.new
            status_listener.define_singleton_method(:update) do |status|
              marker_seen.set if status.last_error&.message == "marker"
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.data_source_status_provider.add_listener(status_listener)

            begin
              ready_event = fdv2.start
              # Wait for the data system to handle the marker failure.
              expect(marker_seen.wait(2)).to be true

              # The reset did not report VALID, so the state is still INITIALIZING.
              expect(fdv2.data_source_status_provider.status.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INITIALIZING)

              # The reset did not signal readiness.
              expect(ready_event.set?).to be false
            ensure
              fdv2.stop
            end
          end
        end

        describe "data source status" do
          it "publishes the valid status before releasing ready waiters" do
            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("flagkey").on(true))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .synchronizers([td.test_data_ds_builder])
              .build

            fdv2 = FDv2.new(sdk_key, config, data_system_config)

            ready_event = fdv2.start
            expect(ready_event.wait(2)).to be true
            expect(fdv2.data_source_status_provider.status.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)

            fdv2.stop
          end

          it "publishes the valid status when an initializer supplies the basis" do
            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("flagkey").on(true))

            # With no synchronizers, the initializer is the only thing that can
            # report a status, so this is the whole lifetime of the data system.
            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers([td.test_data_ds_builder])
              .synchronizers(nil)
              .build

            fdv2 = FDv2.new(sdk_key, config, data_system_config)

            ready_event = fdv2.start
            expect(ready_event.wait(2)).to be true
            expect(fdv2.data_source_status_provider.status.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)

            fdv2.stop
          end
        end

        describe "synchronizer stop error handling" do
          it "fails over to the next synchronizer when a failing synchronizer raises from stop" do
            primary = double("failing-primary", name: "failing-primary")
            allow(primary).to receive(:sync).and_raise(StandardError, "sync boom")
            allow(primary).to receive(:stop).and_raise(StandardError, "stop boom")

            secondary_td = LaunchDarkly::Integrations::TestDataV2.data_source
            secondary_td.update(secondary_td.flag("flagkey").on(true))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .synchronizers([MockBuilder.new(primary), secondary_td.test_data_ds_builder])
              .build

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            begin
              ready_event = fdv2.start
              expect(ready_event.wait(2)).to be true

              deadline = Time.now + 2
              flag = nil
              while Time.now < deadline
                flag = fdv2.store.get(LaunchDarkly::Impl::DataStore::FEATURES, "flagkey")
                break if flag

                sleep 0.02
              end

              expect(flag).not_to be_nil
              expect(fdv2.data_source_status_provider.status.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            ensure
              fdv2.stop
            end
          end

          it "clears active synchronizer when stop raises during shutdown" do
            started = Concurrent::Event.new
            unblock = Concurrent::Event.new
            sync = double("raising-stop-sync", name: "raising-stop-sync")
            allow(sync).to receive(:sync) do
              started.set
              unblock.wait(2)
            end
            allow(sync).to receive(:stop) do
              unblock.set
              raise StandardError, "stop boom"
            end

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .synchronizers([MockBuilder.new(sync)])
              .build

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.start
            expect(started.wait(2)).to be true

            expect { fdv2.stop }.not_to raise_error
            expect(fdv2.instance_variable_get(:@active_synchronizer)).to be_nil
          end

          it "fails over to the next synchronizer when stop raises NotImplementedError" do
            primary = double("unimplemented-stop-primary", name: "unimplemented-stop-primary")
            allow(primary).to receive(:sync).and_raise(StandardError, "sync boom")
            allow(primary).to receive(:stop).and_raise(NotImplementedError, "stop not implemented")

            secondary_td = LaunchDarkly::Integrations::TestDataV2.data_source
            secondary_td.update(secondary_td.flag("flagkey").on(true))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .synchronizers([MockBuilder.new(primary), secondary_td.test_data_ds_builder])
              .build

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            begin
              ready_event = fdv2.start
              expect(ready_event.wait(2)).to be true

              deadline = Time.now + 2
              flag = nil
              while Time.now < deadline
                flag = fdv2.store.get(LaunchDarkly::Impl::DataStore::FEATURES, "flagkey")
                break if flag

                sleep 0.02
              end

              expect(flag).not_to be_nil
              expect(fdv2.data_source_status_provider.status.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            ensure
              fdv2.stop
            end
          end

          it "clears active synchronizer when stop raises NotImplementedError during shutdown" do
            started = Concurrent::Event.new
            unblock = Concurrent::Event.new
            sync = double("unimplemented-stop-sync", name: "unimplemented-stop-sync")
            allow(sync).to receive(:sync) do
              started.set
              unblock.wait(2)
            end
            allow(sync).to receive(:stop) do
              unblock.set
              raise NotImplementedError, "stop not implemented"
            end

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .synchronizers([MockBuilder.new(sync)])
              .build

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.start
            expect(started.wait(2)).to be true

            expect { fdv2.stop }.not_to raise_error
            expect(fdv2.instance_variable_get(:@active_synchronizer)).to be_nil
          end
        end
      end
    end
  end
end

