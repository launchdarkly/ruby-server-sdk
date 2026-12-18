require "capturing_logger"
require "events_test_util"
require "spec_helper"

module LaunchDarkly
  describe "EventProcessor delivery cooldown" do
    subject { LaunchDarkly::EventProcessor }

    let(:context) { LDContext.create({ kind: "user", key: "userkey", name: "Red" }) }
    let(:other_context) { LDContext.create({ kind: "user", key: "otheruser" }) }
    let(:initial_window) { Impl::DeliveryCooldownTracker::INITIAL_WINDOW }

    def success
      Impl::EventSenderResult.new(true, false, nil)
    end

    def unexpected_failure
      Impl::EventSenderResult.new(false, true, nil)
    end

    def ordinary_failure
      Impl::EventSenderResult.new(false, false, nil)
    end

    # An event sender whose results a test controls, and which records each payload it is given.
    class CooldownTestSender
      attr_accessor :result, :diagnostic_result, :result_fn

      def initialize(result)
        @lock = Mutex.new
        @analytics = []
        @diagnostics = []
        @result = result
        @diagnostic_result = result
        @result_fn = nil
      end

      def send_event_data(data, _description, is_diagnostic)
        payload = JSON.parse(data, symbolize_names: true)
        if is_diagnostic
          @lock.synchronize { @diagnostics << payload }
          return @diagnostic_result
        end
        @lock.synchronize { @analytics << payload }
        @result_fn.nil? ? @result : @result_fn.call
      end

      def analytics_payloads
        @lock.synchronize { @analytics.dup }
      end

      def diagnostic_payloads
        @lock.synchronize { @diagnostics.dup }
      end

      def reset
        @lock.synchronize do
          @analytics.clear
          @diagnostics.clear
        end
      end
    end

    before do
      @now = 100_000.0
      @tracker = Impl::DeliveryCooldownTracker.new(clock: -> { @now })
      @sender = CooldownTestSender.new(success)
      @logger = CapturingLogger.new
      allow(EventDispatcher).to receive(:new).and_wrap_original do |original, *args|
        @dispatcher = original.call(*args)
      end
    end

    def with_processor(diagnostics: false)
      config = Config.new(diagnostic_opt_out: !diagnostics, logger: @logger, flush_interval: 3600)
      accumulator = diagnostics ? Impl::DiagnosticAccumulator.new(Impl::DiagnosticAccumulator.create_diagnostic_id("sdk_key")) : nil
      ep = EventProcessor.new("sdk_key", config, nil, accumulator, { event_sender: @sender, cooldown: @tracker })
      begin
        yield ep
      ensure
        ep.stop
      end
    end

    # Flushes and waits until the delivery's outcome has been handled, including any context-keys
    # flush that the outcome requested of the main loop.
    def flush(ep)
      ep.flush
      ep.wait_until_inactive
      ep.wait_until_inactive
    end

    def custom_event(ep, key, ctx = context)
      ep.record_custom_event(ctx, key)
    end

    def open_window(ep, result = unexpected_failure)
      @sender.result = result
      ep.record_identify_event(other_context)
      flush(ep)
      expect(@tracker.in_cooldown?).to be true
      @sender.reset
      @sender.result = success
    end

    def pass_window
      @now += @tracker.remaining + 1
    end

    def kinds(payload)
      payload.map { |e| e[:kind] }
    end

    def context_known?(ctx)
      @dispatcher.instance_variable_get(:@context_keys).instance_variable_get(:@values).key?(ctx.fully_qualified_key)
    end

    def discard_messages
      @logger.output.lines.select { |line| line.include?("Discarded") }
    end

    it "enters a cooldown after an unexpected failure and resumes delivery after the window" do
      with_processor do |ep|
        open_window(ep)

        # An in-window flush makes no delivery attempt.
        custom_event(ep, "in-window")
        flush(ep)
        expect(@sender.analytics_payloads).to be_empty

        # Once the window has elapsed, a fresh event is delivered by the probe, and the discarded
        # in-window event is not resurrected.
        pass_window
        custom_event(ep, "post-window")
        flush(ep)
        payloads = @sender.analytics_payloads
        expect(payloads.length).to eq 1
        expect(payloads[0].select { |e| e[:kind] == "custom" }.map { |e| e[:key] }).to eq ["post-window"]
        expect(@logger.output).to include("Event delivery resumed after cooldown")
      end
    end

    it "logs the window's length when it opens" do
      with_processor do |ep|
        open_window(ep)
        expect(@logger.output).to include("event delivery will not be attempted for the next #{initial_window} seconds")
      end
    end

    it "does not enter a cooldown after an ordinary failure" do
      with_processor do |ep|
        @sender.result = ordinary_failure
        ep.record_identify_event(context)
        flush(ep)
        expect(@tracker.in_cooldown?).to be false

        @sender.reset
        @sender.result = success
        ep.record_identify_event(other_context)
        flush(ep)
        expect(@sender.analytics_payloads.length).to eq 1
      end
    end

    it "opens a longer window when the probe fails" do
      with_processor do |ep|
        open_window(ep)
        pass_window

        @sender.result = unexpected_failure
        custom_event(ep, "probe")
        flush(ep)
        expect(@sender.analytics_payloads.length).to eq 1
        expect(@tracker.remaining).to eq 2 * initial_window
      end
    end

    it "makes no delivery attempt when shut down during a cooldown" do
      config = Config.new(diagnostic_opt_out: true, logger: @logger, flush_interval: 3600)
      ep = EventProcessor.new("sdk_key", config, nil, nil, { event_sender: @sender, cooldown: @tracker })
      begin
        open_window(ep)
        custom_event(ep, "buffered")
        ep.stop
        expect(@sender.analytics_payloads).to be_empty
      ensure
        ep.stop # stop is idempotent; this stops the processor if an expectation above failed
      end
    end

    it "forgets even delivered introductions when a window opens" do
      with_processor do |ep|
        # Introduce the context successfully before any window exists.
        custom_event(ep, "introduction")
        flush(ep)
        expect(kinds(@sender.analytics_payloads[0])).to include("index")
        @sender.reset

        # Opening a window forgets every context key, including ones whose index events were
        # delivered: the dispatcher cannot see which contexts the refused batch carried.
        open_window(ep)
        pass_window
        custom_event(ep, "post-window")
        flush(ep)
        expect(kinds(@sender.analytics_payloads[0])).to include("index")
      end
    end

    it "forgets a context whose index event was discarded in a window" do
      with_processor do |ep|
        open_window(ep)

        # The context is first seen inside the window, so its index event is in the discarded batch.
        custom_event(ep, "in-window")
        flush(ep)
        expect(@sender.analytics_payloads).to be_empty

        pass_window
        custom_event(ep, "post-window")
        flush(ep)
        expect(kinds(@sender.analytics_payloads[0])).to eq ["index", "custom"]
      end
    end

    it "forgets a context whose identify event was discarded in a window" do
      with_processor do |ep|
        open_window(ep)

        # An identify event is a context introduction just as an index event is.
        ep.record_identify_event(context)
        flush(ep)
        expect(@sender.analytics_payloads).to be_empty

        pass_window
        custom_event(ep, "post-window")
        flush(ep)
        expect(kinds(@sender.analytics_payloads[0])).to eq ["index", "custom"]
      end
    end

    it "keeps context keys when a discarded batch held no introductions" do
      with_processor do |ep|
        open_window(ep)

        # The context is already known, so a custom event for it carries no index event, and its
        # in-window discard must not make the processor forget the context.
        @dispatcher.instance_variable_get(:@context_keys).add(context.fully_qualified_key)
        custom_event(ep, "in-window")
        flush(ep)
        expect(@sender.analytics_payloads).to be_empty
        expect(context_known?(context)).to be true
      end
    end

    it "does nothing for an in-window flush with nothing buffered" do
      with_processor do |ep|
        open_window(ep)
        flush(ep)
        expect(@sender.analytics_payloads).to be_empty
        expect(discard_messages).to be_empty
      end
    end

    it "warns about the first discard in a window and logs the rest at debug" do
      with_processor do |ep|
        open_window(ep)
        3.times do |i|
          custom_event(ep, "in-window-#{i}")
          flush(ep)
        end
        messages = discard_messages
        expect(messages.length).to eq 3
        expect(messages.count { |m| m.include?("WARN") }).to eq 1
        expect(messages.count { |m| m.include?("DEBUG") }).to eq 2
        expect(messages[0]).to include("event delivery is cooling down for another #{initial_window} seconds")
      end
    end

    [:ordinary_failure, :success].each do |probe_result|
      it "warns again in a new window after the previous one ended with a probe #{probe_result}" do
        with_processor do |ep|
          open_window(ep)
          custom_event(ep, "in-first-window")
          flush(ep)

          # The window ends with a probe that fails recoverably or succeeds; a later incident opens
          # a new window, whose first discard warns again.
          pass_window
          @sender.result = send(probe_result)
          custom_event(ep, "probe")
          flush(ep)
          expect(@tracker.in_cooldown?).to be false
          @sender.result = unexpected_failure
          custom_event(ep, "second-incident")
          flush(ep)
          custom_event(ep, "in-second-window")
          flush(ep)

          expect(discard_messages.count { |m| m.include?("WARN") }).to eq 2
        end
      end
    end

    it "breaks the success streak when the sender raises" do
      with_processor do |ep|
        open_window(ep)
        pass_window
        custom_event(ep, "probe")
        flush(ep) # the probe succeeds; streak 1

        # A delivery that raises is an ordinary failure.
        @sender.result_fn = -> { raise "connection refused" }
        custom_event(ep, "lost")
        flush(ep)
        expect(@tracker.in_cooldown?).to be false
        @sender.result_fn = nil
        custom_event(ep, "second-success")
        flush(ep)

        # Success, failure, success: not two consecutive successes, so the ladder did not reset and
        # the next unexpected failure opens the doubled window.
        @sender.result = unexpected_failure
        custom_event(ep, "failure")
        flush(ep)
        expect(@tracker.remaining).to eq 2 * initial_window
      end
    end

    it "breaks the success streak when formatting the payload raises" do
      with_processor do |ep|
        open_window(ep)
        pass_window
        custom_event(ep, "probe")
        flush(ep) # the probe succeeds; streak 1

        formatter = @dispatcher.instance_variable_get(:@formatter)
        calls = 0
        allow(formatter).to receive(:make_output_events).and_wrap_original do |original, *args|
          calls += 1
          raise "cannot format" if calls == 1
          original.call(*args)
        end
        custom_event(ep, "unformattable")
        flush(ep)
        expect(@tracker.in_cooldown?).to be false
        custom_event(ep, "second-success")
        flush(ep)

        @sender.result = unexpected_failure
        custom_event(ep, "failure")
        flush(ep)
        expect(@tracker.remaining).to eq 2 * initial_window
      end
    end

    it "breaks the success streak on a dropped oversized payload" do
      with_processor do |ep|
        open_window(ep)
        pass_window
        custom_event(ep, "probe")
        flush(ep) # the probe succeeds; streak 1

        # A 413 drops the payload, which the sender reports as an ordinary failure.
        @sender.result = ordinary_failure
        custom_event(ep, "too-large")
        flush(ep)
        expect(@tracker.in_cooldown?).to be false
        @sender.result = success
        custom_event(ep, "second-success")
        flush(ep)

        @sender.result = unexpected_failure
        custom_event(ep, "failure")
        flush(ep)
        expect(@tracker.remaining).to eq 2 * initial_window
      end
    end

    it "takes the server time only from a successful delivery" do
      with_processor do |ep|
        server_time = Time.at(1_700_000_000)
        @sender.result = Impl::EventSenderResult.new(false, true, server_time)
        custom_event(ep, "refused")
        flush(ep)
        expect(@dispatcher.instance_variable_get(:@last_known_past_time).value).to eq 0

        pass_window
        @sender.result = Impl::EventSenderResult.new(true, false, server_time)
        custom_event(ep, "accepted")
        flush(ep)
        expect(@dispatcher.instance_variable_get(:@last_known_past_time).value).to eq 1_700_000_000_000
      end
    end

    it "does not open a window when a diagnostic event is refused" do
      # The initial diagnostic event is refused with an unexpected failure. Diagnostic deliveries
      # never affect the cooldown, so analytics delivery is unaffected.
      @sender.diagnostic_result = unexpected_failure
      with_processor(diagnostics: true) do |ep|
        ep.wait_until_inactive
        expect(@sender.diagnostic_payloads.length).to eq 1
        expect(@tracker.in_cooldown?).to be false

        custom_event(ep, "analytics")
        flush(ep)
        expect(@sender.analytics_payloads.length).to eq 1
      end
    end

    it "does not let a diagnostic outcome affect an open window" do
      with_processor(diagnostics: true) do |ep|
        ep.wait_until_inactive
        open_window(ep)
        remaining_before = @tracker.remaining

        # A periodic diagnostic event is delivered successfully during the window.
        ep.send(:post_to_inbox, DiagnosticEventMessage.new)
        ep.wait_until_inactive
        expect(@sender.diagnostic_payloads.length).to eq 1
        expect(@tracker.in_cooldown?).to be true
        expect(@tracker.remaining).to eq remaining_before
      end
    end

    it "reports no events in the last batch after an in-window discard" do
      with_processor(diagnostics: true) do |ep|
        ep.wait_until_inactive
        open_window(ep)
        custom_event(ep, "in-window")
        flush(ep)

        ep.send(:post_to_inbox, DiagnosticEventMessage.new)
        ep.wait_until_inactive
        expect(@sender.diagnostic_payloads.last[:eventsInLastBatch]).to eq 0
      end
    end

    it "steps the ladder once for simultaneous failures across all flush workers" do
      with_processor do |ep|
        # Five deliveries are in flight at once, one per flush worker, and all are refused.
        release = Concurrent::Event.new
        @sender.result_fn = -> {
          release.wait(5)
          unexpected_failure
        }
        5.times do |i|
          custom_event(ep, "batch-#{i}")
          ep.flush
        end
        deadline = Time.now + 5
        sleep(0.01) while @sender.analytics_payloads.length < 5 && Time.now < deadline
        expect(@sender.analytics_payloads.length).to eq 5
        release.set
        ep.wait_until_inactive

        # One incident opens one window: the first refusal opens it, and the rest, arriving while it
        # is open, change nothing, so only one window opening is logged and the ladder stepped once.
        # (Window token staleness at a window boundary is covered by the sibling test below.)
        expect(@logger.output.scan("Event delivery failed with an unexpected error").length).to eq 1
        expect(@tracker.remaining).to eq initial_window
        @sender.result_fn = nil
        @sender.result = unexpected_failure
        pass_window
        custom_event(ep, "probe")
        flush(ep)
        expect(@tracker.remaining).to eq 2 * initial_window
      end
    end

    it "opens no window for a concurrent delivery's failure after the probe succeeds" do
      with_processor do |ep|
        # Two deliveries leave after the window: the probe, and a second flush that shares its
        # window token.
        open_window(ep)
        pass_window
        release_probe = Concurrent::Event.new
        calls = Concurrent::AtomicFixnum.new(0)
        @sender.result_fn = -> {
          if calls.increment == 1
            release_probe.wait(5)
            success
          else
            # Refuse the second delivery only after the probe's success has ended the window.
            deadline = Time.now + 5
            sleep(0.01) while !@tracker.instance_variable_get(:@window_end).nil? && Time.now < deadline
            unexpected_failure
          end
        }
        custom_event(ep, "probe")
        ep.flush
        custom_event(ep, "sibling")
        ep.flush
        deadline = Time.now + 5
        sleep(0.01) while @sender.analytics_payloads.length < 2 && Time.now < deadline
        expect(@sender.analytics_payloads.length).to eq 2
        release_probe.set
        ep.wait_until_inactive

        # The sibling's window token went stale when the probe ended the window, so its unexpected
        # failure opens nothing but still breaks the success streak: the next unexpected failure
        # opens the doubled window.
        expect(@tracker.in_cooldown?).to be false
        @sender.result_fn = nil
        @sender.result = unexpected_failure
        custom_event(ep, "failure")
        flush(ep)
        expect(@tracker.remaining).to eq 2 * initial_window
      end
    end

    it "still forgets the context keys when the inbox is too full to request it" do
      with_processor do |ep|
        # The request to forget the context keys cannot be posted, as when the inbox is full.
        full_inbox = SizedQueue.new(1)
        full_inbox.push(:occupied)
        @dispatcher.instance_variable_set(:@inbox, full_inbox)

        # The refused batch carries the context's only introduction.
        @sender.result = unexpected_failure
        custom_event(ep, "refused")
        flush(ep)
        expect(@tracker.in_cooldown?).to be true
        expect(kinds(@sender.analytics_payloads[0])).to eq ["index", "custom"]
        expect(@logger.output).to include("context keys will be forgotten before the next message is handled instead")

        # After the window, the context is introduced again.
        @sender.reset
        @sender.result = success
        pass_window
        custom_event(ep, "post-window")
        flush(ep)
        expect(kinds(@sender.analytics_payloads[0])).to eq ["index", "custom"]
      end
    end

    it "logs the resumption once when concurrent deliveries succeed after a window" do
      with_processor do |ep|
        open_window(ep)
        pass_window

        # Two deliveries leave after the window and share its window token; both succeed.
        release = Concurrent::Event.new
        @sender.result_fn = -> {
          release.wait(5)
          success
        }
        2.times do |i|
          custom_event(ep, "post-window-#{i}")
          ep.flush
        end
        deadline = Time.now + 5
        sleep(0.01) while @sender.analytics_payloads.length < 2 && Time.now < deadline
        expect(@sender.analytics_payloads.length).to eq 2
        release.set
        ep.wait_until_inactive

        expect(@logger.output.scan("Event delivery resumed after cooldown").length).to eq 1
      end
    end

    it "logs an exception raised while handling a delivery result and keeps delivering" do
      with_processor do |ep|
        calls = 0
        allow(@dispatcher).to receive(:handle_result).and_wrap_original do |original, *args|
          calls += 1
          raise "handler failure" if calls == 1
          original.call(*args)
        end
        custom_event(ep, "first")
        flush(ep)
        expect(@logger.output).to include("while handling an event delivery result")

        @sender.reset
        custom_event(ep, "second")
        flush(ep)
        expect(@sender.analytics_payloads.length).to eq 1
      end
    end
  end
end
