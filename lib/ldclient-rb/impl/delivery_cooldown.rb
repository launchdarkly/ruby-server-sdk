require "ldclient-rb/impl/util"

require "monitor"

module LaunchDarkly
  module Impl
    #
    # Identifies the span between cooldown-window boundaries in which a delivery was dispatched; a
    # window token stops being current when a window opens or ends. The dispatcher obtains one from
    # {DeliveryCooldownTracker#begin_delivery} when it hands a payload off for delivery and presents
    # it with the delivery's outcome; the tracker ignores outcomes whose window token is no longer
    # current. A nil window token is never current, so an unstamped payload cannot pass for a live
    # delivery.
    #
    # @private
    #
    class WindowToken
      # @return [Integer]
      attr_reader :generation

      # @param generation [Integer]
      def initialize(generation)
        @generation = generation
      end
    end

    #
    # Decides when analytics event delivery is in a cooldown window after an unexpected failure, so
    # that a condition such as an invalid SDK key backs delivery off instead of permanently disabling
    # it.
    #
    # Every delivery outcome is reported together with the {WindowToken} issued when that delivery
    # was dispatched. A window token stops being current when a window opens or ends, which confines
    # window and ladder movement to actual probes even with concurrent deliveries straddling a window
    # boundary. A stale outcome can still do one thing: a failure breaks the consecutive-success
    # streak regardless of which round dispatched it, since a real failure makes the successes around
    # it non-consecutive. A stale success, by contrast, counts for nothing.
    #
    # The windows are not floored at the flush interval: delivery is attempted only when a flush
    # occurs (scheduled, manual, or at shutdown), and in-window flushes of any kind make no attempt,
    # so a window shorter than the flush interval cannot make the processor try faster while failing
    # than while healthy.
    #
    # The tracker is pure state: it starts no tasks and does no I/O or logging. Deliveries are
    # dispatched from the event dispatcher's thread while their outcomes arrive on flush worker
    # threads, so every method holds the tracker's lock. The lock is re-entrant because the methods
    # call one another.
    #
    # @private
    #
    class DeliveryCooldownTracker
      # The first window's length, in seconds.
      INITIAL_WINDOW = 5 * 60

      # The longest window, in seconds.
      MAX_WINDOW = 60 * 60

      # How many deliveries in a row must succeed before the window ladder starts over.
      RESET_THRESHOLD = 2

      # Past this many doublings the window is always clamped to the ceiling, so the exponent is capped
      # rather than computing ever larger powers of two.
      MAX_WINDOW_DOUBLINGS = 16
      private_constant :MAX_WINDOW_DOUBLINGS

      MONOTONIC_CLOCK = -> { Impl::Util.monotonic_seconds }
      private_constant :MONOTONIC_CLOCK

      #
      # @param clock [#call] returns monotonic seconds; only tests pass a value
      #
      def initialize(clock: MONOTONIC_CLOCK)
        @clock = clock
        @lock = Monitor.new
        @attempts = 0
        @consecutive_successes = 0
        @window_end = nil
        @epoch = 0
        @warned_this_window = false
      end

      #
      # @return [Boolean] true if a cooldown window is in effect
      #
      def in_cooldown?
        @lock.synchronize do
          !@window_end.nil? && @clock.call < @window_end
        end
      end

      #
      # @return [WindowToken] the window token that a delivery dispatched now must present with its
      #   outcome
      #
      def begin_delivery
        @lock.synchronize do
          WindowToken.new(@epoch + 1)
        end
      end

      #
      # Returns the window token for a delivery dispatched now, or nil if a cooldown window is in
      # effect. The check and the window token issue are one atomic step, so a window cannot open in
      # between: a delivery either sees the window, or carries a window token that the window's
      # opening made stale.
      #
      # @return [WindowToken, nil]
      #
      def begin_delivery_unless_in_cooldown
        @lock.synchronize do
          in_cooldown? ? nil : begin_delivery
        end
      end

      #
      # Returns true at most once per window, for the caller to make the first discard of each
      # window more prominent than the rest. The check-and-set runs under the same lock that opens
      # and arms windows.
      #
      # @return [Boolean]
      #
      def take_discard_warning
        @lock.synchronize do
          return false if @warned_this_window
          @warned_this_window = true
          true
        end
      end

      #
      # @return [Numeric] how much of the current window is left, in seconds, or zero outside a window
      #
      def remaining
        @lock.synchronize do
          return 0 if @window_end.nil?
          left = @window_end - @clock.call
          left > 0 ? left : 0
        end
      end

      #
      # Records a successful delivery. The retry state resets only after {RESET_THRESHOLD}
      # consecutive successes. Stale outcomes, and outcomes arriving while a window is open, update
      # nothing.
      #
      # @param window_token [WindowToken, nil] the window token issued when this delivery was
      #   dispatched
      # @return [Boolean] true when this success is the probe that ended a window (the first success
      #   after the window elapsed), so the caller can log the resumption
      #
      def record_success(window_token)
        @lock.synchronize do
          return false unless current?(window_token)
          return false if in_cooldown? # defensive: a current window token cannot originate inside a window
          resumed = false
          unless @window_end.nil?
            @window_end = nil
            resumed = true
            # The probe ends the window: the window tokens previously given out go stale.
            @epoch += 1
          end
          @consecutive_successes += 1
          @attempts = 0 if @consecutive_successes >= RESET_THRESHOLD
          resumed
        end
      end

      #
      # Records a delivery failure that was not unexpected. It breaks the consecutive-success streak,
      # even on a stale window token, but never opens or lengthens a window. Unstamped outcomes
      # update nothing.
      #
      # @param window_token [WindowToken, nil] the window token issued when this delivery was
      #   dispatched
      #
      def record_failure(window_token)
        @lock.synchronize do
          return if window_token.nil? # unstamped: not the outcome of a real delivery
          # A real failure breaks the streak regardless of its era: the reset threshold counts
          # consecutive successful deliveries, and a failure between two successes makes them
          # non-consecutive no matter which round dispatched it.
          @consecutive_successes = 0
          return unless current?(window_token)
          return if in_cooldown? # defensive: a current window token cannot originate inside a window
          unless @window_end.nil?
            # A probe that fails recoverably still ends the window: clear it so a later success is
            # not misreported as the resumption.
            @window_end = nil
            @epoch += 1
          end
        end
      end

      #
      # Records a delivery failure classified as unexpected. It opens a window that doubles from
      # {INITIAL_WINDOW} up to {MAX_WINDOW} per failed probe. A stale window token still breaks the
      # consecutive-success streak but never opens or steps a window, so one incident's concurrent
      # failures step the ladder only once. Unstamped outcomes update nothing.
      #
      # @param window_token [WindowToken, nil] the window token issued when this delivery was
      #   dispatched
      # @return [Numeric] the length in seconds of the newly opened window, or zero if no window was
      #   opened
      #
      def record_unexpected_failure(window_token)
        @lock.synchronize do
          return 0 if window_token.nil? # unstamped: not the outcome of a real delivery
          # See record_failure: a real failure breaks the streak regardless of its era.
          @consecutive_successes = 0
          return 0 unless current?(window_token)
          return 0 if in_cooldown? # defensive: a current window token cannot originate inside a window
          @attempts += 1
          @epoch += 1
          @warned_this_window = false
          exponent = @attempts - 1
          window = exponent < MAX_WINDOW_DOUBLINGS ? [INITIAL_WINDOW * (2**exponent), MAX_WINDOW].min : MAX_WINDOW
          @window_end = @clock.call + window
          window
        end
      end

      private def current?(window_token)
        !window_token.nil? && window_token.generation == @epoch + 1
      end
    end
  end
end
