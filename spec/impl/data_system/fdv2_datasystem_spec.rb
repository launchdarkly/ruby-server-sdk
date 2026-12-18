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
          it "falls back to secondary synchronizer when primary fails" do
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

        describe "status seen by the next synchronizer" do
          # fallback_condition fires only for INITIALIZING and INTERRUPTED, so the status a failed
          # synchronizer leaves behind decides whether the next one can ever fall back. These specs
          # capture the status at the moment the next synchronizer starts.
          def failing_synchronizer(name, *updates)
            sync = double(name)
            allow(sync).to receive(:name).and_return(name)
            allow(sync).to receive(:stop)
            stub = allow(sync).to receive(:sync)
            updates.reduce(stub) { |s, u| s.and_yield(u) }
            sync
          end

          def capturing_synchronizer(fdv2_ref, seen)
            sync = double("capturing")
            allow(sync).to receive(:name).and_return("capturing")
            allow(sync).to receive(:stop)
            allow(sync).to receive(:sync) { seen.set(fdv2_ref.value.data_source_status_provider.status) }
            sync
          end

          def run_and_capture(initializers, first)
            fdv2_ref = Concurrent::AtomicReference.new
            seen = Concurrent::IVar.new
            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers(initializers)
              .synchronizers([MockBuilder.new(first), MockBuilder.new(capturing_synchronizer(fdv2_ref, seen))])
              .build
            fdv2_ref.set(FDv2.new(sdk_key, config, data_system_config))
            fdv2_ref.value.start
            status = seen.value(5)
            fdv2_ref.value.stop
            status
          end

          let(:off_update) do
            LaunchDarkly::Interfaces::DataSystem::Update.new(
              state: LaunchDarkly::Interfaces::DataSource::Status::OFF,
              error: LaunchDarkly::Interfaces::DataSource::ErrorInfo.new(
                LaunchDarkly::Interfaces::DataSource::ErrorInfo::ERROR_RESPONSE, 401, "unauthorized", Time.now
              )
            )
          end

          it "is INITIALIZING after a permanent failure before initialization" do
            status = run_and_capture(nil, failing_synchronizer("off", off_update))

            expect(status.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INITIALIZING)
            expect(status.last_error.status_code).to eq(401)
          end

          it "is INTERRUPTED after a permanent failure once initialized" do
            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("flagkey").on(true))
            valid = LaunchDarkly::Interfaces::DataSystem::Update.new(state: LaunchDarkly::Interfaces::DataSource::Status::VALID)

            status = run_and_capture([td.test_data_ds_builder], failing_synchronizer("off", valid, off_update))

            expect(status.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
            expect(status.last_error.status_code).to eq(401)
          end

          it "is INTERRUPTED after a synchronizer ends without reporting a state" do
            valid = LaunchDarkly::Interfaces::DataSystem::Update.new(state: LaunchDarkly::Interfaces::DataSource::Status::VALID)

            status = run_and_capture(nil, failing_synchronizer("ends", valid))

            expect(status.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
            expect(status.last_error.message).to include("shut down unexpectedly")
          end
        end

        describe "shutdown when both synchronizers fail" do
          it "shuts down data source when both primary and secondary fail" do
            mock_primary = double("primary_synchronizer")
            allow(mock_primary).to receive(:name).and_return("mock-primary")
            allow(mock_primary).to receive(:stop)
            # Return empty - sync yields nothing (synchronizer fails)
            allow(mock_primary).to receive(:sync)

            mock_secondary = double("secondary_synchronizer")
            allow(mock_secondary).to receive(:name).and_return("mock-secondary")
            allow(mock_secondary).to receive(:stop)
            # Return empty - sync yields nothing (synchronizer fails)
            allow(mock_secondary).to receive(:sync)

            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("flagkey").on(true))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers([td.test_data_ds_builder])
              .synchronizers(
                [
                  MockBuilder.new(mock_primary),
                  MockBuilder.new(mock_secondary),
                ])
              .build

            changed = Concurrent::Event.new

            listener = Object.new
            listener.define_singleton_method(:update) do |status|
              changed.set if status.state == LaunchDarkly::Interfaces::DataSource::Status::OFF
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.data_source_status_provider.add_listener(listener)

            ready_event = fdv2.start
            expect(ready_event.wait(2)).to be true

            expect(changed.wait(5)).to be true
            expect(fdv2.data_source_status_provider.status.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::OFF)

            fdv2.stop
          end
        end

        describe "synchronizer that cannot be built" do
          it "reports OFF after an initializer reported VALID" do
            failing_builder = Object.new
            failing_builder.define_singleton_method(:build) { |_sdk_key, _config| raise "cannot build" }

            td = LaunchDarkly::Integrations::TestDataV2.data_source
            td.update(td.flag("flagkey").on(true))

            data_system_config = LaunchDarkly::DataSystem::ConfigBuilder.new
              .initializers([td.test_data_ds_builder])
              .synchronizers([failing_builder])
              .build

            off = Concurrent::Event.new
            listener = Object.new
            listener.define_singleton_method(:update) do |status|
              off.set if status.state == LaunchDarkly::Interfaces::DataSource::Status::OFF
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.data_source_status_provider.add_listener(listener)

            expect(fdv2.start.wait(2)).to be true
            expect(off.wait(5)).to be true

            status = fdv2.data_source_status_provider.status
            expect(status.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::OFF)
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

          it "transitions the data source status to OFF when fallback is requested but no FDv1 fallback configured" do
            # An initializer error accompanied by fallback_to_fdv1 with no FDv1 fallback configured
            # must produce an OFF status -- the directive takes precedence over the regular failover
            # algorithm, which would otherwise leave the system stuck in INITIALIZING.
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
              .build

            off_status = Concurrent::Event.new
            listener = Object.new
            listener.define_singleton_method(:update) do |status|
              off_status.set if status.state == LaunchDarkly::Interfaces::DataSource::Status::OFF
            end

            fdv2 = FDv2.new(sdk_key, config, data_system_config)
            fdv2.data_source_status_provider.add_listener(listener)

            ready_event = fdv2.start
            expect(ready_event.wait(2)).to be true
            expect(off_status.wait(2)).to be true
            expect(fdv2.data_source_status_provider.status.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::OFF)

            fdv2.stop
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
      end
    end
  end
end

