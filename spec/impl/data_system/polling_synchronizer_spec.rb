# frozen_string_literal: true

require "spec_helper"
require "ldclient-rb/impl/data_system/polling"
require "ldclient-rb/interfaces"

module LaunchDarkly
  module Impl
    module DataSystem
      RSpec.describe PollingDataSource do
        let(:logger) { double("Logger", info: nil, warn: nil, error: nil, debug: nil) }

        class ListBasedRequester
          include LaunchDarkly::DataSystem::Requester

          def initialize(results)
            @results = results
            @index = 0
          end

          def fetch(selector)
            @results[@index].tap { @index += 1 }
          end
        end

        class RequesterWithCleanup
          include LaunchDarkly::DataSystem::Requester

          attr_reader :stop_called

          def initialize(results)
            @results = results
            @index = 0
            @stop_called = false
          end

          def fetch(selector)
            @results[@index].tap { @index += 1 }
          end

          def stop
            @stop_called = true
          end
        end

        class MockSelectorStore
          include LaunchDarkly::Interfaces::DataSystem::SelectorStore

          def initialize(selector)
            @selector = selector
          end

          def selector
            @selector
          end
        end

        describe "#sync" do
          it "handles no changes" do
            change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.no_changes
            headers = {}
            polling_result = LaunchDarkly::Result.success(change_set, headers)

            synchronizer = PollingDataSource.new(0.01, ListBasedRequester.new([polling_result]), logger)
            updates = []

            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
                break
              end
            end

            thread.join(1)
            synchronizer.stop

            expect(updates.length).to eq(1)
            valid = updates[0]

            expect(valid.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            expect(valid.error).to be_nil
            expect(valid.fallback_to_fdv1).to eq(false)
            expect(valid.environment_id).to be_nil
            expect(valid.change_set).not_to be_nil
            expect(valid.change_set.intent_code).to eq(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_NONE)
            expect(valid.change_set.changes.length).to eq(0)
          end

          it "handles empty changeset" do
            builder = LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.new
            builder.start(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL)
            change_set = builder.finish(LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "p:SOMETHING:300", version: 300))
            headers = {}
            polling_result = LaunchDarkly::Result.success(change_set, headers)

            synchronizer = PollingDataSource.new(0.01, ListBasedRequester.new([polling_result]), logger)
            updates = []

            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
                break
              end
            end

            thread.join(1)
            synchronizer.stop

            expect(updates.length).to eq(1)
            valid = updates[0]

            expect(valid.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            expect(valid.error).to be_nil
            expect(valid.fallback_to_fdv1).to eq(false)
            expect(valid.environment_id).to be_nil
            expect(valid.change_set).not_to be_nil
            expect(valid.change_set.changes.length).to eq(0)
            expect(valid.change_set.selector).not_to be_nil
            expect(valid.change_set.selector.version).to eq(300)
            expect(valid.change_set.selector.state).to eq("p:SOMETHING:300")
            expect(valid.change_set.intent_code).to eq(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL)
          end

          it "handles put objects" do
            builder = LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.new
            builder.start(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL)
            builder.add_put(
              LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
              :flagkey,
              100,
              { key: "flagkey" }
            )
            change_set = builder.finish(LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "p:SOMETHING:300", version: 300))
            headers = {}
            polling_result = LaunchDarkly::Result.success(change_set, headers)

            synchronizer = PollingDataSource.new(0.01, ListBasedRequester.new([polling_result]), logger)
            updates = []

            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
                break
              end
            end

            thread.join(1)
            synchronizer.stop

            expect(updates.length).to eq(1)
            valid = updates[0]

            expect(valid.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            expect(valid.error).to be_nil
            expect(valid.fallback_to_fdv1).to eq(false)
            expect(valid.environment_id).to be_nil
            expect(valid.change_set).not_to be_nil
            expect(valid.change_set.changes.length).to eq(1)
            expect(valid.change_set.changes[0].action).to eq(LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT)
            expect(valid.change_set.changes[0].kind).to eq(LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG)
            expect(valid.change_set.changes[0].key).to eq(:flagkey)
            expect(valid.change_set.changes[0].object).to eq({ key: "flagkey" })
            expect(valid.change_set.changes[0].version).to eq(100)
            expect(valid.change_set.selector).not_to be_nil
            expect(valid.change_set.selector.version).to eq(300)
            expect(valid.change_set.selector.state).to eq("p:SOMETHING:300")
            expect(valid.change_set.intent_code).to eq(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL)
          end

          it "handles delete objects" do
            builder = LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.new
            builder.start(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL)
            builder.add_delete(LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG, :flagkey, 101)
            change_set = builder.finish(LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "p:SOMETHING:300", version: 300))
            headers = {}
            polling_result = LaunchDarkly::Result.success(change_set, headers)

            synchronizer = PollingDataSource.new(0.01, ListBasedRequester.new([polling_result]), logger)
            updates = []

            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
                break
              end
            end

            thread.join(1)
            synchronizer.stop

            expect(updates.length).to eq(1)
            valid = updates[0]

            expect(valid.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            expect(valid.error).to be_nil
            expect(valid.fallback_to_fdv1).to eq(false)
            expect(valid.environment_id).to be_nil
            expect(valid.change_set).not_to be_nil
            expect(valid.change_set.changes.length).to eq(1)
            expect(valid.change_set.changes[0].action).to eq(LaunchDarkly::Interfaces::DataSystem::ChangeType::DELETE)
            expect(valid.change_set.changes[0].kind).to eq(LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG)
            expect(valid.change_set.changes[0].key).to eq(:flagkey)
            expect(valid.change_set.changes[0].version).to eq(101)
            expect(valid.change_set.selector).not_to be_nil
            expect(valid.change_set.selector.version).to eq(300)
            expect(valid.change_set.selector.state).to eq("p:SOMETHING:300")
            expect(valid.change_set.intent_code).to eq(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL)
          end

          it "generic error interrupts and recovers" do
            builder = LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.new
            builder.start(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL)
            builder.add_delete(LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG, "flagkey", 101)
            change_set = builder.finish(LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "p:SOMETHING:300", version: 300))
            headers = {}
            polling_result = LaunchDarkly::Result.success(change_set, headers)

            synchronizer = PollingDataSource.new(
              0.01,
              ListBasedRequester.new([
                                       LaunchDarkly::Result.fail("error for test"),
                polling_result,
                                     ]),
              logger
            )
            updates = []

            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
                break if updates.length >= 2
              end
            end

            thread.join(2)
            synchronizer.stop

            expect(updates.length).to eq(2)
            interrupted = updates[0]
            valid = updates[1]

            expect(interrupted.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
            expect(interrupted.error).not_to be_nil
            expect(interrupted.error.kind).to eq(LaunchDarkly::Interfaces::DataSource::ErrorInfo::NETWORK_ERROR)
            expect(interrupted.error.status_code).to eq(0)
            expect(interrupted.error.message).to eq("error for test")
            expect(interrupted.fallback_to_fdv1).to eq(false)
            expect(interrupted.environment_id).to be_nil

            expect(valid.change_set).not_to be_nil
            expect(valid.change_set.changes.length).to eq(1)
            expect(valid.change_set.intent_code).to eq(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL)
            expect(valid.change_set.changes[0].action).to eq(LaunchDarkly::Interfaces::DataSystem::ChangeType::DELETE)
          end

          it "recoverable error continues" do
            builder = LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.new
            builder.start(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL)
            builder.add_delete(LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG, "flagkey", 101)
            change_set = builder.finish(LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "p:SOMETHING:300", version: 300))
            headers = {}
            polling_result = LaunchDarkly::Result.success(change_set, headers)

            failure = LaunchDarkly::Result.fail(
              "error for test",
              LaunchDarkly::Impl::DataSource::UnexpectedResponseError.new(408)
            )

            # The requester returns a 408, then a successful response.
            synchronizer = PollingDataSource.new(
              0.01,
              ListBasedRequester.new([failure, polling_result]),
              logger
            )
            updates = []

            # Run sync until it yields two updates.
            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
                break if updates.length >= 2
              end
            end

            thread.join(2)
            synchronizer.stop

            # Sync yielded one update per response.
            expect(updates.length).to eq(2)

            # The first update reports the 408 as a normal failure.
            interrupted = updates[0]
            expect(interrupted.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
            expect(interrupted.error).not_to be_nil
            expect(interrupted.error.kind).to eq(LaunchDarkly::Interfaces::DataSource::ErrorInfo::ERROR_RESPONSE)
            expect(interrupted.error.status_code).to eq(408)
            expect(interrupted.fallback_to_fdv1).to eq(false)
            expect(interrupted.environment_id).to be_nil
            expect(interrupted.unexpected_failure).to be false

            # The second update reports the successful response.
            valid = updates[1]
            expect(valid.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            expect(valid.error).to be_nil
            expect(valid.fallback_to_fdv1).to eq(false)
            expect(valid.environment_id).to be_nil
            expect(valid.change_set).not_to be_nil
            expect(valid.change_set.changes.length).to eq(1)
            expect(valid.change_set.intent_code).to eq(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL)
            expect(valid.change_set.changes[0].action).to eq(LaunchDarkly::Interfaces::DataSystem::ChangeType::DELETE)
          end

          it "does not poll again when stopped during the wait after a recoverable error" do
            failure = LaunchDarkly::Result.fail(
              "error for test",
              LaunchDarkly::Impl::DataSource::UnexpectedResponseError.new(503)
            )
            success = LaunchDarkly::Result.success(LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.no_changes, {})
            requester = ListBasedRequester.new([failure, success])
            fetches = 0
            allow(requester).to receive(:fetch).and_wrap_original do |original, *args|
              fetches += 1
              original.call(*args)
            end

            synchronizer = PollingDataSource.new(1000, requester, logger)
            # The delay makes the gap between the two events that stop sets longer.
            allow(synchronizer.instance_variable_get(:@stop)).to receive(:set).and_wrap_original do |original|
              sleep 0.2
              original.call
            end
            updates = []
            received = Concurrent::Event.new

            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
                received.set
              end
            end

            begin
              expect(received.wait(1)).to be true
              expect(updates.first.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)

              synchronizer.stop
              expect(thread.join(1)).not_to be_nil
              expect(fetches).to eq(1)
              expect(updates.length).to eq(1)
            ensure
              thread.kill
            end
          end

          it "reports an unexpected failure and stops polling" do
            # A 401, which is an unexpected failure.
            failure = LaunchDarkly::Result.fail(
              "error for test",
              LaunchDarkly::Impl::DataSource::UnexpectedResponseError.new(401)
            )

            synchronizer = PollingDataSource.new(
              0.01,
              ListBasedRequester.new([failure]),
              logger
            )
            updates = []

            # Run sync, collecting every update it yields.
            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
              end
            end

            # Sync returns within a second, without a stop.
            expect(thread.join(1)).not_to be_nil

            # Sync yielded only one update.
            expect(updates.length).to eq(1)

            # The update reports the 401 as an unexpected failure.
            failed = updates[0]
            expect(failed.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
            expect(failed.unexpected_failure).to be true
            expect(failed.error).not_to be_nil
            expect(failed.error.kind).to eq(LaunchDarkly::Interfaces::DataSource::ErrorInfo::ERROR_RESPONSE)
            expect(failed.error.status_code).to eq(401)
            expect(failed.fallback_to_fdv1).to eq(false)
            expect(failed.environment_id).to be_nil
            expect(failed.change_set).to be_nil
          end

          it "reports both an unexpected failure and the fallback directive, and stops polling" do
            # A 401 that carries the fallback directive.
            failure = LaunchDarkly::Result.fail(
              "error for test",
              LaunchDarkly::Impl::DataSource::UnexpectedResponseError.new(401),
              { LD_FD_FALLBACK_HEADER => 'true' }
            )

            synchronizer = PollingDataSource.new(0.01, ListBasedRequester.new([failure]), logger)
            updates = []

            # Run sync, collecting every update it yields.
            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
              end
            end

            # Sync returns within a second, without a stop.
            expect(thread.join(1)).not_to be_nil

            # Sync yielded only one update.
            expect(updates.length).to eq(1)

            # The update reports both the unexpected failure and the directive.
            expect(updates[0].state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
            expect(updates[0].unexpected_failure).to be true
            expect(updates[0].fallback_to_fdv1).to be true
          end

          it "reports the reset threshold on the second successful poll in a row" do
            success = LaunchDarkly::Result.success(LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.no_changes, {})
            failure = LaunchDarkly::Result.fail(
              "error for test",
              LaunchDarkly::Impl::DataSource::UnexpectedResponseError.new(503)
            )

            # Three successes, a normal failure, then two more successes.
            synchronizer = PollingDataSource.new(
              0.01,
              ListBasedRequester.new([success, success, success, failure, success, success]),
              logger
            )
            updates = []

            # Run sync until it yields six updates.
            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
                break if updates.length >= 6
              end
            end

            thread.join(1)
            synchronizer.stop

            # Only the second success of each run reports the reset threshold.
            expect(updates.map(&:reset_threshold_met)).to eq([false, true, false, false, false, true])
          end

          it "captures envid from success headers" do
            change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.no_changes
            headers = { LD_ENVID_HEADER => 'test-env-polling-123' }
            polling_result = LaunchDarkly::Result.success(change_set, headers)

            synchronizer = PollingDataSource.new(0.01, ListBasedRequester.new([polling_result]), logger)
            updates = []

            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
                break
              end
            end

            thread.join(1)
            synchronizer.stop

            expect(updates.length).to eq(1)
            valid = updates[0]

            expect(valid.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            expect(valid.error).to be_nil
            expect(valid.fallback_to_fdv1).to eq(false)
            expect(valid.environment_id).to eq('test-env-polling-123')
          end

          it "captures envid and fallback from success with changeset" do
            builder = LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.new
            builder.start(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL)
            builder.add_put(
              LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
              :flagkey,
              100,
              { key: "flagkey" }
            )
            change_set = builder.finish(LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "p:SOMETHING:300", version: 300))
            headers = {
              LD_ENVID_HEADER => 'test-env-456',
              LD_FD_FALLBACK_HEADER => 'true',
            }
            polling_result = LaunchDarkly::Result.success(change_set, headers)

            synchronizer = PollingDataSource.new(0.01, ListBasedRequester.new([polling_result]), logger)
            updates = []

            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
                break
              end
            end

            thread.join(1)
            synchronizer.stop

            expect(updates.length).to eq(1)
            valid = updates[0]

            expect(valid.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            expect(valid.environment_id).to eq('test-env-456')
            expect(valid.fallback_to_fdv1).to eq(true)
            expect(valid.change_set).not_to be_nil
            expect(valid.change_set.changes.length).to eq(1)
          end

          it "reports the Fallback TTL of a directive in the response headers" do
            # A successful response whose headers carry the directive with a 120-second TTL.
            success = LaunchDarkly::Result.success(
              LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.no_changes,
              { LD_FD_FALLBACK_HEADER => 'true', LD_FD_FALLBACK_TTL_HEADER => '120' }
            )

            synchronizer = PollingDataSource.new(0.01, ListBasedRequester.new([success]), logger)
            updates = []

            # Run sync until it yields one update.
            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
                break
              end
            end

            thread.join(1)
            synchronizer.stop

            # The update carries the directive and its TTL.
            expect(updates.length).to eq(1)
            expect(updates[0].fallback_to_fdv1).to be true
            expect(updates[0].fallback_ttl).to eq(120)
          end

          it "reports the directive and Fallback TTL of a goodbye, and stops polling" do
            # A goodbye with a 60-second TTL, in a response whose headers carry a 120-second TTL.
            goodbye = LaunchDarkly::Result.success(
              ProtocolV2::Goodbye.new(reason: "fdv1", fallback_to_fdv1: true, fallback_ttl: 60),
              { LD_ENVID_HEADER => 'test-env', LD_FD_FALLBACK_HEADER => 'true', LD_FD_FALLBACK_TTL_HEADER => '120' }
            )

            synchronizer = PollingDataSource.new(0.01, ListBasedRequester.new([goodbye]), logger)
            updates = []

            # Run sync, collecting every update it yields.
            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
              end
            end

            # Sync returns within a second, without a stop.
            expect(thread.join(1)).not_to be_nil

            # The only update carries the goodbye's directive and TTL instead of the header's.
            expect(updates.length).to eq(1)
            expect(updates[0].state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
            expect(updates[0].fallback_to_fdv1).to be true
            expect(updates[0].fallback_ttl).to eq(60)
            expect(updates[0].environment_id).to eq('test-env')
            expect(updates[0].change_set).to be_nil
          end

          it "reports the directive in the headers of a goodbye response, and stops polling" do
            # A goodbye without a directive, in a response whose headers carry one with a 120-second TTL.
            goodbye = LaunchDarkly::Result.success(
              ProtocolV2::Goodbye.new(reason: "fdv1"),
              { LD_FD_FALLBACK_HEADER => 'true', LD_FD_FALLBACK_TTL_HEADER => '120' }
            )

            synchronizer = PollingDataSource.new(0.01, ListBasedRequester.new([goodbye]), logger)
            updates = []

            # Run sync, collecting every update it yields.
            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
              end
            end

            # Sync returns within a second, without a stop.
            expect(thread.join(1)).not_to be_nil

            # The only update carries the header's directive and TTL.
            expect(updates.length).to eq(1)
            expect(updates[0].state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
            expect(updates[0].fallback_to_fdv1).to be true
            expect(updates[0].fallback_ttl).to eq(120)
          end

          it "keeps polling after a goodbye without a directive" do
            goodbye = LaunchDarkly::Result.success(ProtocolV2::Goodbye.new(reason: "maintenance"), {})
            change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.no_changes
            success = LaunchDarkly::Result.success(change_set, {})

            synchronizer = PollingDataSource.new(0.01, ListBasedRequester.new([goodbye, success]), logger)
            updates = []

            # Run sync until it yields one update.
            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
                break
              end
            end

            thread.join(1)
            synchronizer.stop

            # The goodbye yields nothing, so the first update comes from the next poll.
            expect(updates.length).to eq(1)
            expect(updates[0].state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            expect(updates[0].change_set).to be(change_set)
          end

          it "captures envid from error headers recoverable" do
            builder = LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.new
            builder.start(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL)
            builder.add_delete(LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG, "flagkey", 101)
            change_set = builder.finish(LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "p:SOMETHING:300", version: 300))
            headers_success = { LD_ENVID_HEADER => 'test-env-success' }
            polling_result = LaunchDarkly::Result.success(change_set, headers_success)

            headers_error = { LD_ENVID_HEADER => 'test-env-408' }
            failure = LaunchDarkly::Result.fail(
              "error for test",
              LaunchDarkly::Impl::DataSource::UnexpectedResponseError.new(408),
              headers_error
            )

            synchronizer = PollingDataSource.new(
              0.01,
              ListBasedRequester.new([failure, polling_result]),
              logger
            )
            updates = []

            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
                break if updates.length >= 2
              end
            end

            thread.join(2)
            synchronizer.stop

            expect(updates.length).to eq(2)
            interrupted = updates[0]
            valid = updates[1]

            expect(interrupted.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
            expect(interrupted.environment_id).to eq('test-env-408')
            expect(interrupted.error).not_to be_nil
            expect(interrupted.error.status_code).to eq(408)

            expect(valid.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            expect(valid.environment_id).to eq('test-env-success')
          end

          it "captures envid from error headers unrecoverable" do
            headers_error = { LD_ENVID_HEADER => 'test-env-401' }
            # A 401 with an environment ID header.
            failure = LaunchDarkly::Result.fail(
              "error for test",
              LaunchDarkly::Impl::DataSource::UnexpectedResponseError.new(401),
              headers_error
            )

            synchronizer = PollingDataSource.new(
              0.01,
              ListBasedRequester.new([failure]),
              logger
            )
            updates = []

            # Run sync, collecting every update it yields.
            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
              end
            end

            thread.join(1)
            synchronizer.stop

            # Sync yielded only one update.
            expect(updates.length).to eq(1)

            # The update carries the environment ID from the error response.
            failed = updates[0]
            expect(failed.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
            expect(failed.unexpected_failure).to be true
            expect(failed.environment_id).to eq('test-env-401')
            expect(failed.error).not_to be_nil
            expect(failed.error.status_code).to eq(401)
          end

          it "captures envid and fallback from error with fallback" do
            headers_error = {
              LD_ENVID_HEADER => 'test-env-503',
              LD_FD_FALLBACK_HEADER => 'true',
            }
            # A 503 that carries the fallback directive.
            failure = LaunchDarkly::Result.fail(
              "error for test",
              LaunchDarkly::Impl::DataSource::UnexpectedResponseError.new(503),
              headers_error
            )

            synchronizer = PollingDataSource.new(
              0.01,
              ListBasedRequester.new([failure]),
              logger
            )
            updates = []

            # Run sync until it yields one update.
            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
                break
              end
            end

            thread.join(1)
            synchronizer.stop

            # The update reports the directive on a normal failure.
            expect(updates.length).to eq(1)
            failed = updates[0]
            expect(failed.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
            expect(failed.unexpected_failure).to be false
            expect(failed.fallback_to_fdv1).to eq(true)
            expect(failed.environment_id).to eq('test-env-503')
          end

          it "captures envid from generic error with headers" do
            builder = LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.new
            builder.start(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL)
            change_set = builder.finish(LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "p:SOMETHING:300", version: 300))
            headers_success = {}
            polling_result = LaunchDarkly::Result.success(change_set, headers_success)

            headers_error = { LD_ENVID_HEADER => 'test-env-generic' }
            failure = LaunchDarkly::Result.fail("generic error for test", nil, headers_error)

            synchronizer = PollingDataSource.new(
              0.01,
              ListBasedRequester.new([failure, polling_result]),
              logger
            )
            updates = []

            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
                break if updates.length >= 2
              end
            end

            thread.join(2)
            synchronizer.stop

            expect(updates.length).to eq(2)
            interrupted = updates[0]
            valid = updates[1]

            expect(interrupted.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
            expect(interrupted.environment_id).to eq('test-env-generic')
            expect(interrupted.error).not_to be_nil
            expect(interrupted.error.kind).to eq(LaunchDarkly::Interfaces::DataSource::ErrorInfo::NETWORK_ERROR)

            expect(valid.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
          end

          it "preserves fallback header on JSON parse error" do
            headers_with_fallback = {
              LD_ENVID_HEADER => 'test-env-parse-error',
              LD_FD_FALLBACK_HEADER => 'true',
            }
            # Simulate a JSON parse error with fallback header
            parse_error_result = LaunchDarkly::Result.fail(
              "Failed to parse JSON: unexpected token",
              JSON::ParserError.new("unexpected token"),
              headers_with_fallback
            )

            synchronizer = PollingDataSource.new(
              0.01,
              ListBasedRequester.new([parse_error_result]),
              logger
            )
            updates = []

            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
                break  # Break after first update to avoid polling again
              end
            end

            thread.join(1)
            synchronizer.stop

            expect(updates.length).to eq(1)
            failed = updates[0]

            # The update reports the directive on a normal failure.
            expect(failed.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
            expect(failed.unexpected_failure).to be false
            expect(failed.fallback_to_fdv1).to eq(true)
            expect(failed.environment_id).to eq('test-env-parse-error')
            expect(failed.error).not_to be_nil
            expect(failed.error.kind).to eq(LaunchDarkly::Interfaces::DataSource::ErrorInfo::NETWORK_ERROR)
          end

          it "signals fallback on recoverable HTTP error with fallback header" do
            headers_with_fallback = {
              LD_ENVID_HEADER => 'test-env-408',
              LD_FD_FALLBACK_HEADER => 'true',
            }
            # 408 is a recoverable error
            error_result = LaunchDarkly::Result.fail(
              "error for test",
              LaunchDarkly::Impl::DataSource::UnexpectedResponseError.new(408),
              headers_with_fallback
            )

            synchronizer = PollingDataSource.new(
              0.01,
              ListBasedRequester.new([error_result]),
              logger
            )
            updates = []

            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
                break # Break after first update to avoid polling again
              end
            end

            sleep 0.1 # Give thread time to process first update
            synchronizer.stop
            thread.join(1)

            expect(updates.length).to eq(1)
            failed = updates[0]

            # The update reports the directive on a normal failure.
            expect(failed.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
            expect(failed.unexpected_failure).to be false
            expect(failed.fallback_to_fdv1).to eq(true)
            expect(failed.environment_id).to eq('test-env-408')
            expect(failed.error).not_to be_nil
            expect(failed.error.kind).to eq(LaunchDarkly::Interfaces::DataSource::ErrorInfo::ERROR_RESPONSE)
            expect(failed.error.status_code).to eq(408)
          end

          it "uses data but signals fallback on successful response with fallback header" do
            builder = LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.new
            builder.start(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL)
            change_set = builder.finish(LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "p:SOMETHING:300", version: 300))

            headers_with_fallback = {
              LD_ENVID_HEADER => 'test-env-success-fallback',
              LD_FD_FALLBACK_HEADER => 'true',
            }

            # Server sends successful response with valid data but also signals fallback
            success_result = LaunchDarkly::Result.success(change_set, headers_with_fallback)

            synchronizer = PollingDataSource.new(
              0.01,
              ListBasedRequester.new([success_result, success_result]),
              logger
            )
            updates = []

            # Run sync until it yields two updates.
            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
                break if updates.length >= 2
              end
            end

            thread.join(1)
            synchronizer.stop

            # Polling continued after the directive.
            expect(updates.length).to eq(2)
            valid = updates[0]

            # Should use the data (VALID state) but signal future fallback
            expect(valid.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            expect(valid.fallback_to_fdv1).to eq(true)
            expect(valid.environment_id).to eq('test-env-success-fallback')
            expect(valid.error).to be_nil
            expect(valid.change_set).not_to be_nil  # Data is provided
          end

          it "closes requester when sync exits" do
            change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.no_changes
            headers = {}
            polling_result = LaunchDarkly::Result.success(change_set, headers)

            requester = RequesterWithCleanup.new([polling_result])
            synchronizer = PollingDataSource.new(0.01, requester, logger)
            updates = []

            thread = Thread.new do
              synchronizer.sync(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)) do |update|
                updates << update
                break
              end
            end

            thread.join(1)
            expect(requester.stop_called).to eq(true)
          end

          it "closes requester when fetch is called" do
            change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.no_changes
            headers = {}
            polling_result = LaunchDarkly::Result.success(change_set, headers)

            requester = RequesterWithCleanup.new([polling_result])
            synchronizer = PollingDataSource.new(0.01, requester, logger)

            # Call fetch (used when PollingDataSource is an Initializer)
            basis_result = synchronizer.fetch(MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector))

            expect(basis_result).to be_success
            expect(requester.stop_called).to eq(true)
          end
        end
      end
    end
  end
end
