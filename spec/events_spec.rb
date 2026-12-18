require "ldclient-rb/impl/event_types"

require "events_test_util"
require "http_util"
require "spec_helper"
require "time"

module LaunchDarkly
  describe EventProcessor do
    subject { EventProcessor }

    let(:starting_timestamp) { 1000 }
    let(:default_config_opts) { { diagnostic_opt_out: true, logger: $null_log } }
    let(:default_config) { Config.new(default_config_opts) }
    let(:omit_anonymous_contexts_config) { Config.new(default_config_opts.merge(omit_anonymous_contexts: true))}
    let(:context) { LDContext.create({ kind: "user", key: "userkey", name: "Red" }) }
    let(:anon_context) { LDContext.create({ kind: "org", key: "orgkey", name: "Organization", anonymous: true }) }

    describe "identify events" do
      it "can be queued" do
        with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
          ep.record_identify_event(context)

          output = flush_and_get_events(ep, sender)
          expect(output).to contain_exactly(eq(identify_event(default_config, context)))
        end
      end

      it "does queue if anonymous" do
        with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
          ep.record_identify_event(anon_context)

          output = flush_and_get_events(ep, sender)
          expect(output).to contain_exactly(eq(identify_event(default_config, anon_context)))
        end
      end

      it "does not queue if anonymous and omit_anonymous_contexts" do
        with_processor_and_sender(omit_anonymous_contexts_config, starting_timestamp) do |ep, sender|
          ep.record_identify_event(anon_context)

          output = flush_and_get_events(ep, sender)
          expect(output).to be_nil
        end
      end

      it "strips anonymous contexts from multi kind contexts if omit_anonymous_contexts" do
        with_processor_and_sender(omit_anonymous_contexts_config, starting_timestamp) do |ep, sender|
          user = LDContext.create({ kind: "user", key: "userkey", name: "Example User", anonymous: true })
          org = LDContext.create({ kind: "org", key: "orgkey", name: "Big Organization" })
          device = LDContext.create({ kind: "device", key: "devicekey", name: "IoT Device", anonymous: true })

          ep.record_identify_event(LDContext.create_multi([user, org, device]))

          output = flush_and_get_events(ep, sender)
          expect(output).to contain_exactly(eq(identify_event(omit_anonymous_contexts_config, org)))
        end
      end

      it "does not queue if all are anonymous and omit_anonymous_contexts" do
        with_processor_and_sender(omit_anonymous_contexts_config, starting_timestamp) do |ep, sender|
          user = LDContext.create({ kind: "user", key: "userkey", name: "Example User", anonymous: true })
          org = LDContext.create({ kind: "org", key: "orgkey", name: "Big Organization", anonymous: true })
          device = LDContext.create({ kind: "device", key: "devicekey", name: "IoT Device", anonymous: true })

          ep.record_identify_event(LDContext.create_multi([user, org, device]))

          output = flush_and_get_events(ep, sender)
          expect(output).to be_nil
        end
      end
    end

    describe "index events" do
      it "does not ignore single-kind anonymous context" do
        with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
          flag = { key: "flagkey", version: 11 }
          ep.record_eval_event(anon_context, 'flagkey', 11, 1, 'value', nil, nil, true)

          output = flush_and_get_events(ep, sender)
          expect(output).to contain_exactly(
            eq(index_event(default_config, anon_context)),
            eq(feature_event(default_config, flag, anon_context, 1, 'value')),
            include(:kind => "summary")
          )

          summary = output.detect { |e| e[:kind] == "summary" }
          expect(summary[:features][:flagkey][:contextKinds]).to contain_exactly("org")
        end
      end

      it "ignore single-kind anonymous context if omit_anonymous_contexts" do
        with_processor_and_sender(omit_anonymous_contexts_config, starting_timestamp) do |ep, sender|
          flag = { key: "flagkey", version: 11 }
          ep.record_eval_event(anon_context, 'flagkey', 11, 1, 'value', nil, nil, true)

          output = flush_and_get_events(ep, sender)
          expect(output).to contain_exactly(
            eq(feature_event(omit_anonymous_contexts_config, flag, anon_context, 1, 'value')),
            include(:kind => "summary")
          )

          summary = output.detect { |e| e[:kind] == "summary" }
          expect(summary[:features][:flagkey][:contextKinds]).to contain_exactly("org")
        end
      end

      it "ignore anonymous contexts from multi-kind if omit_anonymous_contexts" do
        with_processor_and_sender(omit_anonymous_contexts_config, starting_timestamp) do |ep, sender|
          flag = { key: "flagkey", version: 11 }
          multi = LDContext.create_multi([context, anon_context])
          ep.record_eval_event(multi, 'flagkey', 11, 1, 'value', nil, nil, true)

          output = flush_and_get_events(ep, sender)
          expect(output).to contain_exactly(
            eq(index_event(omit_anonymous_contexts_config, context)),
            eq(feature_event(omit_anonymous_contexts_config, flag, multi, 1, 'value')),
            include(:kind => "summary")
          )

          summary = output.detect { |e| e[:kind] == "summary" }
          expect(summary[:features][:flagkey][:contextKinds]).to contain_exactly("user", "org")
        end
      end

      it "handles mult-kind context being completely anonymous if omit_anonymous_contexts" do
        with_processor_and_sender(omit_anonymous_contexts_config, starting_timestamp) do |ep, sender|
          flag = { key: "flagkey", version: 11 }
          anon_user = LDContext.create({ kind: "user", key: "userkey", name: "User name", anonymous: true })
          multi = LDContext.create_multi([anon_user, anon_context])
          ep.record_eval_event(multi, 'flagkey', 11, 1, 'value', nil, nil, true)

          output = flush_and_get_events(ep, sender)
          expect(output).to contain_exactly(
            eq(feature_event(omit_anonymous_contexts_config, flag, multi, 1, 'value')),
            include(:kind => "summary")
          )

          summary = output.detect { |e| e[:kind] == "summary" }
          expect(summary[:features][:flagkey][:contextKinds]).to contain_exactly("user", "org")
        end
      end

      it "anonymous context does not prevent subsequent index events if omit_anonymous_contexts" do
        with_processor_and_sender(omit_anonymous_contexts_config, starting_timestamp) do |ep, sender|
          flag = { key: "flagkey", version: 11 }
          ep.record_eval_event(anon_context, 'flagkey', 11, 1, 'value', nil, nil, false)
          non_anon_context = LDContext.create({ kind: "org", key: "orgkey", name: "Organization", anonymous: false })
          ep.record_eval_event(non_anon_context, 'flagkey', 11, 1, 'value', nil, nil, false)

          output = flush_and_get_events(ep, sender)
          expect(output).to contain_exactly(
            eq(index_event(omit_anonymous_contexts_config, non_anon_context, starting_timestamp + 1)),
            include(:kind => "summary")
          )

          summary = output.detect { |e| e[:kind] == "summary" }
          expect(summary[:features][:flagkey][:contextKinds]).to contain_exactly("org")
        end
      end
    end

    it "filters context in identify event" do
      config = Config.new(default_config_opts.merge(all_attributes_private: true))
      with_processor_and_sender(config, starting_timestamp) do |ep, sender|
        ep.record_identify_event(context)

        output = flush_and_get_events(ep, sender)
        expect(output).to contain_exactly(eq(identify_event(config, context)))
      end
    end

    it "queues individual feature event with index event" do
      with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
        flag = { key: "flagkey", version: 11 }
        ep.record_eval_event(context, 'flagkey', 11, 1, 'value', nil, nil, true)

        output = flush_and_get_events(ep, sender)
        expect(output).to contain_exactly(
          eq(index_event(default_config, context)),
          eq(feature_event(default_config, flag, context, 1, 'value')),
          include(:kind => "summary")
        )
      end
    end

    it "does not queue feature events with a sampling ratio of 0" do
      with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
        sampling_ratio = 0
        ep.record_eval_event(context, 'flagkey', 11, 1, 'value', nil, nil, true, 0, nil, sampling_ratio)

        output = flush_and_get_events(ep, sender)
        expect(output).to contain_exactly(
          eq(index_event(default_config, context)),
          include(:kind => "summary")
        )
      end
    end

    it "can exclude feature event from summaries" do
      with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
        exclude_from_summaries = true
        flag = { key: "flagkey", version: 11 }
        ep.record_eval_event(context, 'flagkey', 11, 1, 'value', nil, nil, true, 0, nil, 1, exclude_from_summaries)

        output = flush_and_get_events(ep, sender)
        expect(output).to contain_exactly(
          eq(index_event(default_config, context)),
          eq(feature_event(default_config, flag, context, 1, 'value'))
        )
      end
    end

    it "filters context in index event" do
      config = Config.new(default_config_opts.merge(all_attributes_private: true))
      with_processor_and_sender(config, starting_timestamp) do |ep, sender|
        flag = { key: "flagkey", version: 11 }
        ep.record_eval_event(context, 'flagkey', 11, 1, 'value', nil, nil, true)

        output = flush_and_get_events(ep, sender)
        expect(output).to contain_exactly(
          eq(index_event(config, context)),
          eq(feature_event(config, flag, context, 1, 'value')),
          include(:kind => "summary")
        )
      end
    end

    it "filters context in feature event" do
      config = Config.new(default_config_opts.merge(all_attributes_private: true))
      with_processor_and_sender(config, starting_timestamp) do |ep, sender|
        flag = { key: "flagkey", version: 11 }
        ep.record_eval_event(context, 'flagkey', 11, 1, 'value', nil, nil, true)

        output = flush_and_get_events(ep, sender)
        expect(output).to contain_exactly(
          eq(index_event(config, context)),
          eq(feature_event(config, flag, context, 1, 'value')),
          include(:kind => "summary")
        )
      end
    end

    it "sets event kind to debug if flag is temporarily in debug mode" do
      with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
        flag = { key: "flagkey", version: 11 }
        future_time = (Time.now.to_f * 1000).to_i + 1000000
        ep.record_eval_event(context, 'flagkey', 11, 1, 'value', nil, nil, false, future_time)

        output = flush_and_get_events(ep, sender)
        expect(output).to contain_exactly(
          eq(index_event(default_config, context)),
          eq(debug_event(default_config, flag, context, 1, 'value')),
          include(:kind => "summary")
        )
      end
    end

    it "can disable debug events with 0 sampling ratio" do
      with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
        flag = { key: "flagkey", version: 11 }
        future_time = (Time.now.to_f * 1000).to_i + 1000000
        ep.record_eval_event(context, 'flagkey', 11, 1, 'value', nil, nil, false, future_time, nil, 0)

        output = flush_and_get_events(ep, sender)
        expect(output).to contain_exactly(
          eq(index_event(default_config, context)),
          include(:kind => "summary")
        )
      end
    end

    it "can be both debugging and tracking an event" do
      with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
        flag = { key: "flagkey", version: 11 }
        future_time = (Time.now.to_f * 1000).to_i + 1000000
        ep.record_eval_event(context, 'flagkey', 11, 1, 'value', nil, nil, true, future_time)

        output = flush_and_get_events(ep, sender)
        expect(output).to contain_exactly(
          eq(index_event(default_config, context)),
          eq(feature_event(default_config, flag, context, 1, 'value')),
          eq(debug_event(default_config, flag, context, 1, 'value')),
          include(:kind => "summary")
        )
      end
    end

    it "ends debug mode based on client time if client time is later than server time" do
      with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
        # Pick a server time that is somewhat behind the client time
        server_time = Time.now - 20

        # Send and flush an event we don't care about, just to set the last server time
        sender.result = Impl::EventSenderResult.new(true, false, server_time)

        ep.record_identify_event(context)
        flush_and_get_events(ep, sender)

        # Now send an event with debug mode on, with a "debug until" time that is further in
        # the future than the server time, but in the past compared to the client.
        debug_until = (server_time.to_f * 1000).to_i + 1000
        ep.record_eval_event(context, 'flagkey', 11, 1, 'value', nil, nil, false, debug_until)

        # Should get a summary event only, not a full feature event
        output = flush_and_get_events(ep, sender)
        expect(output).to contain_exactly(
          include(:kind => "summary")
        )
      end
    end

    it "ends debug mode based on server time if server time is later than client time" do
      with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
        # Pick a server time that is somewhat ahead of the client time
        server_time = Time.now + 20

        # Send and flush an event we don't care about, just to set the last server time
        sender.result = Impl::EventSenderResult.new(true, false, server_time)
        ep.record_identify_event(context)
        flush_and_get_events(ep, sender)

        # Now send an event with debug mode on, with a "debug until" time that is further in
        # the future than the server time, but in the past compared to the client.
        debug_until = (server_time.to_f * 1000).to_i - 1000
        ep.record_eval_event(context, 'flagkey', 11, 1, 'value', nil, nil, false, debug_until)

        # Should get a summary event only, not a full feature event
        output = flush_and_get_events(ep, sender)
        expect(output).to contain_exactly(
          include(:kind => "summary")
        )
      end
    end

    it "generates only one index event for multiple events with same context" do
      with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
        flag1 = { key: "flagkey1", version: 11 }
        flag2 = { key: "flagkey2", version: 22 }

        ep.record_eval_event(context, 'flagkey1', 11, 1, 'value', nil, nil, true)
        ep.record_eval_event(context, 'flagkey2', 22, 1, 'value', nil, nil, true)

        output = flush_and_get_events(ep, sender)
        expect(output).to contain_exactly(
          eq(index_event(default_config, context)),
          eq(feature_event(default_config, flag1, context, 1, 'value', starting_timestamp)),
          eq(feature_event(default_config, flag2, context, 1, 'value', starting_timestamp + 1)),
          include(:kind => "summary")
        )
      end
    end

    it "summarizes non-tracked events" do
      with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
        ep.record_eval_event(context, 'flagkey1', 11, 1, 'value1', nil, 'default1', false)
        ep.record_eval_event(context, 'flagkey2', 22, 2, 'value2', nil, 'default2', false)

        output = flush_and_get_events(ep, sender)
        expect(output).to contain_exactly(
          eq(index_event(default_config, context)),
          eq({
            kind: "summary",
            startDate: starting_timestamp,
            endDate: starting_timestamp + 1,
            features: {
              flagkey1: {
                contextKinds: ["user"],
                default: "default1",
                counters: [
                  { version: 11, variation: 1, value: "value1", count: 1 },
                ],
              },
              flagkey2: {
                contextKinds: ["user"],
                default: "default2",
                counters: [
                  { version: 22, variation: 2, value: "value2", count: 1 },
                ],
              },
            },
          })
        )
      end
    end

    describe "override-affected evaluations" do
      let(:future_time) { (Time.now.to_f * 1000).to_i + 1000000 }

      it "does not produce a feature event even when the flag tracks events" do
        with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
          ep.record_eval_event(context, 'flagkey', 11, 1, 'value', nil, 'default', true, nil, nil, nil, false, true)

          output = flush_and_get_events(ep, sender)
          expect(output).to contain_exactly(
            eq(index_event(default_config, context)),
            include(:kind => "summary")
          )
        end
      end

      it "does not produce a debug event even when the flag is in debug mode" do
        with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
          ep.record_eval_event(context, 'flagkey', 11, 1, 'value', nil, 'default', true, future_time, nil, nil, false, true)

          output = flush_and_get_events(ep, sender)
          expect(output).to contain_exactly(
            eq(index_event(default_config, context)),
            include(:kind => "summary")
          )
        end
      end

      it "is counted in a summary counter that carries the override-affected marker" do
        with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
          ep.record_eval_event(context, 'flagkey', 11, 1, 'value', nil, 'default', true, nil, nil, nil, false, true)
          ep.record_eval_event(context, 'flagkey', 11, 1, 'value', nil, 'default', true, nil, nil, nil, false, true)

          output = flush_and_get_events(ep, sender)
          summary = output.detect { |e| e[:kind] == "summary" }
          expect(summary[:features][:flagkey][:counters]).to contain_exactly(
            { version: 11, variation: 1, value: "value", count: 2, overrideAffected: true }
          )
        end
      end

      it "is counted separately from other evaluations of the same flag, version, and variation" do
        with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
          ep.record_eval_event(context, 'flagkey', 11, 1, 'value', nil, 'default', false, nil, nil, nil, false, true)
          ep.record_eval_event(context, 'flagkey', 11, 1, 'value', nil, 'default', false)

          output = flush_and_get_events(ep, sender)
          summary = output.detect { |e| e[:kind] == "summary" }
          expect(summary[:features][:flagkey][:counters]).to contain_exactly(
            { version: 11, variation: 1, value: "value", count: 1, overrideAffected: true },
            { version: 11, variation: 1, value: "value", count: 1 }
          )
        end
      end

      it "does not add the marker to counters for other evaluations" do
        with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
          ep.record_eval_event(context, 'flagkey', 11, 1, 'value', nil, 'default', false)

          output = flush_and_get_events(ep, sender)
          summary = output.detect { |e| e[:kind] == "summary" }
          expect(summary[:features][:flagkey][:counters]).to eq([{ version: 11, variation: 1, value: "value", count: 1 }])
        end
      end

      it "keeps a marked prerequisite record out of the individual events" do
        with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
          ep.record_eval_event(context, 'prereq', 11, 1, 'value', nil, nil, true, nil, 'top', nil, false, true)

          output = flush_and_get_events(ep, sender)
          expect(output).to contain_exactly(
            eq(index_event(default_config, context)),
            include(:kind => "summary")
          )
        end
      end
    end

    it "queues custom event with context" do
      with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
        ep.record_custom_event(context, 'eventkey', { thing: 'stuff' }, 1.5)

        output = flush_and_get_events(ep, sender)
        expect(output).to contain_exactly(
          eq(index_event(default_config, context)),
          eq(custom_event(default_config, context, 'eventkey', { thing: 'stuff' }, 1.5))
        )
      end
    end

    [Float::NAN, Float::INFINITY, -Float::INFINITY].each do |bad_value|
      it "drops custom event with non-finite metric value #{bad_value} without losing other events" do
        with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
          ep.record_custom_event(context, 'healthy', nil, 42)
          ep.record_custom_event(context, 'measurement', nil, bad_value)

          output = flush_and_get_events(ep, sender)
          expect(output).to contain_exactly(
            eq(index_event(default_config, context)),
            eq(custom_event(default_config, context, 'healthy', nil, 42))
          )
        end
      end
    end

    it "filters context in custom event" do
      config = Config.new(default_config_opts.merge(all_attributes_private: true))
      with_processor_and_sender(config, starting_timestamp) do |ep, sender|
        ep.record_custom_event(context, 'eventkey')

        output = flush_and_get_events(ep, sender)
        expect(output).to contain_exactly(
          eq(index_event(config, context)),
          eq(custom_event(config, context, 'eventkey', nil, nil))
        )
      end
    end

    it "treats nil value for custom the same as an empty hash" do
      with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
        user_with_nil_custom = LDContext.create({ key: "userkey", kind: "user", custom: nil })
        ep.record_identify_event(user_with_nil_custom)

        output = flush_and_get_events(ep, sender)
        expect(output).to contain_exactly(eq(identify_event(default_config, user_with_nil_custom)))
      end
    end

    it "does a final flush when shutting down" do
      with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
        ep.record_identify_event(context)

        ep.stop

        output = sender.analytics_payloads.pop
        expect(output).to contain_exactly(eq(identify_event(default_config, context)))
      end
    end

    it "sends nothing if there are no events" do
      with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
        ep.flush
        ep.wait_until_inactive
        expect(sender.analytics_payloads.empty?).to be true
      end
    end

    it "skips delivery during the cooldown after an unexpected error" do
      with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
        sender.result = Impl::EventSenderResult.new(false, true, nil)
        ep.record_identify_event(context)
        flush_and_get_events(ep, sender)

        ep.record_identify_event(context)
        ep.flush
        ep.wait_until_inactive
        expect(sender.analytics_payloads.empty?).to be true
      end
    end

    describe "migration op events" do
      it "have basic required fields" do
        with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
          reason = EvaluationReason.off
          evaluation = EvaluationDetail.new(true, 0, reason)
          flag = LaunchDarkly::Impl::Model::FeatureFlag.new({key: "flagkey", variations: [true, false]})

          event = LaunchDarkly::Impl::MigrationOpEvent.new(
            starting_timestamp+1,
            context,
            flag.key,
            flag,
            LaunchDarkly::Migrations::OP_READ,
            LaunchDarkly::Migrations::STAGE_OFF,
            evaluation,
            Set.new,
            nil,
            nil,
            Set.new,
            {}
          )
          ep.record_migration_op_event(event)

          output = flush_and_get_events(ep, sender)
          expect(output).to contain_exactly(
            eq(migration_op_event(default_config, flag, context, 0, true, LaunchDarkly::Migrations::STAGE_OFF, reason, starting_timestamp+1))
          )
        end
      end

      it "can be disabled with sampling ratio of 0" do
        with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
          reason = EvaluationReason.off
          evaluation = EvaluationDetail.new(true, 0, reason)
          flag = LaunchDarkly::Impl::Model::FeatureFlag.new({key: "flagkey", variations: [true, false], samplingRatio: 0})

          event = LaunchDarkly::Impl::MigrationOpEvent.new(
            starting_timestamp+1,
            context,
            flag.key,
            flag,
            LaunchDarkly::Migrations::OP_READ,
            LaunchDarkly::Migrations::STAGE_OFF,
            evaluation,
            Set.new,
            nil,
            nil,
            Set.new,
            {}
          )
          ep.record_migration_op_event(event)

          # We have to send some event so we know events are actually being processed
          ep.record_identify_event(context)
          output = flush_and_get_events(ep, sender)
          expect(output).to contain_exactly(eq(identify_event(default_config, context)))
        end
      end

      it "sampled out do not suppress the index event for the context" do
        with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
          flag = LaunchDarkly::Impl::Model::FeatureFlag.new({key: "flagkey", variations: [true, false], samplingRatio: 0})
          event = LaunchDarkly::Impl::MigrationOpEvent.new(
            starting_timestamp+1,
            context,
            flag.key,
            flag,
            LaunchDarkly::Migrations::OP_READ,
            LaunchDarkly::Migrations::STAGE_OFF,
            EvaluationDetail.new(true, 0, EvaluationReason.off),
            Set.new,
            nil,
            nil,
            Set.new,
            {}
          )
          ep.record_migration_op_event(event)
          ep.record_custom_event(context, 'eventkey', { thing: 'stuff' })

          output = flush_and_get_events(ep, sender)
          expect(output.map { |e| e[:kind] }).to eq(['index', 'custom'])
          expect(output[0]).to eq(index_event(default_config, context))
        end
      end

      it "do not mark their context as seen" do
        with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
          flag = LaunchDarkly::Impl::Model::FeatureFlag.new({key: "flagkey", variations: [true, false]})
          event = LaunchDarkly::Impl::MigrationOpEvent.new(
            starting_timestamp+1,
            context,
            flag.key,
            flag,
            LaunchDarkly::Migrations::OP_READ,
            LaunchDarkly::Migrations::STAGE_OFF,
            EvaluationDetail.new(true, 0, EvaluationReason.off),
            Set.new,
            nil,
            nil,
            Set.new,
            {}
          )
          ep.record_migration_op_event(event)
          ep.record_custom_event(context, 'eventkey', { thing: 'stuff' })

          output = flush_and_get_events(ep, sender)
          expect(output.map { |e| e[:kind] }).to eq(['migration_op', 'index', 'custom'])
          expect(output[1]).to eq(index_event(default_config, context))
        end
      end

      it "do not suppress the index event for a later feature event" do
        with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
          flag = { key: "flagkey", version: 11 }
          ep.record_migration_op_event(sampled_out_migration_op_event(context))
          ep.record_eval_event(context, 'flagkey', 11, 1, 'value', nil, nil, true)

          output = flush_and_get_events(ep, sender)
          expect(output).to contain_exactly(
            eq(index_event(default_config, context)),
            eq(feature_event(default_config, flag, context, 1, 'value')),
            include(:kind => "summary")
          )
        end
      end

      it "do not re-mark a context that left the cache after its evaluation" do
        # A cache of one entry lets the second evaluation evict the first context. This copies a
        # cache flush or eviction between migration_variation and track_migration_op.
        config = Config.new(default_config_opts.merge(context_keys_capacity: 1))
        other_context = LDContext.create({ kind: "user", key: "otherkey" })
        with_processor_and_sender(config, starting_timestamp) do |ep, sender|
          ep.record_eval_event(context, 'flagkey', 11, 1, 'value', nil, nil, false)
          ep.record_eval_event(other_context, 'flagkey', 11, 1, 'value', nil, nil, false)
          ep.record_migration_op_event(sampled_out_migration_op_event(context))
          ep.record_custom_event(context, 'eventkey')

          output = flush_and_get_events(ep, sender)
          expect(output.map { |e| e[:kind] }).to eq(['index', 'index', 'index', 'custom', 'summary'])
          expect(output[2]).to eq(index_event(config, context, starting_timestamp+2))
        end
      end

      it "reports invoked" do
        with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
          event = LaunchDarkly::Impl::MigrationOpEvent.new(
            starting_timestamp+1,
            context,
            "flagkey",
            LaunchDarkly::Impl::Model::FeatureFlag.new({key: "flagkey", variations: [true, false]}),
            LaunchDarkly::Migrations::OP_READ,
            LaunchDarkly::Migrations::STAGE_OFF,
            EvaluationDetail.new(true, 0, EvaluationReason.off),
            Set[LaunchDarkly::Migrations::ORIGIN_OLD, LaunchDarkly::Migrations::ORIGIN_NEW],
            nil,
            nil,
            Set.new,
            {}
          )
          ep.record_migration_op_event(event)

          output = flush_and_get_events(ep, sender)
          measurement = output[0][:measurements][0]

          expect(measurement[:key]).to eq("invoked")
          expect(measurement[:values]).to include({"old": true})
          expect(measurement[:values]).to include({"new": true})
        end
      end

      it "reports latency" do
        with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
          event = LaunchDarkly::Impl::MigrationOpEvent.new(
            starting_timestamp+1,
            context,
            "flagkey",
            LaunchDarkly::Impl::Model::FeatureFlag.new({key: "flagkey", variations: [true, false]}),
            LaunchDarkly::Migrations::OP_READ,
            LaunchDarkly::Migrations::STAGE_OFF,
            EvaluationDetail.new(true, 0, EvaluationReason.off),
            Set.new,
            nil,
            nil,
            Set.new,
            {LaunchDarkly::Migrations::ORIGIN_OLD => 12.3, LaunchDarkly::Migrations::ORIGIN_NEW => 10.8}
          )
          ep.record_migration_op_event(event)

          output = flush_and_get_events(ep, sender)
          measurement = output[0][:measurements][0]

          expect(measurement[:key]).to eq("latency_ms")
          expect(measurement[:values][:old]).to eq(12.3)
          expect(measurement[:values][:new]).to eq(10.8)
        end
      end

      it "reports errors" do
        with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
          event = LaunchDarkly::Impl::MigrationOpEvent.new(
            starting_timestamp+1,
            context,
            "flagkey",
            LaunchDarkly::Impl::Model::FeatureFlag.new({key: "flagkey", variations: [true, false]}),
            LaunchDarkly::Migrations::OP_READ,
            LaunchDarkly::Migrations::STAGE_OFF,
            EvaluationDetail.new(true, 0, EvaluationReason.off),
            Set.new,
            nil,
            nil,
            Set[LaunchDarkly::Migrations::ORIGIN_OLD, LaunchDarkly::Migrations::ORIGIN_NEW],
            {}
          )
          ep.record_migration_op_event(event)

          output = flush_and_get_events(ep, sender)
          measurement = output[0][:measurements][0]

          expect(measurement[:key]).to eq("error")
          expect(measurement[:values]).to include({"old": true})
          expect(measurement[:values]).to include({"new": true})
        end
      end

      describe "reports consistency" do
        it "when the check is true or false" do
          [true, false].each do |is_consistent|
            with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
              event = LaunchDarkly::Impl::MigrationOpEvent.new(
                starting_timestamp+1,
                context,
                "flagkey",
                LaunchDarkly::Impl::Model::FeatureFlag.new({key: "flagkey", variations: [true, false]}),
                LaunchDarkly::Migrations::OP_READ,
                LaunchDarkly::Migrations::STAGE_OFF,
                EvaluationDetail.new(true, 0, EvaluationReason.off),
                Set.new,
                is_consistent,
                nil,
                Set.new,
                {}
              )
              ep.record_migration_op_event(event)

              output = flush_and_get_events(ep, sender)
              measurement = output[0][:measurements][0]

              expect(measurement[:key]).to eq("consistent")
              expect(measurement[:value]).to be(is_consistent)
              expect(measurement[:samplingRatio]).to be_nil
            end
          end
        end

        it "sampling ratio when non-nil / non-one" do
          with_processor_and_sender(default_config, starting_timestamp) do |ep, sender|
            event = LaunchDarkly::Impl::MigrationOpEvent.new(
              starting_timestamp+1,
              context,
              "flagkey",
              LaunchDarkly::Impl::Model::FeatureFlag.new({key: "flagkey", variations: [true, false]}),
              LaunchDarkly::Migrations::OP_READ,
              LaunchDarkly::Migrations::STAGE_OFF,
              EvaluationDetail.new(true, 0, EvaluationReason.off),
              Set.new,
              true,
              3,
              Set.new,
              {}
            )
            ep.record_migration_op_event(event)

            output = flush_and_get_events(ep, sender)
            measurement = output[0][:measurements][0]

            expect(measurement[:key]).to eq("consistent")
            expect(measurement[:value]).to be(true)
            expect(measurement[:samplingRatio]).to be(3)
          end
        end
      end
    end

    describe "diagnostic events" do
      let(:default_id) { Impl::DiagnosticAccumulator.create_diagnostic_id('sdk_key') }
      let(:diagnostic_config) { Config.new(diagnostic_opt_out: false, logger: $null_log) }

      def with_diagnostic_processor_and_sender(config)
        sender = FakeEventSender.new
        acc = Impl::DiagnosticAccumulator.new(default_id)
        ep = subject.new("sdk_key", config, nil, acc,
          { diagnostic_recording_interval: 0.2, event_sender: sender })
        begin
          yield ep, sender
        ensure
          ep.stop
        end
      end

      it "sends init event" do
        with_diagnostic_processor_and_sender(diagnostic_config) do |_, sender|
          event = sender.diagnostic_payloads.pop
          expect(event).to include({
            kind: 'diagnostic-init',
            id: default_id,
          })
        end
      end

      it "sends periodic event" do
        with_diagnostic_processor_and_sender(diagnostic_config) do |_, sender|
          sender.diagnostic_payloads.pop
          periodic_event = sender.diagnostic_payloads.pop
          expect(periodic_event).to include({
            kind: 'diagnostic',
            id: default_id,
            droppedEvents: 0,
            deduplicatedUsers: 0,
            eventsInLastBatch: 0,
            streamInits: [],
          })
        end
      end

      it "counts events in queue from last flush and dropped events" do
        config = Config.new(diagnostic_opt_out: false, capacity: 2, logger: $null_log)
        with_diagnostic_processor_and_sender(config) do |ep, sender|
          sender.diagnostic_payloads.pop

          3.times do
            ep.record_identify_event(context)
          end
          flush_and_get_events(ep, sender)

          periodic_event = sender.diagnostic_payloads.pop
          expect(periodic_event).to include({
            kind: 'diagnostic',
            droppedEvents: 1,
            eventsInLastBatch: 2,
          })
        end
      end

      it "counts deduplicated contexts" do
        with_diagnostic_processor_and_sender(diagnostic_config) do |ep, sender|
          sender.diagnostic_payloads.pop

          ep.record_custom_event(context, 'event1')
          ep.record_custom_event(context, 'event2')
          flush_and_get_events(ep, sender)

          periodic_event = sender.diagnostic_payloads.pop
          expect(periodic_event).to include({
            kind: 'diagnostic',
            deduplicatedUsers: 1,
          })
        end
      end

      it "does not count migration op events as deduplicated contexts" do
        with_diagnostic_processor_and_sender(diagnostic_config) do |ep, sender|
          sender.diagnostic_payloads.pop

          ep.record_custom_event(context, 'event1')
          ep.record_migration_op_event(sampled_out_migration_op_event(context))
          flush_and_get_events(ep, sender)

          periodic_event = sender.diagnostic_payloads.pop
          expect(periodic_event).to include({
            kind: 'diagnostic',
            deduplicatedUsers: 0,
          })
        end
      end

      it "does not count deduplicated contexts for identify events" do
        with_diagnostic_processor_and_sender(diagnostic_config) do |ep, sender|
          sender.diagnostic_payloads.pop

          ep.record_identify_event(context)
          ep.record_identify_event(context)
          flush_and_get_events(ep, sender)

          periodic_event = sender.diagnostic_payloads.pop
          expect(periodic_event).to include({
            kind: 'diagnostic',
            deduplicatedUsers: 0,
          })
        end
      end
    end

    #
    # @param context [LDContext]
    # @return [LaunchDarkly::Impl::MigrationOpEvent] a migration op event whose flag samples it out
    #
    def sampled_out_migration_op_event(context)
      flag = LaunchDarkly::Impl::Model::FeatureFlag.new({key: "flagkey", variations: [true, false], samplingRatio: 0})
      LaunchDarkly::Impl::MigrationOpEvent.new(
        starting_timestamp+1,
        context,
        flag.key,
        flag,
        LaunchDarkly::Migrations::OP_READ,
        LaunchDarkly::Migrations::STAGE_OFF,
        EvaluationDetail.new(true, 0, EvaluationReason.off),
        Set.new,
        nil,
        nil,
        Set.new,
        {}
      )
    end

    #
    # @param config [Config]
    # @param context [LDContext]
    # @param timestamp [Integer]
    # @return [Hash]
    #
    def index_event(config, context, timestamp = starting_timestamp)
      context_filter = Impl::ContextFilter.new(config.all_attributes_private, config.private_attributes)
      out = {
        kind: "index",
        creationDate: timestamp,
        context: context_filter.filter(context),
      }
      JSON.parse(out.to_json, symbolize_names: true)
    end

    #
    # @param config [Config]
    # @param context [LDContext]
    # @param timestamp [Integer]
    # @return [Hash]
    #
    def identify_event(config, context, timestamp = starting_timestamp)
      context_filter = Impl::ContextFilter.new(config.all_attributes_private, config.private_attributes)
      out = {
        kind: "identify",
        creationDate: timestamp,
        key: context.fully_qualified_key,
        context: context_filter.filter(context),
      }
      JSON.parse(out.to_json, symbolize_names: true)
    end

    #
    # @param config [Config]
    # @param flag [Hash]
    # @param context [LDContext]
    # @param variation [Integer]
    # @param value [any]
    # @param timestamp [Integer]
    # @return [Hash]
    #
    def feature_event(config, flag, context, variation, value, timestamp = starting_timestamp)
      context_filter = Impl::ContextFilter.new(config.all_attributes_private, config.private_attributes)
      redacted_context = context_filter.filter_redact_anonymous(context)

      out = {
        kind: 'feature',
        creationDate: timestamp,
        context: redacted_context,
        key: flag[:key],
        variation: variation,
        version: flag[:version],
        value: value,
      }
      JSON.parse(out.to_json, symbolize_names: true)
    end

    #
    # @param config [Config]
    # @param flag [LaunchDarkly::Impl::Models::FeatureFlag]
    # @param context [LDContext]
    # @param variation [Integer]
    # @param value [any]
    # @param default [Symbol]
    # @param reason [LaunchDarkly::Impl::Models::EvaluationReason]
    # @param timestamp [Integer]
    # @return [Hash]
    #
    def migration_op_event(config, flag, context, variation, value, default, reason, timestamp = starting_timestamp)
      context_filter = Impl::ContextFilter.new(config.all_attributes_private, config.private_attributes)
      redacted_context = context_filter.filter_redact_anonymous(context)

      out = {
        kind: 'migration_op',
        operation: 'read',
        creationDate: timestamp,
        context: redacted_context,
        evaluation: {
          default: default.to_s,
          key: flag.key,
          value: value,
          variation: variation,
          reason: reason,
        },
      }
      JSON.parse(out.to_json, symbolize_names: true)
    end

    #
    # @param config [Config]
    # @param flag [Hash]
    # @param context [LDContext]
    # @param variation [Integer]
    # @param value [any]
    # @param timestamp [Integer]
    # @return [Hash]
    #
    def debug_event(config, flag, context, variation, value, timestamp = starting_timestamp)
      context_filter = Impl::ContextFilter.new(config.all_attributes_private, config.private_attributes)
      out = {
        kind: 'debug',
        creationDate: timestamp,
        key: flag[:key],
        variation: variation,
        version: flag[:version],
        value: value,
        context: context_filter.filter(context),
      }
      JSON.parse(out.to_json, symbolize_names: true)
    end

    #
    # @param config [Config]
    # @param context [LDContext]
    # @param key [String]
    # @param data [any]
    # @param metric_value [any]
    # @return [Hash]
    #
    def custom_event(config, context, key, data, metric_value)
      context_filter = Impl::ContextFilter.new(config.all_attributes_private, config.private_attributes)
      redacted_context = context_filter.filter_redact_anonymous(context)

      out = {
        kind: "custom",
        creationDate: starting_timestamp,
        context: redacted_context,
        key: key,
      }
      out[:data] = data unless data.nil?
      out[:metricValue] = metric_value unless metric_value.nil?

      JSON.parse(out.to_json, symbolize_names: true)
    end

    def flush_and_get_events(ep, sender)
      ep.flush
      ep.wait_until_inactive
      sender.analytics_payloads.pop unless sender.analytics_payloads.empty?
    end
  end
end
