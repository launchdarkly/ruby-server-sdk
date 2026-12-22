require "spec_helper"
require "tempfile"

# see does not allow Ruby objects in YAML" for the purpose of the following two things
$created_bad_class = false
class BadClassWeShouldNotInstantiate < Hash
  def []=(key, value)
    $created_bad_class = true
  end
end

module LaunchDarkly
  module Integrations
    describe FileData do
      let(:full_flag_1_key) { "flag1" }
      let(:full_flag_1_value) { "on" }
      let(:flag_value_1_key) { "flag2" }
      let(:flag_value_1) { "value2" }
      let(:all_flag_keys) { [ full_flag_1_key.to_sym, flag_value_1_key.to_sym ] }
      let(:full_segment_1_key) { "seg1" }
      let(:all_segment_keys) { [ full_segment_1_key.to_sym ] }

      let(:invalid_json) { "My invalid JSON" }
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

      let(:unsafe_yaml) { <<-EOF
--- !ruby/hash:BadClassWeShouldNotInstantiate
foo: bar
EOF
      }

      let(:bad_file_path) { "no-such-file" }

      before do
        @config = LaunchDarkly::Config.new(logger: $null_log)
        @store = @config.feature_store

        @executor = SynchronousExecutor.new
        @status_broadcaster = LaunchDarkly::Impl::Broadcaster.new(@executor, $null_log)
        @flag_change_broadcaster = LaunchDarkly::Impl::Broadcaster.new(@executor, $null_log)
        @config.data_source_update_sink = LaunchDarkly::Impl::DataSource::UpdateSink.new(@store, @status_broadcaster, @flag_change_broadcaster)

        @tmp_dir = Dir.mktmpdir
      end

      after do
        FileUtils.rm_rf(@tmp_dir)
      end

      def make_temp_file(content)
        # Note that we don't create our files in the default temp file directory, but rather in an empty directory
        # that we made. That's because (depending on the platform) the temp file directory may contain huge numbers
        # of files, which can make the file watcher perform poorly enough to break the tests.
        file = Tempfile.new('flags', @tmp_dir)
        IO.write(file, content)
        file
      end

      def with_data_source(options, initialize_to_valid = false)
        factory = FileData.data_source(options)

        if initialize_to_valid
          # If the update sink receives an interrupted signal when the state is
          # still initializing, it will continue staying in the initializing phase.
          # Therefore, we set the state to valid before this test so we can
          # determine if the interrupted signal is actually generated.
          @config.data_source_update_sink.update_status(LaunchDarkly::Interfaces::DataSource::Status::VALID, nil)
        end

        ds = factory.call('', @config)

        begin
          yield ds
        ensure
          ds.stop
        end
      end

      it "doesn't load flags prior to start" do
        file = make_temp_file('{"flagValues":{"key":"value"}}')
        with_data_source({ paths: [ file.path ] }) do |_|
          expect(@store.initialized?).to eq(false)
          expect(@store.all(LaunchDarkly::Impl::DataStore::FEATURES)).to eq({})
          expect(@store.all(LaunchDarkly::Impl::DataStore::SEGMENTS)).to eq({})
        end
      end

      it "loads flags on start - from JSON" do
        file = make_temp_file(all_properties_json)
        with_data_source({ paths: [ file.path ] }) do |ds|
          listener = ListenerSpy.new
          @status_broadcaster.add_listener(listener)

          ds.start
          expect(@store.initialized?).to eq(true)
          expect(@store.all(LaunchDarkly::Impl::DataStore::FEATURES).keys).to eq(all_flag_keys)
          expect(@store.all(LaunchDarkly::Impl::DataStore::SEGMENTS).keys).to eq(all_segment_keys)

          expect(listener.statuses.count).to eq(1)
          expect(listener.statuses[0].state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
        end
      end

      it "loads flags on start - from YAML" do
        file = make_temp_file(all_properties_yaml)
        with_data_source({ paths: [ file.path ] }) do |ds|
          ds.start
          expect(@store.initialized?).to eq(true)
          expect(@store.all(LaunchDarkly::Impl::DataStore::FEATURES).keys).to eq(all_flag_keys)
          expect(@store.all(LaunchDarkly::Impl::DataStore::SEGMENTS).keys).to eq(all_segment_keys)
        end
      end

      it "does not allow Ruby objects in YAML" do
        # This tests for the vulnerability described here: https://trailofbits.github.io/rubysec/yaml/index.html
        # The file we're loading contains a hash with a custom Ruby class, BadClassWeShouldNotInstantiate (see top
        # of file). If we're not loading in safe mode, it will create an instance of that class and call its []=
        # method, which we've defined to set $created_bad_class to true. In safe mode, it refuses to parse this file.
        file = make_temp_file(unsafe_yaml)
        with_data_source({ paths: [file.path ] }) do |ds|
          event = ds.start
          expect(event.set?).to eq(true)
          expect(ds.initialized?).to eq(false)
          expect($created_bad_class).to eq(false)
        end
      end

      it "does not execute commands via malicious filenames" do
        # This tests that filenames containing shell metacharacters are treated as literal paths
        # and do not result in command execution. The file reading should use safe methods
        # that don't pass paths through a shell.
        marker_file = File.join(@tmp_dir, "command_injection_marker")

        # Various command injection attempts - if any command executed, it would create the marker file
        malicious_paths = [
          "|touch #{marker_file}",
          ";touch #{marker_file}",
          "$(touch #{marker_file})",
          "`touch #{marker_file}`",
          "& touch #{marker_file}",
          "\ntouch #{marker_file}\n",
        ]

        malicious_paths.each do |malicious_path|
          with_data_source({ paths: [malicious_path] }) do |ds|
            event = ds.start
            expect(event.set?).to eq(true)
            # Should fail to initialize because the file doesn't exist (treated as literal path)
            expect(ds.initialized?).to eq(false)
            # Most importantly: no command should have been executed
            expect(File.exist?(marker_file)).to eq(false), "Command injection detected with path: #{malicious_path}"
          end
        end
      end

      it "sets start event and initialized on successful load" do
        file = make_temp_file(all_properties_json)
        with_data_source({ paths: [ file.path ] }) do |ds|
          event = ds.start
          expect(event.set?).to eq(true)
          expect(ds.initialized?).to eq(true)
        end
      end

      it "sets start event and does not set initialized on unsuccessful load" do
        with_data_source({ paths: [ bad_file_path ] }) do |ds|
          event = ds.start
          expect(event.set?).to eq(true)
          expect(ds.initialized?).to eq(false)
        end
      end

      it "can load multiple files" do
        file1 = make_temp_file(flag_only_json)
        file2 = make_temp_file(segment_only_json)
        with_data_source({ paths: [ file1.path, file2.path ] }) do |ds|
          ds.start
          expect(@store.initialized?).to eq(true)
          expect(@store.all(LaunchDarkly::Impl::DataStore::FEATURES).keys).to eq([ full_flag_1_key.to_sym ])
          expect(@store.all(LaunchDarkly::Impl::DataStore::SEGMENTS).keys).to eq([ full_segment_1_key.to_sym ])
        end
      end

      it "file loading failure results in interrupted status" do
        file1 = make_temp_file(flag_only_json)
        file2 = make_temp_file(invalid_json)
        with_data_source({ paths: [ file1.path, file2.path ] }, true) do |ds|
          listener = ListenerSpy.new
          @status_broadcaster.add_listener(listener)

          ds.start
          expect(@store.initialized?).to eq(false)
          expect(listener.statuses.count).to eq(1)
          expect(listener.statuses[0].state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
        end
      end

      it "does not allow duplicate keys" do
        file1 = make_temp_file(flag_only_json)
        file2 = make_temp_file(flag_only_json)
        with_data_source({ paths: [ file1.path, file2.path ] }) do |ds|
          ds.start
          expect(@store.initialized?).to eq(false)
          expect(@store.all(LaunchDarkly::Impl::DataStore::FEATURES).keys).to eq([])
        end
      end

      it "loads entries marked as deleted into the data store" do
        # Unlike the file override source, the data source does not reject such entries. With no
        # update sink, it writes to the data store directly, which holds them as deleted items.
        file = make_temp_file('{"flags": {"flag1": {"key": "flag1", "deleted": true}, ' \
          '"flag2": {"key": "flag2", "on": false, "variations": ["x"]}}}')
        config = LaunchDarkly::Config.new(logger: $null_log)
        ds = FileData.data_source({ paths: [ file.path ] }).call('', config)
        begin
          ds.start
          expect(ds.initialized?).to eq(true)
          expect(config.feature_store.get(LaunchDarkly::Impl::DataStore::FEATURES, "flag1")).to be_nil
          expect(config.feature_store.get(LaunchDarkly::Impl::DataStore::FEATURES, "flag2")).not_to be_nil
        ensure
          ds.stop
        end
      end

      it "does not reload modified file if auto-update is off" do
        file = make_temp_file(flag_only_json)

        with_data_source({ paths: [ file.path ] }) do |ds|
          event = ds.start
          expect(event.set?).to eq(true)
          expect(@store.all(LaunchDarkly::Impl::DataStore::SEGMENTS).keys).to eq([])

          IO.write(file, all_properties_json)
          sleep(0.5)
          expect(@store.all(LaunchDarkly::Impl::DataStore::SEGMENTS).keys).to eq([])
        end
      end

      def test_auto_reload(options)
        file = make_temp_file(flag_only_json)
        options[:paths] = [ file.path ]

        with_data_source(options) do |ds|
          event = ds.start
          expect(event.set?).to eq(true)
          expect(@store.all(LaunchDarkly::Impl::DataStore::SEGMENTS).keys).to eq([])

          sleep(1)
          IO.write(file, all_properties_json)

          max_time = 10
          ok = wait_for_condition(10) { @store.all(LaunchDarkly::Impl::DataStore::SEGMENTS).keys == all_segment_keys }
          expect(ok).to eq(true), "Waited #{max_time}s after modifying file and it did not reload"
        end
      end

      it "reloads modified file if auto-update is on" do
        test_auto_reload({ auto_update: true })
      end

      it "reloads modified file in polling mode" do
        test_auto_reload({ auto_update: true, force_polling: true, poll_interval: 0.1 })
      end

      it "does not repeatedly reload a modified file in polling mode" do
        file = make_temp_file(flag_only_json)
        options = { paths: [ file.path ], auto_update: true, force_polling: true, poll_interval: 0.1 }
        sink = @config.data_source_update_sink
        init_count = Concurrent::AtomicFixnum.new(0)
        allow(sink).to receive(:init).and_wrap_original do |original, data|
          init_count.increment
          original.call(data)
        end

        with_data_source(options) do |ds|
          event = ds.start
          expect(event.set?).to eq(true)
          expect(init_count.value).to eq(1)

          sleep(1)
          IO.write(file, all_properties_json)

          ok = wait_for_condition(10) { @store.all(LaunchDarkly::Impl::DataStore::SEGMENTS).keys == all_segment_keys }
          expect(ok).to eq(true), "Waited 10s after modifying file and it did not reload"

          sleep(0.5)
          expect(init_count.value).to eq(2)
        end
      end

      def test_reload_of_change_during_first_load(options)
        file = make_temp_file(flag_only_json)
        options[:paths] = [ file.path ]

        with_data_source(options) do |ds|
          first_load = true
          allow(ds).to receive(:load_all_locked).and_wrap_original do |original|
            original.call
            if first_load
              first_load = false
              sleep(1)
              IO.write(file, all_properties_json)
            end
          end

          ds.start

          max_time = 10
          ok = wait_for_condition(max_time) { @store.all(LaunchDarkly::Impl::DataStore::SEGMENTS).keys == all_segment_keys }
          expect(ok).to eq(true), "Waited #{max_time}s after modifying file during the first load and it did not reload"
        end
      end

      it "reloads a file modified during the first load if auto-update is on" do
        test_reload_of_change_during_first_load({ auto_update: true })
      end

      it "reloads a file modified during the first load in polling mode" do
        test_reload_of_change_during_first_load({ auto_update: true, force_polling: true, poll_interval: 0.1 })
      end

      def test_reload_of_change_before_first_store_update(options)
        file = make_temp_file(flag_only_json)
        options[:paths] = [ file.path ]
        sink = @config.data_source_update_sink

        with_data_source(options) do |ds|
          first_init = true
          allow(sink).to receive(:init).and_wrap_original do |original, data|
            if first_init
              first_init = false
              sleep(1)
              IO.write(file, all_properties_json)
              sleep(1.5)
            end
            original.call(data)
          end

          ds.start

          max_time = 10
          ok = wait_for_condition(max_time) { @store.all(LaunchDarkly::Impl::DataStore::SEGMENTS).keys == all_segment_keys }
          expect(ok).to eq(true), "Waited #{max_time}s and the older first load replaced the newer data"
        end
      end

      it "keeps a change made before the first load updates the store if auto-update is on" do
        test_reload_of_change_before_first_store_update({ auto_update: true, poll_interval: 0.1 })
      end

      it "keeps a change made before the first load updates the store in polling mode" do
        test_reload_of_change_before_first_store_update({ auto_update: true, force_polling: true, poll_interval: 0.1 })
      end

      def test_stop_watching_if_first_load_raises(options, error_class = StandardError)
        file = make_temp_file(flag_only_json)
        sink = @config.data_source_update_sink
        allow(sink).to receive(:init).and_raise(error_class, "store failure")
        ds = FileData.data_source(options.merge(paths: [ file.path ], auto_update: true)).call('', @config)
        listener = nil
        allow(ds).to receive(:start_listener).and_wrap_original do |original|
          listener = original.call
        end

        expect { ds.start }.to raise_error(error_class, "store failure")
        yield listener
        expect { ds.stop }.not_to raise_error
      end

      it "stops watching if the first load raises" do
        test_stop_watching_if_first_load_raises({}) do |listener|
          expect(listener.stopped?).to eq(true)
        end
      end

      it "stops watching if the first load raises an exception that is not a StandardError" do
        test_stop_watching_if_first_load_raises({}, Interrupt) do |listener|
          expect(listener.stopped?).to eq(true)
        end
      end

      it "stops polling if the first load raises" do
        test_stop_watching_if_first_load_raises({ force_polling: true, poll_interval: 0.1 }) do |listener|
          expect(listener.instance_variable_get(:@thread).join(2)).not_to be_nil
        end
      end

      it "loads the files if the file watcher cannot start" do
        file = make_temp_file(all_properties_json)

        with_data_source({ paths: [ file.path ], auto_update: true }) do |ds|
          allow(ds).to receive(:start_listener).and_raise(StandardError, "watch failure")
          expect { ds.start }.not_to raise_error
          expect(@store.initialized?).to eq(true)
          expect(@store.all(LaunchDarkly::Impl::DataStore::SEGMENTS).keys).to eq(all_segment_keys)
        end
      end

      it "reports a missing file instead of raising if auto-update is on" do
        with_data_source({ paths: [ bad_file_path ], auto_update: true }) do |ds|
          expect { ds.start }.not_to raise_error
          expect(@store.initialized?).to eq(false)
        end
      end

      it "evaluates simplified flag with client as expected" do
        file = make_temp_file(all_properties_json)
        factory = FileData.data_source({ paths: file.path })
        config = LaunchDarkly::Config.new(send_events: false, data_source: factory)
        client = LaunchDarkly::LDClient.new('sdkKey', config)

        begin
          value = client.variation(flag_value_1_key, { key: 'user', kind: 'user' }, '')
          expect(value).to eq(flag_value_1)
        ensure
          client.close
        end
      end

      it "evaluates full flag with client as expected" do
        file = make_temp_file(all_properties_json)
        factory = FileData.data_source({ paths: file.path })
        config = LaunchDarkly::Config.new(send_events: false, data_source: factory)
        client = LaunchDarkly::LDClient.new('sdkKey', config)

        begin
          value = client.variation(full_flag_1_key, { key: 'user', kind: 'user' }, '')
          expect(value).to eq(full_flag_1_value)
        ensure
          client.close
        end
      end

      def wait_for_condition(max_time)
        deadline = Time.now + max_time
        while Time.now < deadline
          return true if yield
          sleep(0.1)
        end
        false
      end
    end
  end
end
