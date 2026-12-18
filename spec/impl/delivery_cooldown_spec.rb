require "ldclient-rb/impl/delivery_cooldown"

require "spec_helper"

module LaunchDarkly
  module Impl
    describe DeliveryCooldownTracker do
      let(:initial_window) { DeliveryCooldownTracker::INITIAL_WINDOW }
      let(:max_window) { DeliveryCooldownTracker::MAX_WINDOW }

      before { @now = 100_000.0 }
      let(:clock) { -> { @now } }
      let(:tracker) { DeliveryCooldownTracker.new(clock: clock) }

      def advance(seconds)
        @now += seconds
      end

      # Records an unexpected failure, then advances the clock past the window it opened.
      def fail_past_window
        window = tracker.record_unexpected_failure(tracker.begin_delivery)
        expect(window).to be > 0
        advance(window + 1)
        window
      end

      it "starts outside cooldown" do
        expect(tracker.in_cooldown?).to be false
        expect(tracker.remaining).to eq 0
      end

      it "doubles the window per failed probe up to the ceiling" do
        # The last two are clamped at the ceiling.
        [5 * 60, 10 * 60, 20 * 60, 40 * 60, 60 * 60, 60 * 60].each do |want|
          expect(fail_past_window).to eq want
        end
      end

      it "does not lengthen the window for an in-window result from an in-flight delivery" do
        pre_window_token = tracker.begin_delivery
        expect(tracker.record_unexpected_failure(pre_window_token)).to eq initial_window

        # A result arriving while the window is open is from a delivery that was already in flight;
        # its window token is stale, so it does not extend the window or advance the doubling
        # sequence.
        advance(60)
        expect(tracker.record_unexpected_failure(pre_window_token)).to eq 0
        expect(tracker.remaining).to eq initial_window - 60

        # The next failed probe doubles once, to 10 minutes, not twice.
        advance(initial_window - 60 + 1)
        expect(tracker.record_unexpected_failure(tracker.begin_delivery)).to eq 2 * initial_window
      end

      it "resets after two consecutive successes" do
        fail_past_window
        tracker.record_success(tracker.begin_delivery)
        tracker.record_success(tracker.begin_delivery)

        # The retry state has reset, so a new unexpected failure starts over at the initial window.
        expect(tracker.record_unexpected_failure(tracker.begin_delivery)).to eq initial_window
      end

      it "does not reset after a single success" do
        fail_past_window
        tracker.record_success(tracker.begin_delivery)

        expect(tracker.record_unexpected_failure(tracker.begin_delivery)).to eq 2 * initial_window
      end

      it "breaks the success streak on an ordinary failure without opening a window" do
        tracker.record_failure(tracker.begin_delivery)
        expect(tracker.in_cooldown?).to be false

        fail_past_window
        tracker.record_success(tracker.begin_delivery)
        tracker.record_failure(tracker.begin_delivery) # the two successes around it are not consecutive
        tracker.record_success(tracker.begin_delivery)

        expect(tracker.record_unexpected_failure(tracker.begin_delivery)).to eq 2 * initial_window
      end

      it "counts the remaining time down" do
        expect(tracker.record_unexpected_failure(tracker.begin_delivery)).to eq initial_window

        advance(2 * 60)
        expect(tracker.remaining).to eq initial_window - 2 * 60
        expect(tracker.in_cooldown?).to be true

        advance(3 * 60 + 1)
        expect(tracker.remaining).to eq 0
        expect(tracker.in_cooldown?).to be false
      end

      it "reports the resumption only on the first success after a window" do
        expect(tracker.record_success(tracker.begin_delivery)).to be false # no window has ever opened

        expect(tracker.record_unexpected_failure(tracker.begin_delivery)).to be > 0
        expect(tracker.record_success(tracker.begin_delivery)).to be false # defensive: an in-window success changes nothing

        advance(initial_window + 1)
        expect(tracker.record_success(tracker.begin_delivery)).to be true # the probe ends the window
        expect(tracker.record_success(tracker.begin_delivery)).to be false # only reported once
      end

      it "reports no resumption after a probe fails recoverably" do
        fail_past_window
        tracker.record_failure(tracker.begin_delivery) # the probe fails recoverably; the window is over

        # Much later, an ordinary success must not be reported as a cooldown resumption.
        advance(1000 * 60)
        expect(tracker.record_success(tracker.begin_delivery)).to be false
      end

      it "makes boundary-round siblings stale after the probe succeeds" do
        # A window opens; after it elapses, three deliveries are dispatched concurrently in the
        # boundary round, all sharing the same window token.
        tracker.record_unexpected_failure(tracker.begin_delivery)
        advance(initial_window + 1)
        boundary_token = tracker.begin_delivery

        # The probe's success ends the round; the sibling success must not combine with it into a
        # reset, and the sibling failure must not open a window (the next round's failure does).
        expect(tracker.record_success(boundary_token)).to be true
        expect(tracker.record_success(boundary_token)).to be false
        expect(tracker.record_unexpected_failure(boundary_token)).to eq 0
        expect(tracker.in_cooldown?).to be false

        # The retry state was not reset (one credited success, not two), so the next failed delivery
        # opens a doubled window.
        expect(tracker.record_unexpected_failure(tracker.begin_delivery)).to eq 2 * initial_window
      end

      it "makes boundary-round siblings stale after the probe fails recoverably" do
        tracker.record_unexpected_failure(tracker.begin_delivery)
        advance(initial_window + 1)
        boundary_token = tracker.begin_delivery

        # The probe fails recoverably, which also ends the boundary round: the two sibling successes
        # are stale and must not combine into a reset.
        tracker.record_failure(boundary_token)
        expect(tracker.record_success(boundary_token)).to be false
        expect(tracker.record_success(boundary_token)).to be false

        expect(tracker.record_unexpected_failure(tracker.begin_delivery)).to eq 2 * initial_window
      end

      it "does not let a stale ordinary failure cancel the next window" do
        # A delivery is in flight when a concurrent delivery's failure opens the window.
        in_flight = tracker.begin_delivery
        tracker.record_unexpected_failure(in_flight)
        expect(tracker.in_cooldown?).to be true

        # The window elapses and a probe is dispatched; then the straggler's recoverable failure
        # lands. It is stale: were it allowed to end the already-elapsed window, it would close the
        # boundary round and stale the probe, so the probe's failure would open no window at all.
        advance(initial_window + 1)
        probe = tracker.begin_delivery
        tracker.record_failure(in_flight)

        expect(tracker.record_unexpected_failure(probe)).to eq 2 * initial_window
        expect(tracker.in_cooldown?).to be true
      end

      it "does not reset the ladder when a stale failure lands between successes" do
        # The probe and a sibling are dispatched together in the boundary round; the probe succeeds,
        # staling the sibling, and then the sibling's real failure lands. Success, failure, success:
        # the successes were not consecutive, so the ladder must not reset.
        fail_past_window # one failed probe on the ladder
        boundary_token = tracker.begin_delivery
        expect(tracker.record_success(boundary_token)).to be true
        tracker.record_failure(boundary_token)
        tracker.record_success(tracker.begin_delivery)

        expect(tracker.record_unexpected_failure(tracker.begin_delivery)).to eq 2 * initial_window
      end

      it "does not reset the ladder when a stale unexpected failure lands between successes" do
        fail_past_window
        boundary_token = tracker.begin_delivery
        expect(tracker.record_success(boundary_token)).to be true

        # The stale sibling's unexpected failure breaks the streak but neither opens nor steps.
        expect(tracker.record_unexpected_failure(boundary_token)).to eq 0
        expect(tracker.in_cooldown?).to be false
        tracker.record_success(tracker.begin_delivery)

        expect(tracker.record_unexpected_failure(tracker.begin_delivery)).to eq 2 * initial_window
      end

      it "does not make concurrent results stale on an ordinary failure outside a window" do
        # During healthy operation (no window has ever opened), an ordinary failure must not close a
        # boundary round that does not exist: a concurrent unexpected failure in the same round must
        # still open a window.
        round_token = tracker.begin_delivery
        tracker.record_failure(round_token)
        expect(tracker.record_unexpected_failure(round_token)).to be > 0
        expect(tracker.in_cooldown?).to be true
      end

      it "never treats a nil window token as current" do
        # An unstamped payload must never pass for a live delivery, whether or not a window has ever
        # existed.
        expect(tracker.record_success(nil)).to be false
        tracker.record_unexpected_failure(tracker.begin_delivery)
        advance(initial_window + 1)
        expect(tracker.record_success(nil)).to be false

        # The boundary round is still open for the real probe.
        expect(tracker.record_success(tracker.begin_delivery)).to be true

        # Unstamped failures are not real delivery outcomes and must not break the streak either.
        tracker.record_success(tracker.begin_delivery) # second consecutive success; resets the ladder
        tracker.record_failure(nil)
        expect(tracker.record_unexpected_failure(nil)).to eq 0
        # The ladder reset held (two consecutive real successes), undisturbed by the unstamped
        # failures.
        expect(tracker.record_unexpected_failure(tracker.begin_delivery)).to eq initial_window
      end

      it "opens a window with the default clock" do
        # Production passes no clock; the default monotonic clock path must work end to end.
        real_time_tracker = DeliveryCooldownTracker.new
        expect(real_time_tracker.record_unexpected_failure(real_time_tracker.begin_delivery)).to eq initial_window
        expect(real_time_tracker.in_cooldown?).to be true
        expect(real_time_tracker.remaining).to be > initial_window - 60
      end

      it "is outside cooldown at the instant the window ends" do
        window = tracker.record_unexpected_failure(tracker.begin_delivery)
        advance(window)
        expect(tracker.in_cooldown?).to be false
        expect(tracker.remaining).to eq 0
      end

      it "clamps the ladder at the ceiling indefinitely" do
        # Runs well past the exponent cap: the window must stay at the ceiling rather than collapse.
        70.times do |i|
          expected = i < 4 ? initial_window * (2**i) : max_window
          window = tracker.record_unexpected_failure(tracker.begin_delivery)
          expect(window).to eq(expected), "window for failed probe ##{i + 1}"
          advance(window + 1)
        end
      end

      it "updates nothing for in-window outcomes with a current window token" do
        # No production caller presents a current window token for an in-window outcome (window
        # tokens are issued atomically with the cooldown check), but the tracker's own contract is
        # that no such outcome may move delivery state.
        tracker.record_unexpected_failure(tracker.begin_delivery)
        remaining_before = tracker.remaining
        in_window_token = tracker.begin_delivery

        expect(tracker.record_success(in_window_token)).to be false
        tracker.record_failure(in_window_token)
        expect(tracker.record_unexpected_failure(in_window_token)).to eq 0
        expect(tracker.remaining).to eq remaining_before

        # The state is untouched: the real probe still reports the resumption, and the ladder has
        # stepped exactly once.
        advance(initial_window + 1)
        expect(tracker.record_success(tracker.begin_delivery)).to be true
        tracker.record_success(tracker.begin_delivery)
        expect(tracker.record_unexpected_failure(tracker.begin_delivery)).to eq initial_window
      end

      it "gives the discard warning once per window" do
        tracker.record_unexpected_failure(tracker.begin_delivery)
        expect(tracker.take_discard_warning).to be true
        expect(tracker.take_discard_warning).to be false

        # A new window gets its own notice.
        advance(initial_window + 1)
        tracker.record_unexpected_failure(tracker.begin_delivery)
        expect(tracker.take_discard_warning).to be true
        expect(tracker.take_discard_warning).to be false
      end

      it "does not re-arm the discard warning on an in-window failure" do
        # An in-window unexpected failure opens no window, so it must not hand the current window a
        # second prominent notice.
        tracker.record_unexpected_failure(tracker.begin_delivery)
        expect(tracker.take_discard_warning).to be true
        expect(tracker.record_unexpected_failure(tracker.begin_delivery)).to eq 0
        expect(tracker.take_discard_warning).to be false
      end

      it "arms the next window's warning even when a window had no discards" do
        tracker.record_unexpected_failure(tracker.begin_delivery)
        # Nothing is flushed during this window, so the notice is never taken.
        advance(initial_window + 1)
        tracker.record_unexpected_failure(tracker.begin_delivery)
        expect(tracker.take_discard_warning).to be true
      end

      it "issues a window token from the gate only outside a window" do
        expect(tracker.begin_delivery_unless_in_cooldown).not_to be_nil

        tracker.record_unexpected_failure(tracker.begin_delivery)
        expect(tracker.begin_delivery_unless_in_cooldown).to be_nil

        advance(initial_window + 1)
        expect(tracker.begin_delivery_unless_in_cooldown).not_to be_nil
      end

      it "steps the ladder once for concurrent outcomes" do
        # Outcomes arrive on flush worker threads. Many concurrent failures that share one round's
        # window token must open exactly one window: the first opens it, and the rest arrive while it
        # is open. (Staleness at a window boundary is covered by the boundary-round tests above.)
        round_token = tracker.begin_delivery
        start = Concurrent::Event.new
        windows = Concurrent::Array.new
        threads = Array.new(20) do
          Thread.new do
            start.wait
            windows << tracker.record_unexpected_failure(round_token)
          end
        end
        start.set
        threads.each(&:join)

        expect(windows.sort).to eq [0] * 19 + [initial_window]
        expect(tracker.in_cooldown?).to be true
      end
    end
  end
end
