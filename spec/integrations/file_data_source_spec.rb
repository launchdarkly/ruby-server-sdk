# frozen_string_literal: true

require "spec_helper"
require "tempfile"
require "ldclient-rb/impl/integrations/file_data_source"
require "ldclient-rb/integrations/file_data"
require "ldclient-rb/interfaces/data_system"
require "mock_components"

# The "does not allow Ruby objects in YAML" example uses this class and flag.
$created_bad_class = false
class BadClassWeShouldNotInstantiate < Hash
  def []=(key, value)
    $created_bad_class = true
  end
end

module LaunchDarkly
  module Integrations
    RSpec.describe "FileDataSource" do
      let(:logger) { $null_log }

      let(:all_properties_json) { <<-EOF
{
  "flags": {
    "flag1": {
      "key": "flag1",
      "on": true,
      "fallthrough": {
        "variation": 2
      },
      "variations": [ "fall", "off", "on" ]
    }
  },
  "flagValues": {
    "flag2": "value2"
  },
  "segments": {
    "seg1": {
      "key": "seg1",
      "include": ["user1"]
    }
  }
}
EOF
      }

      let(:all_properties_yaml) { <<-EOF
---
flags:
  flag1:
    key: flag1
    "on": true
flagValues:
  flag2: value2
segments:
  seg1:
    key: seg1
    include: ["user1"]
EOF
      }

      let(:flag_only_json) { <<-EOF
{
  "flags": {
    "flag1": {
      "key": "flag1",
      "on": true,
      "fallthrough": {
        "variation": 2
      },
      "variations": [ "fall", "off", "on" ]
    }
  }
}
EOF
      }

      let(:segment_only_json) { <<-EOF
{
  "segments": {
    "seg1": {
      "key": "seg1",
      "include": ["user1"]
    }
  }
}
EOF
      }

      let(:flag_values_only_json) { <<-EOF
{
  "flagValues": {
    "flag2": "value2"
  }
}
EOF
      }

      class MockSelectorStore
        include LaunchDarkly::Interfaces::DataSystem::SelectorStore

        def initialize(selector)
          @selector = selector
        end

        def selector
          @selector
        end
      end

      before do
        @tmp_dir = Dir.mktmpdir
      end

      after do
        FileUtils.rm_rf(@tmp_dir)
      end

      def make_temp_file(content)
        file = Tempfile.new('flags', @tmp_dir)
        IO.write(file, content)
        file
      end

      def no_selector_store
        MockSelectorStore.new(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)
      end

      describe "initializer (fetch)" do
        it "creates valid initializer" do
          file = make_temp_file(all_properties_json)

          source = Impl::Integrations::FileDataSource.new(logger, paths: [file.path])

          begin
            result = source.fetch(no_selector_store)

            expect(result.success?).to eq(true)

            basis = result.value
            expect(basis.persist).to eq(false)
            expect(basis.environment_id).to be_nil
            expect(basis.change_set.intent_code).to eq(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL)

            # Should have 2 flags and 1 segment
            changes = basis.change_set.changes
            expect(changes.length).to eq(3)

            flag_changes = changes.select { |c| c.kind == LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG }
            segment_changes = changes.select { |c| c.kind == LaunchDarkly::Interfaces::DataSystem::ObjectKind::SEGMENT }

            expect(flag_changes.length).to eq(2)
            expect(segment_changes.length).to eq(1)

            # Check selector is no_selector
            expect(basis.change_set.selector).to eq(LaunchDarkly::Interfaces::DataSystem::Selector.no_selector)
          ensure
            source.stop
          end
        end

        it "handles missing file" do
          source = Impl::Integrations::FileDataSource.new(logger, paths: ['no-such-file.json'])

          begin
            result = source.fetch(no_selector_store)

            expect(result.success?).to eq(false)
            expect(result.error).to include("no-such-file.json")
          ensure
            source.stop
          end
        end

        it "handles invalid JSON" do
          file = make_temp_file('{"flagValues":{')

          source = Impl::Integrations::FileDataSource.new(logger, paths: [file.path])

          begin
            result = source.fetch(no_selector_store)

            expect(result.success?).to eq(false)
            expect(result.error).to include("Unable to load flag data")
          ensure
            source.stop
          end
        end

        it "handles duplicate keys" do
          file1 = make_temp_file(flag_only_json)
          file2 = make_temp_file(flag_only_json)

          source = Impl::Integrations::FileDataSource.new(logger, paths: [file1.path, file2.path])

          begin
            result = source.fetch(no_selector_store)

            expect(result.success?).to eq(false)
            expect(result.error).to include("was used more than once")
          ensure
            source.stop
          end
        end

        it "loads multiple files" do
          file1 = make_temp_file(flag_only_json)
          file2 = make_temp_file(segment_only_json)

          source = Impl::Integrations::FileDataSource.new(logger, paths: [file1.path, file2.path])

          begin
            result = source.fetch(no_selector_store)

            expect(result.success?).to eq(true)

            changes = result.value.change_set.changes
            flag_changes = changes.select { |c| c.kind == LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG }
            segment_changes = changes.select { |c| c.kind == LaunchDarkly::Interfaces::DataSystem::ObjectKind::SEGMENT }

            expect(flag_changes.length).to eq(1)
            expect(segment_changes.length).to eq(1)
          ensure
            source.stop
          end
        end

        it "loads YAML" do
          file = make_temp_file(all_properties_yaml)

          source = Impl::Integrations::FileDataSource.new(logger, paths: [file.path])

          begin
            result = source.fetch(no_selector_store)

            expect(result.success?).to eq(true)
            expect(result.value.change_set.changes.length).to eq(3) # 2 flags + 1 segment
          ensure
            source.stop
          end
        end

        it "handles flag values" do
          file = make_temp_file(flag_values_only_json)

          source = Impl::Integrations::FileDataSource.new(logger, paths: [file.path])

          begin
            result = source.fetch(no_selector_store)

            expect(result.success?).to eq(true)

            changes = result.value.change_set.changes
            flag_changes = changes.select { |c| c.kind == LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG }
            expect(flag_changes.length).to eq(1)

            # Check the flag was created with the expected structure
            flag_change = flag_changes[0]
            expect(flag_change.key).to eq(:flag2)
            expect(flag_change.object[:key]).to eq("flag2")
            expect(flag_change.object[:on]).to eq(true)
            expect(flag_change.object[:variations]).to eq(["value2"])
          ensure
            source.stop
          end
        end

        it "loads entries marked as deleted" do
          # Unlike the file override source, the data source does not reject such entries.
          file = make_temp_file('{"flags": {"flag1": {"key": "flag1", "version": 2, "deleted": true}},' \
            ' "segments": {"seg1": {"key": "seg1", "deleted": true}}}')

          source = Impl::Integrations::FileDataSource.new(logger, paths: [file.path])

          begin
            result = source.fetch(no_selector_store)

            expect(result.success?).to eq(true)
            changes = result.value.change_set.changes
            kinds = LaunchDarkly::Interfaces::DataSystem::ObjectKind
            expect(changes.map { |c| [c.kind, c.key, c.object[:deleted]] })
              .to eq([[kinds::FLAG, :flag1, true], [kinds::SEGMENT, :seg1, true]])
          ensure
            source.stop
          end
        end
      end

      describe "synchronizer (sync)" do
        it "creates valid synchronizer" do
          file = make_temp_file(all_properties_json)

          source = Impl::Integrations::FileDataSource.new(
            logger,
            paths: [file.path],
            poll_interval: 0.1
          )

          updates = []

          begin
            sync_thread = Thread.new do
              source.sync(no_selector_store) do |update|
                updates << update
                break if updates.length >= 1
              end
            end

            # Wait for initial update with timeout
            deadline = Time.now + 5
            while updates.empty? && Time.now < deadline
              sleep 0.1
            end

            expect(updates.length).to be >= 1
            expect(updates[0].state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            expect(updates[0].change_set).not_to be_nil
            expect(updates[0].change_set.intent_code).to eq(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL)
            expect(updates[0].change_set.changes.length).to eq(3)
          ensure
            source.stop
            sync_thread&.join(2)
          end
        end

        it "detects file changes" do
          file = make_temp_file(flag_only_json)

          source = Impl::Integrations::FileDataSource.new(
            logger,
            paths: [file.path],
            poll_interval: 0.1
          )

          updates = []
          update_received = Concurrent::Event.new

          begin
            sync_thread = Thread.new do
              source.sync(no_selector_store) do |update|
                updates << update
                update_received.set
                break if updates.length >= 2
              end
            end

            # Wait for initial update
            expect(update_received.wait(5)).to eq(true), "Did not receive initial update"
            expect(updates.length).to eq(1)
            expect(updates[0].state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)

            initial_flags = updates[0].change_set.changes.select { |c| c.kind == LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG }
            expect(initial_flags.length).to eq(1)

            # Modify the file
            update_received.reset
            sleep 0.2 # Ensure filesystem timestamp changes
            IO.write(file, segment_only_json)

            # Wait for the change to be detected
            expect(update_received.wait(5)).to eq(true), "Did not receive update after file change"
            expect(updates.length).to eq(2)
            expect(updates[1].state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)

            segment_changes = updates[1].change_set.changes.select { |c| c.kind == LaunchDarkly::Interfaces::DataSystem::ObjectKind::SEGMENT }
            expect(segment_changes.length).to eq(1)
          ensure
            source.stop
            sync_thread&.join(2)
          end
        end

        def expect_change_during_initial_fetch_detected
          file = make_temp_file(flag_only_json)

          source = Impl::Integrations::FileDataSource.new(
            logger,
            paths: [file.path],
            poll_interval: 0.1
          )

          first_load = true
          allow(source).to receive(:load_all_to_changeset).and_wrap_original do |original|
            result = original.call
            if first_load
              first_load = false
              sleep 1
              IO.write(file, segment_only_json)
            end
            result
          end

          updates = []
          update_received = Concurrent::Event.new

          begin
            sync_thread = Thread.new do
              source.sync(no_selector_store) do |update|
                updates << update
                update_received.set if updates.length >= 2
                break if updates.length >= 2
              end
            end

            expect(update_received.wait(5)).to eq(true), "Did not receive an update for the change made during the initial fetch"
            expect(updates[1].state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)

            segment_changes = updates[1].change_set.changes.select { |c| c.kind == LaunchDarkly::Interfaces::DataSystem::ObjectKind::SEGMENT }
            expect(segment_changes.length).to eq(1)
          ensure
            source.stop
            sync_thread&.join(2)
          end
        end

        it "detects a file change made during the initial fetch" do
          expect_change_during_initial_fetch_detected
        end

        it "detects a file change made during the initial fetch in polling mode" do
          have_listen = Impl::Integrations::FileDataSource.class_variable_get(:@@have_listen)
          Impl::Integrations::FileDataSource.class_variable_set(:@@have_listen, false)
          begin
            expect_change_during_initial_fetch_detected
          ensure
            Impl::Integrations::FileDataSource.class_variable_set(:@@have_listen, have_listen)
          end
        end

        it "does not apply a change queued before the initial fetch after it" do
          file = make_temp_file(flag_only_json)
          source = Impl::Integrations::FileDataSource.new(logger, paths: [file.path])
          allow(source).to receive(:start_listener) do
            source.send(:on_file_change)
            IO.write(file, segment_only_json)
            nil
          end

          updates = []
          first_received = Concurrent::Event.new
          second_received = Concurrent::Event.new
          begin
            sync_thread = Thread.new do
              source.sync(no_selector_store) do |update|
                updates << update
                (updates.length == 1 ? first_received : second_received).set
              end
            end
            expect(first_received.wait(5)).to eq(true)
            expect(second_received.wait(0.5)).to eq(false)
          ensure
            source.stop
            sync_thread&.join(2)
          end

          expect(updates.length).to eq(1)
          kinds = updates[0].change_set.changes.map(&:kind).uniq
          expect(kinds).to eq([LaunchDarkly::Interfaces::DataSystem::ObjectKind::SEGMENT])
        end

        def first_sync_update(source)
          updates = []
          sync_thread = Thread.new do
            source.sync(no_selector_store) do |update|
              updates << update
              break
            end
          end
          expect(sync_thread.join(5)).not_to be_nil, "sync did not return"
          updates[0]
        ensure
          source.stop
          sync_thread&.join(2)
        end

        it "does not watch the working directory when no path exists" do
          expect(Listen).not_to receive(:to) if defined?(Listen)
          source = Impl::Integrations::FileDataSource.new(logger, paths: [File.join(@tmp_dir, "no-such-file")])

          update = first_sync_update(source)

          expect(update.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::OFF)
        end

        it "yields the file data if the file watcher cannot start" do
          file = make_temp_file(all_properties_json)
          source = Impl::Integrations::FileDataSource.new(logger, paths: [file.path])
          allow(source).to receive(:start_listener).and_raise(StandardError, "watch failure")

          update = first_sync_update(source)

          expect(update.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
          expect(update.change_set.changes).not_to be_empty
        end

        it "stops a file watcher that fails part way through its start" do
          file = make_temp_file(all_properties_json)
          source = Impl::Integrations::FileDataSource.new(logger, paths: [file.path])
          listener = nil
          lock_held_at_stop = nil
          allow(Listen).to receive(:to).and_wrap_original do |original, *args, **opts, &block|
            listener = original.call(*args, **opts, &block)
            allow(listener).to receive(:start).and_raise(StandardError, "watch failure")
            allow(listener).to receive(:stop).and_wrap_original do |stop, *stop_args|
              lock_held_at_stop = source.instance_variable_get(:@lock).owned?
              stop.call(*stop_args)
            end
            listener
          end

          update = first_sync_update(source)

          expect(update.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
          expect(listener.stopped?).to eq(true)
          expect(lock_held_at_stop).to eq(false)
        end

        it "stops a file watcher whose start raises an exception that is not a StandardError" do
          file = make_temp_file(all_properties_json)
          source = Impl::Integrations::FileDataSource.new(logger, paths: [file.path])
          error_class = Interrupt
          listener = nil
          allow(Listen).to receive(:to).and_wrap_original do |original, *args, **opts, &block|
            listener = original.call(*args, **opts, &block)
            allow(listener).to receive(:start).and_raise(error_class, "watch failure")
            listener
          end

          begin
            expect { source.sync(no_selector_store) { |_update| break } }.to raise_error(error_class)
            expect(listener.stopped?).to eq(true)
          ensure
            source.stop
          end
        end

        it "stops the file watcher if the source stops while the watcher starts" do
          file = make_temp_file(all_properties_json)
          source = Impl::Integrations::FileDataSource.new(logger, paths: [file.path])
          listener = nil
          allow(source).to receive(:start_listener).and_wrap_original do |original|
            listener = original.call
            source.stop
            listener
          end

          first_sync_update(source)

          expect(listener).not_to be_nil
          expect(source.instance_variable_get(:@listener)).to be_nil
          expect(listener.stopped?).to eq(true)
        end

        it "reports error on invalid file update" do
          file = make_temp_file(flag_only_json)

          source = Impl::Integrations::FileDataSource.new(
            logger,
            paths: [file.path],
            poll_interval: 0.1
          )

          updates = []
          update_received = Concurrent::Event.new

          begin
            sync_thread = Thread.new do
              source.sync(no_selector_store) do |update|
                updates << update
                update_received.set
                break if updates.length >= 2
              end
            end

            # Wait for initial update
            expect(update_received.wait(5)).to eq(true), "Did not receive initial update"
            expect(updates.length).to eq(1)
            expect(updates[0].state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)

            # Make the file invalid
            update_received.reset
            sleep 0.2 # Ensure filesystem timestamp changes
            IO.write(file, '{"invalid json')

            # Wait for the error to be detected
            expect(update_received.wait(5)).to eq(true), "Did not receive update after file became invalid"
            expect(updates.length).to eq(2)
            expect(updates[1].state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
            expect(updates[1].error).not_to be_nil
          ensure
            source.stop
            sync_thread&.join(2)
          end
        end

        it "can be stopped" do
          file = make_temp_file(all_properties_json)

          source = Impl::Integrations::FileDataSource.new(logger, paths: [file.path])

          updates = []

          sync_thread = Thread.new do
            source.sync(no_selector_store) do |update|
              updates << update
            end
          end

          # Give it a moment to process initial data
          sleep 0.3

          # Stop it
          source.stop

          # Thread should complete
          sync_thread.join(2)
          expect(sync_thread.alive?).to eq(false)

          # Should have received at least the initial update
          expect(updates.length).to be >= 1
          expect(updates[0].state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
        end
      end

      describe "fetch after stop" do
        it "returns error" do
          file = make_temp_file(all_properties_json)

          source = Impl::Integrations::FileDataSource.new(logger, paths: [file.path])

          # First fetch should work
          result = source.fetch(no_selector_store)
          expect(result.success?).to eq(true)

          # Stop the source
          source.stop

          # Second fetch should fail
          result = source.fetch(no_selector_store)
          expect(result.success?).to eq(false)
          expect(result.error).to include("closed")
        end
      end

      describe "name property" do
        it "returns correct name" do
          file = make_temp_file(all_properties_json)

          source = Impl::Integrations::FileDataSource.new(logger, paths: [file.path])

          begin
            expect(source.name).to eq("FileData")
          ensure
            source.stop
          end
        end
      end

      describe "accepts single path string" do
        it "works with string instead of array" do
          file = make_temp_file(flag_only_json)

          # Pass a single string instead of a list
          source = Impl::Integrations::FileDataSource.new(logger, paths: file.path)

          begin
            result = source.fetch(no_selector_store)

            expect(result.success?).to eq(true)
            expect(result.value.change_set.changes.length).to eq(1)
          ensure
            source.stop
          end
        end
      end

      describe "public API (data_source)" do
        it "creates builder that works as initializer" do
          file = make_temp_file(all_properties_json)

          builder = FileData.data_source(paths: [file.path])
          config = LaunchDarkly::Config.new(logger: logger)

          source = builder.build('sdk-key', config)

          begin
            result = source.fetch(no_selector_store)

            expect(result.success?).to eq(true)
            expect(result.value.change_set.changes.length).to eq(3)
          ensure
            source.stop
          end
        end

        it "creates builder that works as synchronizer" do
          file = make_temp_file(all_properties_json)

          builder = FileData.data_source(paths: [file.path], poll_interval: 0.1)
          config = LaunchDarkly::Config.new(logger: logger)

          source = builder.build('sdk-key', config)

          updates = []

          begin
            sync_thread = Thread.new do
              source.sync(no_selector_store) do |update|
                updates << update
                break if updates.length >= 1
              end
            end

            deadline = Time.now + 5
            while updates.empty? && Time.now < deadline
              sleep 0.1
            end

            expect(updates.length).to be >= 1
            expect(updates[0].state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
          ensure
            source.stop
            sync_thread&.join(2)
          end
        end
      end

      describe "security" do
        let(:unsafe_yaml) { <<-EOF
--- !ruby/hash:BadClassWeShouldNotInstantiate
foo: bar
EOF
        }

        it "does not allow Ruby objects in YAML" do
          # The file holds a hash of a custom Ruby class. An unsafe YAML load creates the object and calls its
          # []= method, which sets $created_bad_class. A safe load refuses the file.
          $created_bad_class = false
          file = make_temp_file(unsafe_yaml)

          source = Impl::Integrations::FileDataSource.new(logger, paths: [file.path])

          begin
            result = source.fetch(no_selector_store)

            expect(result.success?).to eq(false)
            expect(result.error).to include("Unable to load flag data")
            expect($created_bad_class).to eq(false)
          ensure
            source.stop
          end
        end

        it "does not execute commands via malicious filenames" do
          # The source must treat each path as a literal file name. If a shell runs a command, the marker file exists.
          marker_file = File.join(@tmp_dir, "command_injection_marker")

          malicious_paths = [
            "|touch #{marker_file}",
            ";touch #{marker_file}",
            "$(touch #{marker_file})",
            "`touch #{marker_file}`",
            "& touch #{marker_file}",
            "\ntouch #{marker_file}\n",
          ]

          malicious_paths.each do |malicious_path|
            source = Impl::Integrations::FileDataSource.new(logger, paths: [malicious_path])

            begin
              result = source.fetch(no_selector_store)

              expect(result.success?).to eq(false)
              expect(File.exist?(marker_file)).to eq(false), "Command injection detected with path: #{malicious_path}"
            ensure
              source.stop
            end
          end
        end
      end

      describe "reload without the listen gem" do
        around do |example|
          klass = Impl::Integrations::FileDataSource
          saved = klass.class_variable_get(:@@have_listen)
          klass.class_variable_set(:@@have_listen, false)
          begin
            example.run
          ensure
            klass.class_variable_set(:@@have_listen, saved)
          end
        end

        it "detects file changes with the polling watcher" do
          poller_started = Queue.new
          expect(Impl::Integrations::FileDataSourcePoller).to receive(:new).and_wrap_original do |original, *args|
            original.call(*args).tap { poller_started << true }
          end
          file = make_temp_file(flag_only_json)

          source = Impl::Integrations::FileDataSource.new(logger, paths: [file.path], poll_interval: 0.1)
          updates = Queue.new

          begin
            sync_thread = Thread.new do
              source.sync(no_selector_store) { |update| updates << update }
            end

            initial = updates.pop(timeout: 5)
            expect(initial).not_to be_nil, "Did not receive initial update"
            expect(initial.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)

            # The poller reads the first modification times when it starts. Change the file after that.
            expect(poller_started.pop(timeout: 5)).to be true

            # The poller compares modification times. Set a new time so that the change is visible.
            IO.write(file, segment_only_json)
            File.utime(Time.now + 5, Time.now + 5, file.path)

            changed = updates.pop(timeout: 5)
            expect(changed).not_to be_nil, "Did not receive update after file change"
            expect(changed.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            kinds = changed.change_set.changes.map(&:kind)
            expect(kinds).to eq([LaunchDarkly::Interfaces::DataSystem::ObjectKind::SEGMENT])
          ensure
            source.stop
            sync_thread&.join(2)
          end
        end
      end

      describe "initial failure in sync" do
        def first_sync_update(source)
          updates = Queue.new
          sync_thread = Thread.new do
            source.sync(no_selector_store) { |update| updates << update }
          end
          update = updates.pop(timeout: 5)
          expect(sync_thread.join(2)).not_to be_nil, "sync did not return after the initial failure"
          expect(updates.empty?).to eq(true)
          update
        end

        it "reports OFF for a missing file" do
          source = Impl::Integrations::FileDataSource.new(logger, paths: ['no-such-file.json'])

          begin
            update = first_sync_update(source)

            expect(update.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::OFF)
            expect(update.change_set).to be_nil
            expect(update.error.kind).to eq(LaunchDarkly::Interfaces::DataSource::ErrorInfo::INVALID_DATA)
            expect(update.error.message).to include("no-such-file.json")
          ensure
            source.stop
          end
        end

        it "reports OFF for a malformed file" do
          file = make_temp_file('{"flagValues":{')
          source = Impl::Integrations::FileDataSource.new(logger, paths: [file.path])

          begin
            update = first_sync_update(source)

            expect(update.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::OFF)
            expect(update.change_set).to be_nil
            expect(update.error.kind).to eq(LaunchDarkly::Interfaces::DataSource::ErrorInfo::INVALID_DATA)
            expect(update.error.message).to include("Unable to load flag data")
          ensure
            source.stop
          end
        end
      end

      describe "flagValues" do
        it "produces a full flag" do
          file = make_temp_file(flag_values_only_json)

          source = Impl::Integrations::FileDataSource.new(logger, paths: [file.path])

          begin
            result = source.fetch(no_selector_store)

            expect(result.success?).to eq(true)
            change = result.value.change_set.changes[0]
            expect(change.version).to eq(1)
            expect(change.object).to eq({
              key: "flag2",
              on: true,
              version: 1,
              fallthrough: { variation: 0 },
              variations: ["value2"],
            })
            expect(change.object).not_to have_key(:offVariation)
          ensure
            source.stop
          end
        end
      end

      describe "through LDClient" do
        let(:user) { LaunchDarkly::LDContext.create({ key: "user", kind: "user" }) }

        it "evaluates flags from a synchronizer" do
          file = make_temp_file(all_properties_json)
          data_system = LaunchDarkly::DataSystem.custom
            .synchronizers([FileData.data_source(paths: [file.path])])
            .build

          with_client(test_config(data_system: data_system)) do |client|
            expect(client.initialized?).to eq(true)
            expect(client.variation("flag1", user, "default")).to eq("on")
            expect(client.variation("flag2", user, "default")).to eq("value2")
          end
        end

        it "evaluates flags from an initializer" do
          file = make_temp_file(all_properties_json)
          data_system = LaunchDarkly::DataSystem.custom
            .initializers([FileData.data_source(paths: [file.path])])
            .build

          with_client(test_config(data_system: data_system)) do |client|
            expect(client.initialized?).to eq(true)
            expect(client.variation("flag1", user, "default")).to eq("on")
            expect(client.variation("flag2", user, "default")).to eq("value2")
          end
        end
      end
    end
  end
end
