# frozen_string_literal: true

require "spec_helper"
require "aws-sdk-dynamodb"
require "ldclient-rb/impl/data_store/store"
require "ldclient-rb/impl/broadcaster"
require "ldclient-rb/impl/data_store"
require "ldclient-rb/impl/overrides"
require "ldclient-rb/interfaces/data_system"
require "model_builders"
require "override_test_components"

module LaunchDarkly
  module Impl
    module DataStore
      describe Store do
        let(:logger) { double.as_null_object }
        let(:flag_change_broadcaster) { LaunchDarkly::Impl::Broadcaster.new(Concurrent::SingleThreadExecutor.new, logger) }
        let(:change_set_broadcaster) { LaunchDarkly::Impl::Broadcaster.new(Concurrent::SingleThreadExecutor.new, logger) }
        subject { Store.new(flag_change_broadcaster, change_set_broadcaster, logger) }

        let(:flag_key) { :test_flag }  # Use symbol like TestDataV2 does
        let(:flag_data) do
          {
            key: flag_key.to_s,  # key field in the object should be string
            version: 1,
            on: true,
            variations: [true, false],
            fallthrough: { variation: 0 },
          }
        end

        let(:segment_key) { :test_segment }  # Use symbol like TestDataV2 does
        let(:segment_data) do
          {
            key: segment_key.to_s,  # key field in the object should be string
            version: 1,
            included: ["user1"],
            excluded: [],
            rules: [],
          }
        end

        # Stub feature store for testing persistence
        class StubPersistentStore
          include LaunchDarkly::Interfaces::FeatureStore

          attr_reader :init_called_count, :upsert_calls, :data, :init_errors, :disable_cache_called_count

          def initialize(should_fail: false)
            @data = {
              LaunchDarkly::Impl::DataStore::FEATURES => {},
              LaunchDarkly::Impl::DataStore::SEGMENTS => {},
            }
            @initialized = false
            @init_called_count = 0
            @upsert_calls = []
            @should_fail = should_fail
            @init_errors = []
            @disable_cache_called_count = 0
          end

          def disable_cache
            @disable_cache_called_count += 1
          end

          def init(all_data)
            @init_called_count += 1
            if @should_fail
              error = RuntimeError.new("Simulated persistent store failure")
              @init_errors << error
              raise error
            end
            @data[LaunchDarkly::Impl::DataStore::FEATURES] = (all_data[LaunchDarkly::Impl::DataStore::FEATURES] || {}).dup
            @data[LaunchDarkly::Impl::DataStore::SEGMENTS] = (all_data[LaunchDarkly::Impl::DataStore::SEGMENTS] || {}).dup
            @initialized = true
          end

          def get(kind, key)
            # Store uses symbol keys internally
            item = @data[kind][key.to_sym] || @data[kind][key.to_s]
            item && !item[:deleted] ? item : nil
          end

          def all(kind)
            @data[kind].reject { |_k, v| v[:deleted] }
          end

          def upsert(kind, item)
            @upsert_calls << [kind, item[:key], item[:version]]
            # Use symbol keys consistently
            key = item[:key].is_a?(Symbol) ? item[:key] : item[:key].to_sym
            @data[kind][key] = item
          end

          def delete(kind, key, version)
            @data[kind][key.to_sym] = { key: key, version: version, deleted: true }
          end

          def initialized?
            @initialized
          end

          def stop
            # No-op
          end

          def reset_tracking
            @init_called_count = 0
            @upsert_calls = []
            @init_errors = []
            @disable_cache_called_count = 0
          end
        end

        # Stub feature store that does NOT respond to disable_cache (custom user store).
        class NonDisablingPersistentStore
          include LaunchDarkly::Interfaces::FeatureStore

          attr_reader :init_called_count

          def initialize
            @init_called_count = 0
            @data = {}
          end

          def init(all_data)
            @init_called_count += 1
            @data = all_data
          end

          def get(_kind, _key); nil; end
          def all(kind); @data[kind] || {}; end
          def upsert(_kind, _item); end
          def delete(_kind, _key, _version); end
          def initialized?; @init_called_count > 0; end
          def stop; end
        end

        # Stub feature store whose disable_cache raises -- to verify Store keeps operating.
        class RaisingPersistentStore < StubPersistentStore
          def disable_cache
            super
            raise RuntimeError, "boom"
          end
        end

        describe "#apply" do
          it "applies TRANSFER_FULL changeset with set_basis" do
            change = LaunchDarkly::Interfaces::DataSystem::Change.new(
              action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
              kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
              key: flag_key,
              version: 1,
              object: flag_data
            )

            change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
              intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
              changes: [change],
              selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
            )

            subject.apply(change_set, false)

            expect(subject.initialized?).to be true
            # InMemoryFeatureStoreV2's get method handles both string and symbol keys
            result = subject.get_active_store.get(FEATURES, flag_key)
            expect(result).not_to be_nil
            expect(result.key).to eq(flag_key.to_s)  # key field is string
          end

          it "applies TRANSFER_CHANGES changeset with apply_delta" do
            # First initialize with some data
            initial_change = LaunchDarkly::Interfaces::DataSystem::Change.new(
              action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
              kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
              key: flag_key,
              version: 1,
              object: flag_data
            )

            initial_change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
              intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
              changes: [initial_change],
              selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
            )

            subject.apply(initial_change_set, false)

            # Now apply a delta
            updated_flag_data = flag_data.merge(version: 2, on: false)
            delta_change = LaunchDarkly::Interfaces::DataSystem::Change.new(
              action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
              kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
              key: flag_key,
              version: 2,
              object: updated_flag_data
            )

            delta_change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
              intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_CHANGES,
              changes: [delta_change],
              selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
            )

            subject.apply(delta_change_set, false)

            result = subject.get_active_store.get(FEATURES, flag_key)
            expect(result.version).to eq(2)
            expect(result.on).to be false
          end

          it "handles TRANSFER_NONE as no-op" do
            change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
              intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_NONE,
              changes: [],
              selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
            )

            subject.apply(change_set, false)
            expect(subject.initialized?).to be false
          end

          it "applies DELETE changes" do
            # Initialize with flag
            put_change = LaunchDarkly::Interfaces::DataSystem::Change.new(
              action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
              kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
              key: flag_key,
              version: 1,
              object: flag_data
            )

            init_change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
              intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
              changes: [put_change],
              selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
            )

            subject.apply(init_change_set, false)
            expect(subject.get_active_store.get(FEATURES, flag_key)).not_to be_nil

            # Delete the flag
            delete_change = LaunchDarkly::Interfaces::DataSystem::Change.new(
              action: LaunchDarkly::Interfaces::DataSystem::ChangeType::DELETE,
              kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
              key: flag_key,
              version: 2,
              object: nil
            )

            delete_change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
              intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_CHANGES,
              changes: [delete_change],
              selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
            )

            subject.apply(delete_change_set, false)
            expect(subject.get_active_store.get(FEATURES, flag_key)).to be_nil
          end

          it "broadcasts changeset to listeners" do
            received_changesets = []
            listener = Object.new
            listener.define_singleton_method(:update) do |change_set|
              received_changesets << change_set
            end
            change_set_broadcaster.add_listener(listener)

            change = LaunchDarkly::Interfaces::DataSystem::Change.new(
              action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
              kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
              key: flag_key,
              version: 1,
              object: flag_data
            )

            change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
              intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
              changes: [change],
              selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
            )

            subject.apply(change_set, false)

            # Give broadcaster time to notify
            sleep 0.1

            expect(received_changesets).not_to be_empty
            expect(received_changesets.first.changes.first.key).to eq(flag_key)
          end

          def flag_change_set(intent_code, object)
            change = LaunchDarkly::Interfaces::DataSystem::Change.new(
              action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
              kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
              key: flag_key,
              version: 1,
              object: object
            )
            LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
              intent_code: intent_code,
              changes: [change],
              selector: LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "p:1", version: 1)
            )
          end

          # The in-memory store cannot decode this flag, because rules must be an array.
          let(:undecodable_flag_data) { { key: flag_key.to_s, version: 1, rules: "x" } }

          it "returns true when it applies a full data set" do
            full = LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL
            expect(subject.apply(flag_change_set(full, flag_data), false)).to be true
          end

          it "returns true when it applies a delta" do
            full = LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL
            changes = LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_CHANGES
            subject.apply(flag_change_set(full, flag_data), false)

            expect(subject.apply(flag_change_set(changes, flag_data.merge(version: 2)), false)).to be true
          end

          it "returns true for a changeset with no changes" do
            change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.no_changes
            expect(subject.apply(change_set, false)).to be true
          end

          it "returns false and keeps its state when it cannot decode a full data set" do
            received_changesets = []
            listener = Object.new
            listener.define_singleton_method(:update) { |change_set| received_changesets << change_set }
            change_set_broadcaster.add_listener(listener)
            full = LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL

            expect(subject.apply(flag_change_set(full, undecodable_flag_data), true)).to be false

            sleep 0.1
            expect(received_changesets).to be_empty
            expect(subject.initialized?).to be false
            expect(subject.selector.defined?).to be false
          end

          it "returns false when it cannot decode a delta" do
            full = LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL
            changes = LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_CHANGES
            subject.apply(flag_change_set(full, flag_data), false)

            expect(subject.apply(flag_change_set(changes, undecodable_flag_data), false)).to be false
            expect(subject.get_active_store.get(FEATURES, flag_key).version).to eq(1)
          end

          context "when a persistent store write fails" do
            # Deliver each event on the calling thread, so no expectation has to wait.
            let(:flag_change_broadcaster) { LaunchDarkly::Impl::Broadcaster.new(Concurrent::ImmediateExecutor.new, logger) }
            let(:change_set_broadcaster) { LaunchDarkly::Impl::Broadcaster.new(Concurrent::ImmediateExecutor.new, logger) }
            let(:persistent_store) { StubPersistentStore.new }
            let(:changed_flags) { [] }
            let(:received_changesets) { [] }
            let(:full) { LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL }
            let(:changes) { LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_CHANGES }

            before do
              subject.with_persistence(persistent_store, true, nil)

              flags = changed_flags
              flag_listener = Object.new
              flag_listener.define_singleton_method(:update) { |flag_change| flags << flag_change.key }
              flag_change_broadcaster.add_listener(flag_listener)

              change_sets = received_changesets
              change_set_listener = Object.new
              change_set_listener.define_singleton_method(:update) { |change_set| change_sets << change_set }
              change_set_broadcaster.add_listener(change_set_listener)
            end

            it "applies a full data set and notifies listeners" do
              allow(persistent_store).to receive(:init).and_raise(StandardError, "store is down")

              expect(subject.apply(flag_change_set(full, flag_data), true)).to be true
              expect(subject.get(FEATURES, flag_key).version).to eq(1)
              expect(subject.selector.defined?).to be true
              expect(changed_flags).to eq([flag_key.to_s])
              expect(received_changesets.length).to eq(1)
            end

            it "applies a delta and notifies listeners" do
              subject.apply(flag_change_set(full, flag_data), true)
              changed_flags.clear
              received_changesets.clear
              allow(persistent_store).to receive(:upsert).and_raise(StandardError, "store is down")

              expect(subject.apply(flag_change_set(changes, flag_data.merge(version: 2)), true)).to be true
              expect(subject.get(FEATURES, flag_key).version).to eq(2)
              expect(changed_flags).to eq([flag_key.to_s])
              expect(received_changesets.length).to eq(1)
            end

            it "writes the other items of a delta" do
              subject.apply(flag_change_set(full, flag_data), true)
              allow(persistent_store).to receive(:upsert).and_wrap_original do |original, kind, item|
                raise StandardError, "item is too large" if item[:key] == "large-flag"

                original.call(kind, item)
              end
              flag_puts = ["large-flag", "other-flag"].map do |key|
                LaunchDarkly::Interfaces::DataSystem::Change.new(
                  action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
                  kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
                  key: key.to_sym,
                  version: 1,
                  object: flag_data.merge(key: key)
                )
              end
              change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
                intent_code: changes,
                changes: flag_puts,
                selector: LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "p:2", version: 2)
              )

              expect(subject.apply(change_set, true)).to be true
              expect(persistent_store.data[FEATURES]).to have_key(:"other-flag")
              expect(persistent_store.data[FEATURES]).not_to have_key(:"large-flag")
            end
          end
        end

        describe "flag change notifications" do
          # Collects the flag keys the asynchronous broadcaster delivers.
          class CollectingListener
            def initialize
              @keys = Queue.new
            end

            def update(flag_change)
              @keys << flag_change.key
            end

            # Every key that arrives within the settle time after the first one, sorted.
            def collect(timeout = 2, settle = 0.3)
              keys = []
              first = TestQueues.pop_within(@keys, timeout)
              return keys if first.nil?

              keys << first
              loop do
                key = TestQueues.pop_within(@keys, settle)
                break if key.nil?

                keys << key
              end
              keys.sort
            end
          end

          let(:listener) { CollectingListener.new }
          let(:layer) { LaunchDarkly::Impl::Overrides::Layer.new }

          def flag_hash(key, version, prerequisite: nil, segment: nil)
            data = { key: key, version: version, on: true, fallthrough: { variation: 0 }, offVariation: 0, variations: ["v"] }
            data[:prerequisites] = [{ key: prerequisite, variation: 0 }] if prerequisite
            data[:rules] = [{ id: "r", variation: 0, clauses: [Clauses.match_segment(segment)] }] if segment
            data
          end

          def segment_hash(key, version)
            { key: key, version: version, included: ["user"] }
          end

          # Deliver each change event on the calling thread, so no expectation has to wait.
          let(:flag_change_broadcaster) { LaunchDarkly::Impl::Broadcaster.new(Concurrent::ImmediateExecutor.new, logger) }
          let(:changed_keys) { [] }

          before do
            keys = changed_keys
            listener = Object.new
            listener.define_singleton_method(:update) { |flag_change| keys << flag_change.key }
            flag_change_broadcaster.add_listener(listener)
          end

          # Data sources key each change by symbol, so these helpers do the same.
          def put(kind, item)
            LaunchDarkly::Interfaces::DataSystem::Change.new(
              action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT, kind: kind, key: item[:key].to_sym,
              version: item[:version], object: item
            )
          end

          def flag_put(key, version, prerequisite: nil, segment: nil)
            data = { key: key, version: version, on: true, fallthrough: { variation: 0 }, offVariation: 0, variations: ["v"] }
            data[:prerequisites] = [{ key: prerequisite, variation: 0 }] if prerequisite
            data[:rules] = [{ id: "r", variation: 0, clauses: [{ attribute: "key", op: "segmentMatch", values: [segment] }] }] if segment
            put(LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG, data)
          end

          def segment_put(key, version)
            put(LaunchDarkly::Interfaces::DataSystem::ObjectKind::SEGMENT, { key: key, version: version, included: ["user"] })
          end

          def apply(intent, *changes)
            subject.apply(LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
              intent_code: intent, changes: changes, selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
            ), false)
          end

          def full(*changes)
            apply(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL, *changes)
          end

          def delta(*changes)
            apply(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_CHANGES, *changes)
          end

          # The sorted keys of the flags that the store reports as changed while the block runs.
          def changed_flags
            changed_keys.clear
            yield
            changed_keys.sort
          end

          it "notifies each flag that depends on a prerequisite changed in a delta" do
            full(flag_put("a", 1, prerequisite: "b"), flag_put("b", 1, prerequisite: "c"), flag_put("c", 1), flag_put("e", 1))

            expect(changed_flags { delta(flag_put("c", 2)) }).to eq %w[a b c]
          end

          it "follows a dependency that a delta added" do
            full(flag_put("a", 1, prerequisite: "b"), flag_put("c", 1))
            delta(flag_put("b", 1, prerequisite: "c"))

            expect(changed_flags { delta(flag_put("c", 2)) }).to eq %w[a b c]
          end

          it "notifies each flag that uses a segment changed in a delta" do
            full(flag_put("d", 1, segment: "seg"), segment_put("seg", 1), flag_put("e", 1))

            expect(changed_flags { delta(segment_put("seg", 2)) }).to eq %w[d]
          end

          it "notifies only the flags that a full data set affects" do
            full(flag_put("a", 1, prerequisite: "b"), flag_put("b", 1, prerequisite: "c"), flag_put("c", 1),
              flag_put("d", 1, segment: "seg"), segment_put("seg", 1), flag_put("e", 1))

            # The new data set changes the version of c and removes seg.
            changed = changed_flags do
              full(flag_put("a", 1, prerequisite: "b"), flag_put("b", 1, prerequisite: "c"), flag_put("c", 2),
                flag_put("d", 1, segment: "seg"), flag_put("e", 1))
            end
            expect(changed).to eq %w[a b c d]
          end

          FLAG = LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG
          SEGMENT = LaunchDarkly::Interfaces::DataSystem::ObjectKind::SEGMENT

          before { flag_change_broadcaster.add_listener(listener) }

          it "notifies the flags that depend on a changed item when changes are keyed by symbol" do
            full(put(FLAG, flag_hash("prereq", 1)), put(FLAG, flag_hash("dependent", 1, prerequisite: "prereq")))
            listener.collect

            delta(put(FLAG, flag_hash("prereq", 2)))
            expect(listener.collect).to eq %w[dependent prereq]
          end

          context "with the override layer as external dependencies" do
            before { subject.set_external_dependencies(layer) }

            it "notifies an override flag whose prerequisite changed in a delta" do
              layer.set_all({ override: Flags.from_hash(flag_hash("override", 1, prerequisite: "prereq")) }, {})
              full(put(FLAG, flag_hash("prereq", 1)))
              listener.collect

              delta(put(FLAG, flag_hash("prereq", 2)))
              expect(listener.collect).to eq %w[override prereq]
            end

            it "notifies override flags that depend on items changed by a full data set" do
              layer.set_all({ override: Flags.from_hash(flag_hash("override", 1, segment: "seg")) }, {})
              full(put(SEGMENT, segment_hash("seg", 1)), put(FLAG, flag_hash("unrelated", 1)))
              listener.collect

              full(put(SEGMENT, segment_hash("seg", 2)), put(FLAG, flag_hash("unrelated", 1)))
              # The segment is not a flag, so only the dependent override flag is notified.
              expect(listener.collect).to eq %w[override]
            end

            it "follows a dependency chain that crosses between the store and the layer" do
              # LaunchDarkly flag -> override flag -> LaunchDarkly segment: a segment change must reach
              # the LaunchDarkly flag at the top of the chain.
              layer.set_all({ override: Flags.from_hash(flag_hash("override", 1, segment: "seg")) }, {})
              full(put(SEGMENT, segment_hash("seg", 1)), put(FLAG, flag_hash("ld", 1, prerequisite: "override")))
              listener.collect

              delta(put(SEGMENT, segment_hash("seg", 2)))
              expect(listener.collect).to eq %w[ld override]
            end

            it "follows the layer's current graph after a replacement" do
              layer.set_all({ override: Flags.from_hash(flag_hash("override", 1, prerequisite: "prereq")) }, {})
              full(put(FLAG, flag_hash("prereq", 1)), put(FLAG, flag_hash("top", 1, prerequisite: "prereq")))
              listener.collect

              layer.set_all({}, {})
              delta(put(FLAG, flag_hash("prereq", 2)))
              expect(listener.collect).to eq %w[prereq top]
            end
          end
        end

        describe "#commit" do
          context "without persistent store" do
            it "returns nil and does nothing" do
              change = LaunchDarkly::Interfaces::DataSystem::Change.new(
                action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
                kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
                key: flag_key,
                version: 1,
                object: flag_data
              )

              change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
                intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
                changes: [change],
                selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
              )

              subject.apply(change_set, false)

              error = subject.commit
              expect(error).to be_nil
            end
          end

          context "with writable persistent store" do
            let(:persistent_store) { StubPersistentStore.new }

            before do
              subject.with_persistence(persistent_store, true, nil)
            end

            it "writes in-memory data to persistent store" do
              # Add data to in-memory store
              change = LaunchDarkly::Interfaces::DataSystem::Change.new(
                action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
                kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
                key: flag_key,
                version: 1,
                object: flag_data
              )

              change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
                intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
                changes: [change],
                selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
              )

              subject.apply(change_set, true)  # persist=true
              persistent_store.reset_tracking

              # Commit should write to persistent store
              error = subject.commit
              expect(error).to be_nil
              expect(persistent_store.init_called_count).to eq(1)

              # Verify data in persistent store
              stored_flag = persistent_store.get(FEATURES, flag_key)
              expect(stored_flag).not_to be_nil
              expect(stored_flag[:key]).to eq(flag_key.to_s)  # key field is string
            end

            it "encodes data correctly before writing" do
              flag_with_complex_data = flag_data.merge(
                rules: [{ id: "rule1", variation: 0 }],
                prerequisites: [{ key: "prereq1", variation: 1 }]
              )

              change = LaunchDarkly::Interfaces::DataSystem::Change.new(
                action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
                kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
                key: flag_key,
                version: 1,
                object: flag_with_complex_data
              )

              change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
                intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
                changes: [change],
                selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
              )

              subject.apply(change_set, true)
              persistent_store.reset_tracking

              error = subject.commit
              expect(error).to be_nil

              stored_flag = persistent_store.get(FEATURES, flag_key)
              expect(stored_flag[:key]).to eq(flag_key.to_s)  # key field is string
              expect(stored_flag[:version]).to eq(1)
            end

            it "writes deleted items to persistent store as tombstones with string keys" do
              put_changes = [
                LaunchDarkly::Interfaces::DataSystem::Change.new(
                  action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
                  kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
                  key: flag_key,
                  version: 1,
                  object: flag_data
                ),
                LaunchDarkly::Interfaces::DataSystem::Change.new(
                  action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
                  kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::SEGMENT,
                  key: segment_key,
                  version: 1,
                  object: segment_data
                ),
              ]
              subject.apply(
                LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
                  intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
                  changes: put_changes,
                  selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
                ),
                true
              )

              delete_changes = [
                LaunchDarkly::Interfaces::DataSystem::Change.new(
                  action: LaunchDarkly::Interfaces::DataSystem::ChangeType::DELETE,
                  kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
                  key: flag_key,
                  version: 2,
                  object: nil
                ),
                LaunchDarkly::Interfaces::DataSystem::Change.new(
                  action: LaunchDarkly::Interfaces::DataSystem::ChangeType::DELETE,
                  kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::SEGMENT,
                  key: segment_key,
                  version: 2,
                  object: nil
                ),
              ]
              subject.apply(
                LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
                  intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_CHANGES,
                  changes: delete_changes,
                  selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
                ),
                true
              )

              # Write the memory store back to the persistent store.
              error = subject.commit

              # The persistent store holds a tombstone for each deleted item.
              expect(error).to be_nil
              [[FEATURES, flag_key], [SEGMENTS, segment_key]].each do |kind, key|
                tombstone = persistent_store.data[kind][key]
                expect(tombstone).not_to be_nil
                expect(tombstone[:deleted]).to be true
                expect(tombstone[:version]).to eq(2)
                expect(tombstone[:key]).to eq(key.to_s)
              end
            end

            it "returns exception when persistent store fails" do
              failing_store = StubPersistentStore.new(should_fail: true)
              subject.with_persistence(failing_store, true, nil)

              change = LaunchDarkly::Interfaces::DataSystem::Change.new(
                action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
                kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
                key: flag_key,
                version: 1,
                object: flag_data
              )

              change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
                intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
                changes: [change],
                selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
              )

              subject.apply(change_set, true)

              error = subject.commit
              expect(error).to be_a(RuntimeError)
              expect(error.message).to include("Simulated persistent store failure")
            end
          end

          context "with a DynamoDB store" do
            # The AWS SDK's stubbed client takes the place of DynamoDB. Its own retries are turned off.
            let(:table) { "test-table" }
            let(:client) do
              Aws::DynamoDB::Client.new(
                stub_responses: true,
                region: "us-east-1",
                credentials: Aws::Credentials.new("key", "secret"),
                retry_limit: 0
              )
            end

            # The requests in each batch write, such as "put features:test_flag", and the JSON of
            # each item that a batch writes.
            let(:batch_requests) { [] }
            let(:batch_items) { {} }

            # By the time a stub sees a request, the client has changed each attribute value into its
            # wire form ({ s: "a" }).
            def wire_key(attrs)
              "#{attrs['namespace'][:s]}:#{attrs['key'][:s]}"
            end

            before do
              # The table holds the flag from an earlier write.
              client.stub_responses(:query, lambda { |context|
                namespace = context.params[:key_conditions]["namespace"][:attribute_value_list].first[:s]
                { items: namespace == "features" ? [{ "namespace" => "features", "key" => flag_key.to_s }] : [] }
              })
              client.stub_responses(:batch_write_item, lambda { |context|
                context.params[:request_items][table].each do |request|
                  if request[:put_request]
                    item = request[:put_request][:item]
                    batch_requests << "put #{wire_key(item)}"
                    batch_items[wire_key(item)] = JSON.parse(item["item"][:s], symbolize_names: true)
                  else
                    batch_requests << "delete #{wire_key(request[:delete_request][:key])}"
                  end
                end
                { unprocessed_items: {} }
              })
              client.stub_responses(:put_item, {})

              dynamodb_store = LaunchDarkly::Integrations::DynamoDB.new_feature_store(
                table, existing_client: client, expiration: 0, logger: logger
              )
              status_provider = StatusProviderV2.new(dynamodb_store, LaunchDarkly::Impl::Broadcaster.new(Concurrent::ImmediateExecutor.new, logger))
              wrapper = FeatureStoreClientWrapperV2.new(dynamodb_store, status_provider, logger)
              subject.with_persistence(wrapper, true, status_provider)
            end

            it "writes a deleted flag as a tombstone and does not also delete it" do
              put = LaunchDarkly::Interfaces::DataSystem::Change.new(
                action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
                kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
                key: flag_key,
                version: 1,
                object: flag_data
              )
              subject.apply(
                LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
                  intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
                  changes: [put],
                  selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
                ),
                true
              )
              delete = LaunchDarkly::Interfaces::DataSystem::Change.new(
                action: LaunchDarkly::Interfaces::DataSystem::ChangeType::DELETE,
                kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
                key: flag_key,
                version: 2,
                object: nil
              )
              subject.apply(
                LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
                  intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_CHANGES,
                  changes: [delete],
                  selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
                ),
                true
              )
              batch_requests.clear

              # Write the memory store back, as the outage recovery does.
              expect(subject.commit).to be_nil

              # DynamoDB rejects a batch that puts and deletes the same item.
              expect(batch_requests).to eq(["put features:#{flag_key}"])
              expect(batch_items["features:#{flag_key}"]).to include(key: flag_key.to_s, deleted: true, version: 2)
            end
          end

          context "with read-only persistent store" do
            let(:persistent_store) { StubPersistentStore.new }

            before do
              subject.with_persistence(persistent_store, false, nil)  # writable=false
            end

            it "does not write to read-only store" do
              change = LaunchDarkly::Interfaces::DataSystem::Change.new(
                action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
                kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
                key: flag_key,
                version: 1,
                object: flag_data
              )

              change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
                intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
                changes: [change],
                selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
              )

              subject.apply(change_set, true)  # persist=true
              persistent_store.reset_tracking

              error = subject.commit
              expect(error).to be_nil
              expect(persistent_store.init_called_count).to eq(0)
            end
          end
        end

        describe "persistent store integration" do
          let(:persistent_store) { StubPersistentStore.new }

          context "in READ_WRITE mode" do
            before do
              subject.with_persistence(persistent_store, true, nil)
            end

            it "writes full data sets to persistent store" do
              change = LaunchDarkly::Interfaces::DataSystem::Change.new(
                action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
                kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
                key: flag_key,
                version: 1,
                object: flag_data
              )

              change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
                intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
                changes: [change],
                selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
              )

              subject.apply(change_set, true)

              expect(persistent_store.init_called_count).to be >= 1
              stored_flag = persistent_store.get(FEATURES, flag_key)
              expect(stored_flag).not_to be_nil
            end

            it "writes delta updates to persistent store using upsert" do
              # Initialize
              init_change = LaunchDarkly::Interfaces::DataSystem::Change.new(
                action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
                kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
                key: flag_key,
                version: 1,
                object: flag_data
              )

              init_change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
                intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
                changes: [init_change],
                selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
              )

              subject.apply(init_change_set, true)
              persistent_store.reset_tracking

              # Apply delta
              updated_flag_data = flag_data.merge(version: 2, on: false)
              delta_change = LaunchDarkly::Interfaces::DataSystem::Change.new(
                action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
                kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
                key: flag_key,
                version: 2,
                object: updated_flag_data
              )

              delta_change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
                intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_CHANGES,
                changes: [delta_change],
                selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
              )

              subject.apply(delta_change_set, true)

              expect(persistent_store.upsert_calls).not_to be_empty
              expect(persistent_store.upsert_calls.any? { |call| call[1] == flag_key.to_s }).to be true  # upsert stores string key
            end

            it "writes DELETE operations to persistent store" do
              # Initialize
              init_change = LaunchDarkly::Interfaces::DataSystem::Change.new(
                action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
                kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
                key: flag_key,
                version: 1,
                object: flag_data
              )

              init_change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
                intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
                changes: [init_change],
                selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
              )

              subject.apply(init_change_set, true)
              persistent_store.reset_tracking

              # Delete
              delete_change = LaunchDarkly::Interfaces::DataSystem::Change.new(
                action: LaunchDarkly::Interfaces::DataSystem::ChangeType::DELETE,
                kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
                key: flag_key,
                version: 2,
                object: nil
              )

              delete_change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
                intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_CHANGES,
                changes: [delete_change],
                selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
              )

              subject.apply(delete_change_set, true)

              expect(persistent_store.upsert_calls).not_to be_empty
              # Verify deleted flag was written
              stored_flag = persistent_store.get(FEATURES, flag_key)
              expect(stored_flag).to be_nil  # get returns nil for deleted items
            end
          end

          context "in READ_ONLY mode" do
            before do
              subject.with_persistence(persistent_store, false, nil)
            end

            it "does not write to persistent store on full data set" do
              change = LaunchDarkly::Interfaces::DataSystem::Change.new(
                action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
                kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
                key: flag_key,
                version: 1,
                object: flag_data
              )

              change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
                intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
                changes: [change],
                selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
              )

              subject.apply(change_set, true)

              expect(persistent_store.init_called_count).to eq(0)
            end

            it "does not write to persistent store on delta updates" do
              # Initialize (this won't write due to READ_ONLY)
              init_change = LaunchDarkly::Interfaces::DataSystem::Change.new(
                action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
                kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
                key: flag_key,
                version: 1,
                object: flag_data
              )

              init_change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
                intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
                changes: [init_change],
                selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
              )

              subject.apply(init_change_set, true)

              # Apply delta
              delta_change = LaunchDarkly::Interfaces::DataSystem::Change.new(
                action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
                kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
                key: "new-flag",
                version: 1,
                object: flag_data.merge(key: "new-flag")
              )

              delta_change_set = LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
                intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_CHANGES,
                changes: [delta_change],
                selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
              )

              subject.apply(delta_change_set, true)

              expect(persistent_store.upsert_calls).to be_empty
            end
          end
        end

        describe "FDv2 cache lifecycle" do
          let(:flag_change) do
            LaunchDarkly::Interfaces::DataSystem::Change.new(
              action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
              kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
              key: flag_key,
              version: 1,
              object: flag_data
            )
          end

          let(:full_change_set) do
            LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
              intent_code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
              changes: [flag_change],
              selector: LaunchDarkly::Interfaces::DataSystem::Selector.no_selector
            )
          end

          it "disables the persistent store cache when the memory store receives its first full payload" do
            persistent = StubPersistentStore.new
            subject.with_persistence(persistent, true, nil)

            subject.apply(full_change_set, true)

            expect(persistent.disable_cache_called_count).to eq(1)
          end

          it "disables the cache even when persist is false (read-only persistent store)" do
            persistent = StubPersistentStore.new
            subject.with_persistence(persistent, false, nil)

            subject.apply(full_change_set, false)

            expect(persistent.disable_cache_called_count).to eq(1)
          end

          it "tolerates a persistent store that does not respond to disable_cache" do
            persistent = NonDisablingPersistentStore.new
            subject.with_persistence(persistent, true, nil)

            expect { subject.apply(full_change_set, true) }.not_to raise_error
            expect(persistent.init_called_count).to eq(1)
          end

          it "logs a warning if disable_cache raises but continues operating" do
            persistent = RaisingPersistentStore.new
            subject.with_persistence(persistent, true, nil)
            expect(logger).to receive(:warn)

            expect { subject.apply(full_change_set, true) }.not_to raise_error
            expect(persistent.init_called_count).to eq(1)
            expect(persistent.disable_cache_called_count).to eq(1)
          end

          it "keeps Store#commit working after the cache is disabled" do
            persistent = StubPersistentStore.new
            subject.with_persistence(persistent, true, nil)
            subject.apply(full_change_set, true)

            persistent.reset_tracking
            expect(subject.commit).to be_nil
            expect(persistent.init_called_count).to eq(1)
          end

          it "is called on every full transfer (idempotent under repeated set_basis)" do
            persistent = StubPersistentStore.new
            subject.with_persistence(persistent, true, nil)

            subject.apply(full_change_set, true)
            subject.apply(full_change_set, true)

            expect(persistent.disable_cache_called_count).to eq(2)
          end
        end

        describe "slow persistent store writes" do
          # A persistent store whose writes block until the spec releases them, like a write to a
          # slow or throttled database.
          class BlockingPersistentStore < StubPersistentStore
            attr_reader :write_started, :unreleased_writes

            def initialize
              super
              @unreleased_writes = Concurrent::AtomicFixnum.new(0)
              hold
            end

            # Makes the following writes block until release.
            def hold
              @write_started = Concurrent::Event.new
              @release = Concurrent::Event.new
            end

            def release
              @release.set
            end

            def init(all_data)
              block_write
              super
            end

            def upsert(kind, item)
              block_write
              super
            end

            # Store#apply catches the error that a timeout raises, so the counter records the
            # timeout where the spec can see it.
            private def block_write
              @write_started.set
              return if @release.wait(5)

              @unreleased_writes.increment
              raise "write was never released"
            end
          end

          let(:persistent_store) { BlockingPersistentStore.new }

          before do
            subject.with_persistence(persistent_store, true, nil)
          end

          # Threads that a spec starts. The after hook joins them, so no thread outlives its spec.
          let(:threads) { [] }

          after do
            persistent_store.release
            threads.each { |thread| expect(thread.join(2)).not_to be_nil, "a spec thread did not finish" }
            expect(persistent_store.unreleased_writes.value).to eq(0), "a persistent write timed out before release"
          end

          def start_thread(&block)
            thread = Thread.new(&block)
            threads << thread
            thread
          end

          def change_set(intent_code, version)
            change = LaunchDarkly::Interfaces::DataSystem::Change.new(
              action: LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT,
              kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
              key: flag_key,
              version: version,
              object: flag_data.merge(version: version)
            )
            LaunchDarkly::Interfaces::DataSystem::ChangeSet.new(
              intent_code: intent_code,
              changes: [change],
              selector: LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "p:#{version}", version: version)
            )
          end

          let(:full) { LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL }
          let(:delta) { LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_CHANGES }

          # Reads from another thread, as an evaluation does, and fails if any read waits. Returns
          # the flag version from get and all, the selector version and initialized?.
          def read_without_waiting
            reader = start_thread do
              {
                get: subject.get(FEATURES, flag_key)&.version,
                all: subject.all(FEATURES)[flag_key]&.version,
                selector: subject.selector.version,
                initialized: subject.initialized?,
              }
            end
            expect(reader.join(1)).not_to be_nil, "a read waited for the persistent store write"
            reader.value
          end

          def reads_at(version)
            { get: version, all: version, selector: version, initialized: true }
          end

          # Applies a full data set at version 1, and makes the next persistent write block.
          def apply_initial_data
            persistent_store.release
            expect(subject.apply(change_set(full, 1), true)).to be true
            persistent_store.reset_tracking
            persistent_store.hold
          end

          it "serves a full data set to readers while its persistent write is in progress" do
            writer = start_thread { subject.apply(change_set(full, 1), true) }
            expect(persistent_store.write_started.wait(2)).to be true

            expect(read_without_waiting).to eq(reads_at(1))

            persistent_store.release
            expect(writer.value).to be true
            expect(persistent_store.get(FEATURES, flag_key)[:version]).to eq(1)
          end

          it "serves a delta to readers while its persistent write is in progress" do
            apply_initial_data

            writer = start_thread { subject.apply(change_set(delta, 2), true) }
            expect(persistent_store.write_started.wait(2)).to be true

            expect(read_without_waiting).to eq(reads_at(2))

            persistent_store.release
            expect(writer.value).to be true
            expect(persistent_store.upsert_calls).to eq([[FEATURES, flag_key.to_s, 2]])
          end

          it "serves readers while a recovery commit writes to the persistent store" do
            apply_initial_data

            committer = start_thread { subject.commit }
            expect(persistent_store.write_started.wait(2)).to be true

            expect(read_without_waiting).to eq(reads_at(1))

            persistent_store.release
            expect(committer.value).to be_nil
            expect(persistent_store.init_called_count).to eq(1)
          end

          it "applies a later changeset only after the earlier one's persistent write finishes" do
            first = start_thread { subject.apply(change_set(full, 1), true) }
            expect(persistent_store.write_started.wait(2)).to be true

            second = start_thread { subject.apply(change_set(delta, 2), true) }
            expect(second.join(0.2)).to be_nil
            expect(read_without_waiting).to eq(reads_at(1))

            persistent_store.release
            expect(first.value).to be true
            expect(second.value).to be true
            expect(read_without_waiting).to eq(reads_at(2))
            expect(persistent_store.upsert_calls).to eq([[FEATURES, flag_key.to_s, 2]])
            expect(persistent_store.get(FEATURES, flag_key)[:version]).to eq(2)
          end

          it "publishes the active store and the selector from a full data set together" do
            persistent_store.release
            read_state = subject.instance_variable_get(:@read_state)
            published = []
            allow(read_state).to receive(:update).and_wrap_original do |original, &block|
              original.call(&block).tap { |state| published << state }
            end

            expect(subject.apply(change_set(full, 1), true)).to be true

            # One write replaces both fields, so no reader can see one field from before the full
            # data set and the other field from after it.
            expect(published.length).to eq(1)
            expect(published[0]).to be_frozen
            expect(published[0].active_store).to be(subject.instance_variable_get(:@memory_store))
            expect(published[0].selector.version).to eq(1)
            expect(subject.get_active_store).to be(published[0].active_store)
            expect(subject.selector).to be(published[0].selector)
          end

          it "applies a changeset only after a recovery commit's persistent write finishes" do
            apply_initial_data

            committer = start_thread { subject.commit }
            expect(persistent_store.write_started.wait(2)).to be true

            writer = start_thread { subject.apply(change_set(delta, 2), true) }
            expect(writer.join(0.2)).to be_nil
            expect(read_without_waiting).to eq(reads_at(1))

            persistent_store.release
            expect(committer.value).to be_nil
            expect(writer.value).to be true
            expect(persistent_store.upsert_calls).to eq([[FEATURES, flag_key.to_s, 2]])
            expect(persistent_store.get(FEATURES, flag_key)[:version]).to eq(2)
          end
        end

        describe "#seed" do
          let(:selector) { LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "p:parent:2", version: 2) }
          let(:segment_flag_data) do
            {
              key: "segment_flag", version: 1, on: true, variations: [true, false], fallthrough: { variation: 1 },
              rules: [{ id: "r", variation: 0, clauses: [{ attribute: "", op: "segmentMatch", values: ["seg"] }] }]
            }
          end
          let(:segment) { { key: "seg", version: 1, included: ["a"] } }

          def change_set(intent)
            builder = LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.new
            builder.start(intent)
            yield builder
            builder.finish(selector)
          end

          def full_transfer
            change_set(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL) do |builder|
              builder.add_put(LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG, flag_key, 1, flag_data)
              builder.add_put(LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG, :segment_flag, 1, segment_flag_data)
              builder.add_put(LaunchDarkly::Interfaces::DataSystem::ObjectKind::SEGMENT, :seg, 1, segment)
              builder.add_put(LaunchDarkly::Interfaces::DataSystem::ObjectKind::SEGMENT, :old_seg, 1, { key: "old_seg", version: 1 })
            end
          end

          def new_store
            Store.new(flag_change_broadcaster, change_set_broadcaster, logger)
          end

          it "accepts a snapshot that holds deleted flags and segments" do
            subject.apply(full_transfer, false)
            delta = change_set(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_CHANGES) do |builder|
              builder.add_delete(LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG, flag_key, 2)
              builder.add_delete(LaunchDarkly::Interfaces::DataSystem::ObjectKind::SEGMENT, :old_seg, 2)
            end
            subject.apply(delta, false)

            child = new_store
            expect(child.seed(subject.fork_snapshot)).to be true
            expect(child.get(FEATURES, flag_key.to_s)).to be_nil
            expect(child.get(FEATURES, "segment_flag")).not_to be_nil
            expect(child.selector).to eq(selector)
          end

          it "sends a change event for a flag when a segment it uses changes after the seed" do
            subject.apply(full_transfer, false)
            child = new_store
            child.seed(subject.fork_snapshot)
            listener = CollectingFlagChangeListener.new
            flag_change_broadcaster.add_listener(listener)

            delta = change_set(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_CHANGES) do |builder|
              builder.add_put(LaunchDarkly::Interfaces::DataSystem::ObjectKind::SEGMENT, :seg, 2, segment.merge(version: 2, included: ["b"]))
            end
            child.apply(delta, false)

            expect(listener.collect).to eq(["segment_flag"])
          end

          it "does not change the store when the dependency graph cannot be built" do
            subject.apply(full_transfer, false)
            snapshot = subject.fork_snapshot
            allow(LaunchDarkly::Impl::DependencyTracker).to receive(:compute_dependencies_from).and_raise(StandardError, "boom")

            child = new_store
            expect(child.seed(snapshot)).to be false
            expect(child.initialized?).to be false
            expect(child.selector.defined?).to be false
          end

          it "takes the persist value of the snapshot, so a commit writes the seeded data" do
            subject.apply(full_transfer, true)
            persistent_store = StubPersistentStore.new
            child = new_store
            child.with_persistence(persistent_store, true, nil)
            expect(child.seed(subject.fork_snapshot)).to be true
            expect(persistent_store.init_called_count).to eq(0)

            expect(child.commit).to be_nil
            expect(persistent_store.init_called_count).to eq(1)
          end

          context "with a writable persistent store" do
            let(:persistent_store) { StubPersistentStore.new }

            before do
              subject.with_persistence(persistent_store, true, nil)
            end

            it "gives no snapshot after a full write to the persistent store fails" do
              allow(persistent_store).to receive(:init).and_raise(StandardError, "store is down")
              subject.apply(full_transfer, true)

              expect(subject.selector).to eq(selector)
              expect(subject.fork_snapshot).to be_nil
            end

            it "gives no snapshot after a write of a change to the persistent store fails" do
              subject.apply(full_transfer, true)
              allow(persistent_store).to receive(:upsert).and_raise(StandardError, "store is down")
              delta = change_set(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_CHANGES) do |builder|
                builder.add_put(LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG, flag_key, 2, flag_data.merge(version: 2))
              end
              subject.apply(delta, true)

              expect(subject.fork_snapshot).to be_nil
            end

            it "gives a snapshot again after a commit writes all of the data" do
              allow(persistent_store).to receive(:init).and_raise(StandardError, "store is down")
              subject.apply(full_transfer, true)
              allow(persistent_store).to receive(:init).and_call_original

              expect(subject.commit).to be_nil
              expect(subject.fork_snapshot).not_to be_nil
            end

            it "gives no snapshot after a commit fails to write all of the data" do
              subject.apply(full_transfer, true)
              allow(persistent_store).to receive(:init).and_raise(StandardError, "store is down")

              expect(subject.commit).to be_a(StandardError)
              expect(subject.fork_snapshot).to be_nil
            end

            it "gives a snapshot again after a full transfer writes all of the data" do
              allow(persistent_store).to receive(:init).and_raise(StandardError, "store is down")
              subject.apply(full_transfer, true)
              allow(persistent_store).to receive(:init).and_call_original

              expect(subject.apply(full_transfer, true)).to be true
              expect(subject.fork_snapshot).not_to be_nil
            end
          end
        end
      end
    end
  end
end
