require "spec_helper"
require "capturing_logger"
require "tempfile"
require "ldclient-rb/integrations/file_data"

#
# These specs pin behaviors of the existing file data sources that their other specs do not
# assert. The file-based override source shares the document format but not the implementation,
# and these sources must keep behaving as they always have.
#
module LaunchDarkly
  module Integrations
    describe "file data source behavior" do
      let(:logger) { CapturingLogger.new }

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

      # Moves a file's modification time into the past. The pollers compare modification times,
      # so a write that follows at once registers as a change even where the file system records
      # the time in whole seconds.
      def backdate(file)
        past = Time.now - 10
        File.utime(past, past, file.path)
      end

      def wait_for(timeout = 5)
        deadline = Time.now + timeout
        until yield
          return false if Time.now > deadline
          sleep 0.05
        end
        true
      end

      # Returns the next item from the queue, or nil when none arrives within the timeout.
      # Queue#pop accepts a timeout only from Ruby 3.2 on, and the gem supports earlier runtimes.
      def pop_with_timeout(queue, timeout)
        wait_for(timeout) { !queue.empty? } ? queue.pop : nil
      end

      def flag_json(key, version: nil)
        data = { key: key, on: true, fallthrough: { variation: 0 }, variations: ["a"] }
        data[:version] = version unless version.nil?
        data
      end

      describe Impl::Integrations::FileDataSource do
        def no_selector_store
          store = Object.new
          store.define_singleton_method(:selector) { Interfaces::DataSystem::Selector.no_selector }
          store
        end

        def fetch_changes(paths)
          source = Impl::Integrations::FileDataSource.new(logger, paths: paths)
          begin
            result = source.fetch(no_selector_store)
            expect(result.success?).to be true
            result.value.change_set.changes
          ensure
            source.stop
          end
        end

        def listen_enabled?
          Impl::Integrations::FileDataSource.class_variable_get(:@@have_listen)
        end

        def without_listen
          klass = Impl::Integrations::FileDataSource
          had_listen = listen_enabled?
          klass.class_variable_set(:@@have_listen, false)
          begin
            yield
          ensure
            klass.class_variable_set(:@@have_listen, had_listen)
          end
        end

        def poller_threads
          Thread.list.select { |t| t.name == "LD/FileDataSource" }
        end

        def with_sync(paths, poll_interval: 0.1)
          source = Impl::Integrations::FileDataSource.new(logger, paths: paths, poll_interval: poll_interval)
          updates = Queue.new
          pollers_before = poller_threads
          thread = Thread.new { source.sync(no_selector_store) { |update| updates << update } }
          begin
            initial = pop_with_timeout(updates, 5)
            expect(initial).not_to be_nil
            expect(initial.state).to eq Interfaces::DataSource::Status::VALID
            # The source starts change detection after it yields the initial data. A polling
            # source has recorded the files' modification times once its poller thread exists,
            # so a change made after that is one the poller can see.
            expect(wait_for { (poller_threads - pollers_before).any? }).to be true unless listen_enabled?
            yield updates
          ensure
            source.stop
            thread.join(2)
          end
        end

        it "defaults a missing version to 1 and keeps a given version" do
          file = make_temp_file({ flags: { flag1: flag_json("flag1"), flag2: flag_json("flag2", version: 7) },
                                  flagValues: { value1: "x" }, segments: { seg1: { key: "seg1" } } }.to_json)

          versions = fetch_changes([file.path]).to_h { |change| [change.key, change.version] }

          expect(versions).to eq({ flag1: 1, flag2: 7, value1: 1, seg1: 1 })
        end

        it "expands a flag value into a flag that is on and serves the value through its fallthrough" do
          file = make_temp_file({ flagValues: { value1: "x" } }.to_json)

          change = fetch_changes([file.path]).detect { |c| c.key == :value1 }
          expect(change.object[:on]).to be true
          expect(change.object[:fallthrough]).to eq({ variation: 0 })
          expect(change.object).not_to have_key(:offVariation)
          expect(change.object[:variations]).to eq ["x"]
        end

        it "stores an item under its own key member rather than the key it appears under" do
          file = make_temp_file({ flags: { "map-key": flag_json("own-key") } }.to_json)

          expect(fetch_changes([file.path]).map(&:key)).to eq [:"own-key"]
        end

        it "reports a failed load with the file path" do
          file = make_temp_file('{"flagValues"')
          source = Impl::Integrations::FileDataSource.new(logger, paths: [file.path])
          begin
            result = source.fetch(no_selector_store)

            expect(result.success?).to be false
            expect(result.error).to start_with("Unable to load flag data from \"#{file.path}\": ")
            expect(logger.output).to match(/ERROR -- : \[LDClient\] Unable to load flag data from "#{Regexp.escape(file.path)}": /)
          ensure
            source.stop
          end
        end

        it "reports a duplicate key with the section name" do
          file1 = make_temp_file({ flags: { flag1: flag_json("flag1") } }.to_json)
          file2 = make_temp_file({ flagValues: { flag1: "x" } }.to_json)
          source = Impl::Integrations::FileDataSource.new(logger, paths: [file1.path, file2.path])
          begin
            result = source.fetch(no_selector_store)

            expect(result.success?).to be false
            expect(result.error).to include('In flags, key "flag1" was used more than once')
          ensure
            source.stop
          end
        end

        it "uses the listen gem for change detection when it is available" do
          skip "the listen gem is not installed" unless defined?(Listen)

          file = make_temp_file({ flagValues: { value1: "x" } }.to_json)
          listened = Queue.new
          allow(Listen).to receive(:to).and_wrap_original do |original, *args, **options, &block|
            listened << true
            original.call(*args, **options, &block)
          end

          with_sync([file.path]) do |_updates|
            # The source starts the listener after it yields the initial data.
            expect(pop_with_timeout(listened, 5)).to be true
          end
        end

        it "compares only the modification time when polling" do
          without_listen do
            file = make_temp_file({ flagValues: { value1: "x" } }.to_json)

            with_sync([file.path]) do |updates|
              mtime = File.mtime(file.path)
              IO.write(file, { flagValues: { value1: "a much longer value than before" } }.to_json)
              File.utime(mtime, mtime, file.path)

              expect(pop_with_timeout(updates, 0.6)).to be_nil
            end
          end
        end

        it "does not react to a deleted file when polling" do
          without_listen do
            file = make_temp_file({ flagValues: { value1: "x" } }.to_json)

            with_sync([file.path]) do |updates|
              file.close
              File.delete(file.path)

              expect(pop_with_timeout(updates, 0.6)).to be_nil
            end
          end
        end

        it "reloads once per change when polling" do
          without_listen do
            file = make_temp_file({ flagValues: { value1: "x" } }.to_json)
            backdate(file)

            with_sync([file.path]) do |updates|
              IO.write(file, { flagValues: { value1: "y" } }.to_json)

              update = pop_with_timeout(updates, 5)
              expect(update).not_to be_nil
              expect(update.state).to eq Interfaces::DataSource::Status::VALID
              expect(pop_with_timeout(updates, 0.6)).to be_nil
            end
          end
        end
      end
    end
  end
end
