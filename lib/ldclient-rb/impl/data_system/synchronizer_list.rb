# frozen_string_literal: true

require "ldclient-rb/impl/retry_state"
require "ldclient-rb/impl/util"

module LaunchDarkly
  module Impl
    module DataSystem
      #
      # The configured synchronizers in preference order, their parking state, and which one is current. Use it from one thread only.
      #
      # @private
      #
      class SynchronizerList
        # The wait after a park before another synchronizer starts, in seconds, before jitter.
        FAILOVER_DELAY = 1.0

        #
        # One configured synchronizer and its parking state.
        #
        # @private
        #
        class Slot
          attr_reader :builder

          # True when the slot may not be selected: the FDv1 fallback before a directive, the others during one.
          attr_accessor :excluded

          # The monotonic time at which the synchronizer stops being parked, or nil if it is not parked.
          attr_accessor :unpark_time

          # The number of unexpected failures since the synchronizer last met its reset threshold.
          attr_accessor :park_count

          def initialize(builder, fdv1_fallback = false)
            @builder = builder
            @fdv1_fallback = fdv1_fallback
            @excluded = fdv1_fallback
            @unpark_time = nil
            @park_count = 0
          end

          def fdv1_fallback?
            @fdv1_fallback
          end

          # @return [Boolean] true if the synchronizer may be selected: it is neither excluded nor parked
          def eligible?
            !@excluded && @unpark_time.nil?
          end
        end

        #
        # @param builders [Array] the builders of the configured synchronizers, in preference order
        # @param fdv1_builder [Object, nil] the builder of the FDv1 fallback synchronizer, if there is one
        #
        def initialize(builders, fdv1_builder = nil)
          @slots = builders.map { |builder| Slot.new(builder) }
          @slots << Slot.new(fdv1_builder, true) unless fdv1_builder.nil?
          # The index of the current synchronizer, or -1 if there is none.
          @current = -1
          # The monotonic time at which the fallback to FDv1 ends, or nil if no fallback is in effect.
          @fdv1_fallback_until = nil
        end

        # @return [Integer] the index of the current synchronizer, or -1 if there is none
        def current_index
          @current
        end

        # @return [Object] the builder of the current synchronizer
        def current_builder
          @slots[@current].builder
        end

        # Clears the current synchronizer, so that {#next} selects the most-preferred eligible one.
        def reset
          @current = -1
        end

        #
        # Makes the first eligible synchronizer after the current one current, wrapping around to the start of the list.
        #
        # @return [Boolean] false, with no current synchronizer, if none is eligible
        #
        def next
          unpark_expired
          (1..@slots.length).each do |offset|
            index = (@current + offset) % @slots.length
            if @slots[index].eligible?
              @current = index
              return true
            end
          end
          @current = -1
          false
        end

        #
        # Parks the current synchronizer after an unexpected failure.
        #
        # @return [Float] the delay until it unparks, in seconds
        #
        def park_current
          slot = @slots[@current]
          slot.park_count += 1
          delay = RetryState.backoff_delay(RetryState::EXTENDED_INITIAL_DELAY, RetryState::EXTENDED_CEILING_DELAY, slot.park_count)
          slot.unpark_time = Impl::Util.monotonic_seconds + delay
          delay
        end

        # Clears the current synchronizer's park count, after it meets its reset threshold.
        def reset_current_park_count
          @slots[@current].park_count = 0
        end

        # @return [Float] the jittered wait after a park before another synchronizer starts, in seconds
        def failover_delay
          RetryState.jittered(FAILOVER_DELAY)
        end

        # @return [Float, nil] the monotonic time of the earliest unpark, or nil if no synchronizer is parked
        def earliest_unpark_time
          @slots.reject(&:excluded).map(&:unpark_time).compact.min
        end

        # @return [Float, nil] the monotonic time at which the fallback to FDv1 ends, or nil if no fallback is in effect
        def fdv1_fallback_end_time
          @fdv1_fallback_until
        end

        #
        # Makes the FDv1 fallback, if there is one, the only synchronizer that may be selected for ttl seconds. Clears the current synchronizer,
        # so that {#next} selects it.
        #
        # @param ttl [Numeric] the Fallback TTL, in seconds
        #
        def fall_back_to_fdv1(ttl)
          @slots.each { |slot| slot.excluded = !slot.fdv1_fallback? }
          @current = -1
          @fdv1_fallback_until = Impl::Util.monotonic_seconds + ttl
        end

        #
        # Sets the end of the fallback to FDv1 to ttl seconds from now, for a directive during the fallback.
        #
        # @param ttl [Numeric] the Fallback TTL, in seconds
        #
        def extend_fdv1_fallback(ttl)
          @fdv1_fallback_until = Impl::Util.monotonic_seconds + ttl
        end

        #
        # Ends the fallback to FDv1 if its end has passed, so that every synchronizer except the FDv1 fallback may be selected again.
        #
        # @return [Boolean] true if it ended the fallback
        #
        def maybe_end_fdv1_fallback
          return false if @fdv1_fallback_until.nil? || Impl::Util.monotonic_seconds < @fdv1_fallback_until

          @slots.each { |slot| slot.excluded = slot.fdv1_fallback? }
          @fdv1_fallback_until = nil
          true
        end

        # @return [Boolean] true if the list contains an FDv1 fallback synchronizer
        def has_fdv1_fallback?
          @slots.any?(&:fdv1_fallback?)
        end

        # @return [Boolean] true if the current synchronizer is the FDv1 fallback
        def current_fdv1_fallback?
          @current >= 0 && @slots[@current].fdv1_fallback?
        end

        # @return [Boolean] true if a synchronizer before the current one is eligible
        def has_more_preferred_eligible?
          unpark_expired
          @slots.take(@current).any?(&:eligible?)
        end

        # @return [Boolean] true if a synchronizer other than the current one is eligible
        def has_other_eligible?
          unpark_expired
          @slots.each_with_index.any? { |slot, index| index != @current && slot.eligible? }
        end

        # Clears the park of each synchronizer whose unpark time has passed.
        private def unpark_expired
          now = Impl::Util.monotonic_seconds
          @slots.each do |slot|
            slot.unpark_time = nil if !slot.unpark_time.nil? && now >= slot.unpark_time
          end
        end
      end
    end
  end
end
