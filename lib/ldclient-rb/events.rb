require "ldclient-rb/impl/context_filter"
require "ldclient-rb/impl/delivery_cooldown"
require "ldclient-rb/impl/diagnostic_events"
require "ldclient-rb/impl/event_sender"
require "ldclient-rb/impl/event_summarizer"
require "ldclient-rb/impl/event_types"
require "ldclient-rb/impl/non_blocking_thread_pool"
require "ldclient-rb/impl/simple_lru_cache"
require "ldclient-rb/impl/util"

require "concurrent"
require "concurrent/atomics"
require "concurrent/executors"
require "thread"
require "time"

#
# Analytics event processing in the SDK involves several components. The purpose of this design is to
# minimize overhead on the application threads that are generating analytics events.
#
# EventProcessor receives an analytics event from the SDK client, on an application thread. It places
# the event in a bounded queue, the "inbox", and immediately returns.
#
# On a separate worker thread, EventDispatcher consumes events from the inbox. These are considered
# "input events" because they may or may not actually be sent to LaunchDarkly; most flag evaluation
# events are not sent, but are counted and the counters become part of a single summary event.
# EventDispatcher updates those counters, creates "index" events for any contexts that have not been seen
# recently, and places any events that will be sent to LaunchDarkly into the "outbox" queue.
#
# When it is time to flush events to LaunchDarkly, the contents of the outbox are handed off to
# another worker thread which sends the HTTP request.
#

module LaunchDarkly
  module EventProcessorMethods
    def record_eval_event(
      context,
      key,
      version = nil,
      variation = nil,
      value = nil,
      reason = nil,
      default = nil,
      track_events = false,
      debug_until = nil,
      prereq_of = nil,
      sampling_ratio = nil,
      exclude_from_summaries = false,
      override_affected = false
    )
    end

    def record_identify_event(context)
    end

    def record_custom_event(
      context,
      key,
      data = nil,
      metric_value = nil
    )
    end

    def record_migration_op_event(event)
    end

    #
    # Tells the event processor that all pending analytics events should be delivered as soon as possible.
    #
    # When the LaunchDarkly client generates analytics events (from {LaunchDarkly::LDClient#variation},
    # {LaunchDarkly::LDClient#variation_detail}, {LaunchDarkly::LDClient#identify}, or
    # {LaunchDarkly::LDClient#track}), they are queued on a worker thread. The event thread normally
    # sends all queued events to LaunchDarkly at regular intervals, controlled by the
    # {LaunchDarkly::Config#flush_interval} option. Calling `flush` triggers a send without waiting
    # for the next interval.
    #
    # Flushing is asynchronous, so this method will return before it is complete. However, if you
    # call {LaunchDarkly::LDClient#close}, events are guaranteed to be sent before that method returns.
    #
    def flush
    end

    def stop
    end
  end

  MAX_FLUSH_WORKERS = 5
  private_constant :MAX_FLUSH_WORKERS

  # @api private
  class NullEventProcessor
    include EventProcessorMethods
  end

  # @api private
  class FlushMessage
  end

  # @api private
  class FlushContextsMessage
  end

  # @api private
  class DiagnosticEventMessage
  end

  # @api private
  class SynchronousMessage
    def initialize
      @reply = Concurrent::Semaphore.new(0)
    end

    def completed
      @reply.release
    end

    def wait_for_completion
      @reply.acquire
    end
  end

  # @api private
  class TestSyncMessage < SynchronousMessage
  end

  # @api private
  class StopMessage < SynchronousMessage
  end

  # @api private
  class EventProcessor
    include EventProcessorMethods

    def initialize(sdk_key, config, client = nil, diagnostic_accumulator = nil, test_properties = nil)
      raise ArgumentError, "sdk_key must not be nil" if sdk_key.nil?  # see LDClient constructor comment on sdk_key
      @logger = config.logger
      @inbox = SizedQueue.new(config.capacity < 100 ? 100 : config.capacity)
      @flush_task = Concurrent::TimerTask.new(execution_interval: config.flush_interval) do
        post_to_inbox(FlushMessage.new)
      end
      @flush_task.execute
      @contexts_flush_task = Concurrent::TimerTask.new(execution_interval: config.context_keys_flush_interval) do
        post_to_inbox(FlushContextsMessage.new)
      end
      @contexts_flush_task.execute
      if !diagnostic_accumulator.nil?
        interval = test_properties && test_properties.has_key?(:diagnostic_recording_interval) ?
          test_properties[:diagnostic_recording_interval] :
          config.diagnostic_recording_interval
        @diagnostic_event_task = Concurrent::TimerTask.new(execution_interval: interval) do
          post_to_inbox(DiagnosticEventMessage.new)
        end
        @diagnostic_event_task.execute
      else
        @diagnostic_event_task = nil
      end
      @stopped = Concurrent::AtomicBoolean.new(false)
      @inbox_full = Concurrent::AtomicBoolean.new(false)

      event_sender = (test_properties || {})[:event_sender] ||
        Impl::EventSender.new(sdk_key, config)

      @timestamp_fn = (test_properties || {})[:timestamp_fn] || proc { Impl::Util.current_time_millis }
      @omit_anonymous_contexts = config.omit_anonymous_contexts

      # Only tests pass a cooldown tracker, to control its clock.
      cooldown = (test_properties || {})[:cooldown]

      EventDispatcher.new(@inbox, sdk_key, config, diagnostic_accumulator, event_sender, cooldown)
    end

    def record_eval_event(
      context,
      key,
      version = nil,
      variation = nil,
      value = nil,
      reason = nil,
      default = nil,
      track_events = false,
      debug_until = nil,
      prereq_of = nil,
      sampling_ratio = nil,
      exclude_from_summaries = false,
      override_affected = false
    )
      post_to_inbox(LaunchDarkly::Impl::EvalEvent.new(timestamp, context, key, version, variation, value, reason,
        default, track_events, debug_until, prereq_of, sampling_ratio, exclude_from_summaries, override_affected))
    end

    def record_identify_event(context)
      target_context = !@omit_anonymous_contexts ? context : context.without_anonymous_contexts
      post_to_inbox(LaunchDarkly::Impl::IdentifyEvent.new(timestamp, target_context)) if target_context.valid?
    end

    def record_custom_event(context, key, data = nil, metric_value = nil)
      if metric_value.is_a?(Float) && !metric_value.finite?
        # NaN and +/-Infinity cannot be serialized to JSON; sending them would make the whole
        # batch fail to serialize and drop every other event in it.
        @logger.warn { "[LDClient] Custom event '#{key}' has a non-finite metric value (#{metric_value}); the event will be dropped" }
        return
      end

      post_to_inbox(LaunchDarkly::Impl::CustomEvent.new(timestamp, context, key, data, metric_value))
    end

    def record_migration_op_event(event)
      post_to_inbox(event)
    end

    def flush
      # flush is done asynchronously
      post_to_inbox(FlushMessage.new)
    end

    def stop
      # final shutdown, which includes a final flush, is done synchronously
      if @stopped.make_true
        @flush_task.shutdown
        @contexts_flush_task.shutdown
        @diagnostic_event_task.shutdown unless @diagnostic_event_task.nil?
        # Note that here we are not calling post_to_inbox, because we *do* want to wait if the inbox
        # is full; an orderly shutdown can't happen unless these messages are received.
        @inbox << FlushMessage.new
        stop_msg = StopMessage.new
        @inbox << stop_msg
        stop_msg.wait_for_completion
      end
    end

    # exposed only for testing
    def wait_until_inactive
      sync_msg = TestSyncMessage.new
      @inbox << sync_msg
      sync_msg.wait_for_completion
    end

    private def timestamp
      @timestamp_fn.call()
    end

    private def post_to_inbox(message)
      begin
        @inbox.push(message, non_block=true)
      rescue ThreadError
        # If the inbox is full, it means the EventDispatcher thread is seriously backed up with not-yet-processed
        # events. This is unlikely, but if it happens, it means the application is probably doing a ton of flag
        # evaluations across many threads-- so if we wait for a space in the inbox, we risk a very serious slowdown
        # of the app. To avoid that, we'll just drop the event. The log warning about this will only be shown once.
        if @inbox_full.make_true
          @logger.warn { "[LDClient] Events are being produced faster than they can be processed; some events will be dropped" }
        end
      end
    end
  end

  # @api private
  class EventDispatcher
    def initialize(inbox, sdk_key, config, diagnostic_accumulator, event_sender, cooldown = nil)
      # passed so that a flush worker thread can ask the main loop to forget the context keys.
      @inbox = inbox
      @sdk_key = sdk_key
      @config = config
      @diagnostic_accumulator = diagnostic_accumulator
      @event_sender = event_sender
      @sampler = LaunchDarkly::Impl::Sampler.new(Random.new)
      @cooldown = cooldown || Impl::DeliveryCooldownTracker.new

      @context_keys = Impl::SimpleLRUCacheSet.new(config.context_keys_capacity)
      # Set when a request to forget the context keys could not be posted to a full inbox; the main
      # loop then forgets them before it handles its next message.
      @context_keys_clear_pending = Concurrent::AtomicBoolean.new(false)
      @formatter = EventOutputFormatter.new(config)
      @last_known_past_time = Concurrent::AtomicReference.new(0)
      @deduplicated_contexts = 0
      @events_in_last_batch = 0

      outbox = EventBuffer.new(config.capacity, config.logger)
      flush_workers = Impl::NonBlockingThreadPool.new(MAX_FLUSH_WORKERS, 'LD/EventDispatcher/FlushWorkers')

      if !@diagnostic_accumulator.nil?
        diagnostic_event_workers = Impl::NonBlockingThreadPool.new(1, 'LD/EventDispatcher/DiagnosticEventWorkers')
        init_event = @diagnostic_accumulator.create_init_event(config)
        send_diagnostic_event(init_event, diagnostic_event_workers)
      else
        diagnostic_event_workers = nil
      end

      Thread.new { main_loop(inbox, outbox, flush_workers, diagnostic_event_workers) }.name = "LD/EventDispatcher#main_loop"
    end

    private

    def main_loop(inbox, outbox, flush_workers, diagnostic_event_workers)
      running = true
      while running do
        begin
          message = inbox.pop
          @context_keys.clear if @context_keys_clear_pending.make_false
          case message
          when FlushMessage
            trigger_flush(outbox, flush_workers)
          when FlushContextsMessage
            @context_keys.clear
          when DiagnosticEventMessage
            send_and_reset_diagnostics(outbox, diagnostic_event_workers)
          when TestSyncMessage
            synchronize_for_testing(flush_workers, diagnostic_event_workers)
            message.completed
          when StopMessage
            do_shutdown(flush_workers, diagnostic_event_workers)
            running = false
            message.completed
          else
            dispatch_event(message, outbox)
          end
        rescue => e
          Impl::Util.log_exception(@config.logger, "Unexpected error in event processor", e)
        end
      end
    end

    def do_shutdown(flush_workers, diagnostic_event_workers)
      flush_workers.shutdown
      flush_workers.wait_for_termination
      unless diagnostic_event_workers.nil?
        diagnostic_event_workers.shutdown
        diagnostic_event_workers.wait_for_termination
      end
      @event_sender.stop if @event_sender.respond_to?(:stop)
    end

    def synchronize_for_testing(flush_workers, diagnostic_event_workers)
      # Used only by unit tests. Wait until all active flush workers have finished.
      flush_workers.wait_all
      diagnostic_event_workers.wait_all unless diagnostic_event_workers.nil?
    end

    def dispatch_event(event, outbox)
      # A migration op event carries its full context but takes no part in context deduplication:
      # it emits no index event and does not mark its context as seen, so a later feature or custom
      # event for the context still introduces it, even if this event is sampled out.
      if event.is_a?(LaunchDarkly::Impl::MigrationOpEvent)
        outbox.add_event(event) if @sampler.sample(event.sampling_ratio.nil? ? 1 : event.sampling_ratio)
        return
      end

      # Always record the event in the summary.
      outbox.add_to_summary(event) unless event.exclude_from_summaries

      # Decide whether to add the event to the payload. Feature events may be added twice, once for
      # the event (if tracked) and once for debugging.
      will_add_full_event = false
      debug_event = nil
      if event.is_a?(LaunchDarkly::Impl::EvalEvent)
        # An override-affected evaluation appears only in the summary counters. It produces no
        # individual feature event and no debug event, whatever the flag's configuration requests.
        will_add_full_event = event.track_events && !event.override_affected
        if !event.override_affected && should_debug_event(event)
          debug_event = LaunchDarkly::Impl::DebugEvent.new(event)
        end
      else
        will_add_full_event = true
      end

      get_indexable_context(event) do |ctx|
        outbox.add_event(LaunchDarkly::Impl::IndexEvent.new(event.timestamp, ctx))
      end

      outbox.add_event(event) if will_add_full_event && @sampler.sample(event.sampling_ratio.nil? ? 1 : event.sampling_ratio)
      outbox.add_event(debug_event) if !debug_event.nil? && @sampler.sample(event.sampling_ratio.nil? ? 1 : event.sampling_ratio)
    end

    private def get_indexable_context(event, &block)
      return if event.context.nil?

      context = !@config.omit_anonymous_contexts ? event.context : event.context.without_anonymous_contexts
      return unless context.valid?

      # An identify event never produces an index event, so seeing a context again
      # through identify is not a deduplication. It still marks the context as seen.
      is_identify = event.is_a?(LaunchDarkly::Impl::IdentifyEvent)
      return if notice_context(context, !is_identify)
      return if is_identify

      yield context unless block.nil?
    end

    #
    # Add to the set of contexts we've noticed, and return true if the context
    # was already known to us. Only events that can produce an index event count
    # as deduplications; pass false for identify events.
    # @param context [LaunchDarkly::LDContext]
    # @param counts_deduplication [Boolean]
    # @return [Boolean]
    #
    def notice_context(context, counts_deduplication)
      known = @context_keys.add(context.fully_qualified_key)
      return known unless counts_deduplication

      @deduplicated_contexts += 1 if known
      known
    end

    def should_debug_event(event)
      debug_until = event.debug_until
      if !debug_until.nil?
        last_past = @last_known_past_time.value
        debug_until > last_past && debug_until > Impl::Util.current_time_millis
      else
        false
      end
    end

    def trigger_flush(outbox, flush_workers)
      window_token = @cooldown.begin_delivery_unless_in_cooldown
      if window_token.nil?
        discard_payload_in_cooldown(outbox)
        return
      end

      payload = outbox.get_payload
      if !payload.events.empty? || !payload.summary.counters.empty?
        count = payload.events.length + (payload.summary.counters.empty? ? 0 : 1)
        @events_in_last_batch = count
        # If all available worker threads are busy, success will be false and no job will be queued.
        success = flush_workers.post do
          result = nil
          begin
            events_out = @formatter.make_output_events(payload.events, payload.summary)
            result = @event_sender.send_event_data(events_out.to_json, "#{events_out.length} events", false)
          rescue => e
            Impl::Util.log_exception(@config.logger, "Unexpected error in event processor", e)
          end
          begin
            handle_result(result, window_token)
          rescue => e
            Impl::Util.log_exception(@config.logger, "Unexpected error in event processor while handling an event delivery result", e)
          end
        end
        outbox.clear if success # Reset our internal state, these events now belong to the flush worker
      else
        @events_in_last_batch = 0
      end
    end

    # While a window is open, a flush of any kind is a no-op that behaves exactly as if the batch
    # had been sent and the service had refused it: the buffered events are disposed of, and any
    # context introductions they carried are forgotten so a later payload can introduce those
    # contexts again. Only the network attempt and the serialization work are skipped.
    def discard_payload_in_cooldown(outbox)
      # No batch reached the service, so the diagnostic batch-size stat must not report one.
      @events_in_last_batch = 0
      payload = outbox.get_payload
      return if payload.events.empty? && payload.summary.counters.empty?

      outbox.clear
      count = payload.events.length + (payload.summary.counters.empty? ? 0 : 1)
      if payload.events.any? { |e| e.is_a?(LaunchDarkly::Impl::IndexEvent) || e.is_a?(LaunchDarkly::Impl::IdentifyEvent) }
        @context_keys.clear
      end
      remaining = [1, @cooldown.remaining.ceil].max
      message = "[LDClient] Discarded #{count} events: event delivery is cooling down for another #{remaining} seconds"
      if @cooldown.take_discard_warning
        @config.logger.warn { message }
      else
        @config.logger.debug { message }
      end
    end

    #
    # Records the outcome of an analytics event delivery. This runs on a flush worker thread.
    #
    # @param result [LaunchDarkly::Impl::EventSenderResult, nil] the delivery's result, or nil if
    #   the payload could not be formatted or sent
    # @param window_token [LaunchDarkly::Impl::WindowToken] the window token issued when the
    #   delivery was dispatched
    #
    def handle_result(result, window_token)
      if result.nil?
        # The batch was not delivered, and nothing indicates the service refused it, so this is an
        # ordinary failure: it breaks the success streak but opens no window.
        @cooldown.record_failure(window_token)
      elsif result.success
        @config.logger.info { "[LDClient] Event delivery resumed after cooldown" } if @cooldown.record_success(window_token)
        unless result.time_from_server.nil?
          @last_known_past_time.value = (result.time_from_server.to_f * 1000).to_i
        end
      elsif result.unexpected_failure
        note_unexpected_failure(window_token)
      else
        @cooldown.record_failure(window_token)
      end
    end

    def note_unexpected_failure(window_token)
      window = @cooldown.record_unexpected_failure(window_token)
      return unless window > 0

      @config.logger.error { "[LDClient] Event delivery failed with an unexpected error; event delivery will not be attempted for the next #{window.round} seconds" }
      # The refused batch may have carried the only introductions of its contexts, so forget every
      # context key; later payloads then introduce those contexts again.
      request_context_keys_flush
    end

    #
    # Asks the main loop to forget every context key, without blocking. Outcomes arrive on a flush
    # worker thread, while the context keys belong to the main loop.
    #
    def request_context_keys_flush
      @inbox.push(FlushContextsMessage.new, true)
    rescue ThreadError
      @context_keys_clear_pending.make_true
      @config.logger.debug { "[LDClient] Event processor inbox is full; context keys will be forgotten before the next message is handled instead" }
    end

    def send_and_reset_diagnostics(outbox, diagnostic_event_workers)
      return if @diagnostic_accumulator.nil?
      dropped_count = outbox.get_and_clear_dropped_count
      event = @diagnostic_accumulator.create_periodic_event_and_reset(dropped_count, @deduplicated_contexts, @events_in_last_batch)
      @deduplicated_contexts = 0
      @events_in_last_batch = 0
      send_diagnostic_event(event, diagnostic_event_workers)
    end

    def send_diagnostic_event(event, diagnostic_event_workers)
      return if diagnostic_event_workers.nil?
      uri = URI(@config.events_uri + "/diagnostic")
      diagnostic_event_workers.post do
        begin
          @event_sender.send_event_data(event.to_json, "diagnostic event", true)
        rescue => e
          Impl::Util.log_exception(@config.logger, "Unexpected error in event processor", e)
        end
      end
    end
  end

  # @api private
  FlushPayload = Struct.new(:events, :summary)

  # @api private
  class EventBuffer
    def initialize(capacity, logger)
      @capacity = capacity
      @logger = logger
      @capacity_exceeded = false
      @dropped_events = 0
      @events = []
      @summarizer = LaunchDarkly::Impl::EventSummarizer.new
    end

    def add_event(event)
      if @events.length < @capacity
        @events.push(event)
        @capacity_exceeded = false
      else
        @dropped_events += 1
        unless @capacity_exceeded
          @capacity_exceeded = true
          @logger.warn { "[LDClient] Exceeded event queue capacity. Increase capacity to avoid dropping events." }
        end
      end
    end

    def add_to_summary(event)
      @summarizer.summarize_event(event)
    end

    def get_payload
      FlushPayload.new(@events, @summarizer.snapshot)
    end

    def get_and_clear_dropped_count
      ret = @dropped_events
      @dropped_events = 0
      ret
    end

    def clear
      @events = []
      @summarizer.clear
    end
  end

  # @api private
  class EventOutputFormatter
    FEATURE_KIND = 'feature'
    IDENTIFY_KIND = 'identify'
    CUSTOM_KIND = 'custom'
    INDEX_KIND = 'index'
    DEBUG_KIND = 'debug'
    MIGRATION_OP_KIND = 'migration_op'
    SUMMARY_KIND = 'summary'

    def initialize(config)
      @context_filter = LaunchDarkly::Impl::ContextFilter.new(config.all_attributes_private, config.private_attributes, config.logger)
    end

    # Transforms events into the format used for event sending.
    def make_output_events(events, summary)
      events_out = events.map { |e| make_output_event(e) }
      unless summary.counters.empty?
        events_out.push(make_summary_event(summary))
      end
      events_out
    end

    private def make_output_event(event)
      case event

      when LaunchDarkly::Impl::EvalEvent
        out = {
          kind: FEATURE_KIND,
          creationDate: event.timestamp,
          key: event.key,
          value: event.value,
        }

        out[:default] = event.default unless event.default.nil?
        out[:variation] = event.variation unless event.variation.nil?
        out[:version] = event.version unless event.version.nil?
        out[:prereqOf] = event.prereq_of unless event.prereq_of.nil?
        out[:context] = @context_filter.filter_redact_anonymous(event.context)
        out[:reason] = event.reason unless event.reason.nil?

        out

      when LaunchDarkly::Impl::MigrationOpEvent
        out = {
          kind: MIGRATION_OP_KIND,
          creationDate: event.timestamp,
          context: @context_filter.filter_redact_anonymous(event.context),
          operation: event.operation.to_s,
          evaluation: {
            key: event.key,
            value: event.evaluation.value,
            reason: event.evaluation.reason,
          },
        }

        out[:evaluation][:version] = event.version unless event.version.nil?
        out[:evaluation][:default] = event.default unless event.default.nil?
        out[:evaluation][:variation] = event.evaluation.variation_index unless event.evaluation.variation_index.nil?
        out[:samplingRatio] = event.sampling_ratio unless event.sampling_ratio.nil? || event.sampling_ratio == 1

        measurements = []

        unless event.invoked.empty?
          measurements << {
            "key": "invoked",
            "values": event.invoked.map { |origin| [origin, true] }.to_h,
          }
        end

        unless event.consistency_check.nil?
          measurement = {
            "key": "consistent",
            "value": event.consistency_check,
          }

          unless event.consistency_check_ratio.nil? || event.consistency_check_ratio == 1
            measurement[:samplingRatio] = event.consistency_check_ratio
          end

          measurements << measurement
        end


        unless event.latencies.empty?
          measurements << {
            "key": "latency_ms",
            "values": event.latencies,
          }
        end

        unless event.errors.empty?
          measurements << {
            "key": "error",
            "values": event.errors.map { |origin| [origin, true] }.to_h,
          }
        end
        out[:measurements] = measurements unless measurements.empty?

        out

      when LaunchDarkly::Impl::IdentifyEvent
        {
          kind: IDENTIFY_KIND,
          creationDate: event.timestamp,
          key: event.context.fully_qualified_key,
          context: @context_filter.filter(event.context),
        }

      when LaunchDarkly::Impl::CustomEvent
        out = {
          kind: CUSTOM_KIND,
          creationDate: event.timestamp,
          key: event.key,
        }
        out[:data] = event.data unless event.data.nil?
        out[:context] = @context_filter.filter_redact_anonymous(event.context)
        out[:metricValue] = event.metric_value unless event.metric_value.nil?
        out

      when LaunchDarkly::Impl::IndexEvent
        {
          kind: INDEX_KIND,
          creationDate: event.timestamp,
          context: @context_filter.filter(event.context),
        }

      when LaunchDarkly::Impl::DebugEvent
        original = event.eval_event
        out = {
          kind: DEBUG_KIND,
          creationDate: original.timestamp,
          key: original.key,
          context: @context_filter.filter(original.context),
          value: original.value,
        }
        out[:default] = original.default unless original.default.nil?
        out[:variation] = original.variation unless original.variation.nil?
        out[:version] = original.version unless original.version.nil?
        out[:prereqOf] = original.prereq_of unless original.prereq_of.nil?
        out[:reason] = original.reason unless original.reason.nil?
        out

      else
        nil
      end
    end

    # Transforms the summary data into the format used for event sending.
    private def make_summary_event(summary)
      flags = {}
      summary.counters.each do |flagKey, flagInfo|
        counters = []
        flagInfo.versions.each do |version, variations|
          variations.each do |variation, counters_by_marker|
            counters_by_marker.each do |override_affected, counter|
              c = {
                value: counter.value,
                count: counter.count,
              }
              c[:variation] = variation unless variation.nil?
              if version.nil?
                c[:unknown] = true
              else
                c[:version] = version
              end
              # The marker is present only for override-affected counters, like the unknown marker.
              c[:overrideAffected] = true if override_affected
              counters.push(c)
            end
          end
        end
        flags[flagKey] = { default: flagInfo.default, counters: counters, contextKinds: flagInfo.context_kinds.to_a }
      end
      {
        kind: SUMMARY_KIND,
        startDate: summary[:start_date],
        endDate: summary[:end_date],
        features: flags,
      }
    end
  end
end
