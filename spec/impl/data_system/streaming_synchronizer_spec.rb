# frozen_string_literal: true

require "spec_helper"
require "http_util"
require "ldclient-rb/impl/data_system/streaming"
require "ldclient-rb/interfaces"
require "json"

module LaunchDarkly
  module Impl
    module DataSystem
      RSpec.describe StreamingDataSource do
        let(:logger) { double("Logger", info: nil, warn: nil, error: nil, debug: nil) }
        let(:sdk_key) { "test-sdk-key" }
        let(:config) do
          double(
            "Config",
            logger: logger,
            stream_uri: "https://stream.example.com",
            payload_filter_key: nil,
            socket_factory: nil,
            initial_reconnect_delay: 1,
            instance_id: nil
          )
        end

        # Mock SSE event
        class MockSSEEvent
          attr_reader :type, :data

          def initialize(type, data = nil)
            @type = type
            @data = data
          end
        end

        describe '#process_message' do
          let(:synchronizer) { LaunchDarkly::DataSystem::StreamingDataSourceBuilder.new.build(sdk_key, config) }
          let(:change_set_builder) { LaunchDarkly::Interfaces::DataSystem::ChangeSetBuilder.new }
          let(:envid) { nil }

          it "ignores unknown events" do
            event = MockSSEEvent.new(:unknown_type, "{}")
            update = synchronizer.send(:process_message, event, change_set_builder, envid)
            expect(update).to be_nil
          end

          it "ignores heartbeat events" do
            event = MockSSEEvent.new(LaunchDarkly::Interfaces::DataSystem::EventName::HEARTBEAT)
            update = synchronizer.send(:process_message, event, change_set_builder, envid)
            expect(update).to be_nil
          end

          it "handles no changes (TRANSFER_NONE)" do
            server_intent = LaunchDarkly::Interfaces::DataSystem::ServerIntent.new(
              payload: LaunchDarkly::Interfaces::DataSystem::Payload.new(
                id: "id",
                target: 300,
                code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_NONE,
                reason: "up-to-date"
              )
            )

            event = MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::SERVER_INTENT,
              JSON.generate(server_intent.to_h)
            )

            update = synchronizer.send(:process_message, event, change_set_builder, envid)
            expect(update).not_to be_nil
            expect(update.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            expect(update.error).to be_nil
            expect(update.fallback_to_fdv1).to eq(false)
            expect(update.environment_id).to be_nil
            expect(update.change_set).to be_nil
          end

          it "handles empty changeset" do
            server_intent = LaunchDarkly::Interfaces::DataSystem::ServerIntent.new(
              payload: LaunchDarkly::Interfaces::DataSystem::Payload.new(
                id: "id",
                target: 300,
                code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
                reason: "cant-catchup"
              )
            )
            selector = LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "p:SOMETHING:300", version: 300)

            # Process server intent
            event1 = MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::SERVER_INTENT,
              JSON.generate(server_intent.to_h)
            )
            synchronizer.send(:process_message, event1, change_set_builder, envid)

            # Process payload transferred
            event2 = MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::PAYLOAD_TRANSFERRED,
              JSON.generate(selector.to_h)
            )
            update = synchronizer.send(:process_message, event2, change_set_builder, envid)

            expect(update).not_to be_nil
            expect(update.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            expect(update.error).to be_nil
            expect(update.fallback_to_fdv1).to eq(false)
            expect(update.environment_id).to be_nil
            expect(update.change_set).not_to be_nil
            expect(update.change_set.changes.length).to eq(0)
            expect(update.change_set.selector).not_to be_nil
            expect(update.change_set.selector.version).to eq(300)
            expect(update.change_set.selector.state).to eq("p:SOMETHING:300")
            expect(update.change_set.intent_code).to eq(LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL)
          end

          it "handles put objects" do
            server_intent = LaunchDarkly::Interfaces::DataSystem::ServerIntent.new(
              payload: LaunchDarkly::Interfaces::DataSystem::Payload.new(
                id: "id",
                target: 300,
                code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
                reason: "cant-catchup"
              )
            )
            put = LaunchDarkly::Impl::DataSystem::ProtocolV2::PutObject.new(
              version: 100,
              kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
              key: "flagkey",
              object: { key: "flagkey" }
            )
            selector = LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "p:SOMETHING:300", version: 300)

            # Process server intent
            event1 = MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::SERVER_INTENT,
              JSON.generate(server_intent.to_h)
            )
            synchronizer.send(:process_message, event1, change_set_builder, envid)

            # Process put
            event2 = MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::PUT_OBJECT,
              JSON.generate(put.to_h)
            )
            synchronizer.send(:process_message, event2, change_set_builder, envid)

            # Process payload transferred
            event3 = MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::PAYLOAD_TRANSFERRED,
              JSON.generate(selector.to_h)
            )
            update = synchronizer.send(:process_message, event3, change_set_builder, envid)

            expect(update).not_to be_nil
            expect(update.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            expect(update.error).to be_nil
            expect(update.fallback_to_fdv1).to eq(false)
            expect(update.environment_id).to be_nil
            expect(update.change_set).not_to be_nil
            expect(update.change_set.changes.length).to eq(1)
            expect(update.change_set.changes[0].action).to eq(LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT)
            expect(update.change_set.changes[0].kind).to eq(LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG)
            expect(update.change_set.changes[0].key).to eq(:flagkey)
            expect(update.change_set.changes[0].object).to eq({ key: "flagkey" })
            expect(update.change_set.changes[0].version).to eq(100)
          end

          it "handles delete objects" do
            server_intent = LaunchDarkly::Interfaces::DataSystem::ServerIntent.new(
              payload: LaunchDarkly::Interfaces::DataSystem::Payload.new(
                id: "id",
                target: 300,
                code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
                reason: "cant-catchup"
              )
            )
            delete_object = LaunchDarkly::Impl::DataSystem::ProtocolV2::DeleteObject.new(
              version: 101,
              kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
              key: "flagkey"
            )
            selector = LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "p:SOMETHING:300", version: 300)

            # Process server intent
            event1 = MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::SERVER_INTENT,
              JSON.generate(server_intent.to_h)
            )
            synchronizer.send(:process_message, event1, change_set_builder, envid)

            # Process delete
            event2 = MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::DELETE_OBJECT,
              JSON.generate(delete_object.to_h)
            )
            synchronizer.send(:process_message, event2, change_set_builder, envid)

            # Process payload transferred
            event3 = MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::PAYLOAD_TRANSFERRED,
              JSON.generate(selector.to_h)
            )
            update = synchronizer.send(:process_message, event3, change_set_builder, envid)

            expect(update).not_to be_nil
            expect(update.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            expect(update.error).to be_nil
            expect(update.fallback_to_fdv1).to eq(false)
            expect(update.environment_id).to be_nil
            expect(update.change_set).not_to be_nil
            expect(update.change_set.changes.length).to eq(1)
            expect(update.change_set.changes[0].action).to eq(LaunchDarkly::Interfaces::DataSystem::ChangeType::DELETE)
            expect(update.change_set.changes[0].kind).to eq(LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG)
            expect(update.change_set.changes[0].key).to eq(:flagkey)
            expect(update.change_set.changes[0].version).to eq(101)
          end

          it "ignores put and delete objects of unknown kinds" do
            server_intent = LaunchDarkly::Interfaces::DataSystem::ServerIntent.new(
              payload: LaunchDarkly::Interfaces::DataSystem::Payload.new(
                id: "id",
                target: 300,
                code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
                reason: "cant-catchup"
              )
            )
            known_put = LaunchDarkly::Impl::DataSystem::ProtocolV2::PutObject.new(
              version: 100,
              kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
              key: "flagkey",
              object: { key: "flagkey" }
            )
            unknown_put = LaunchDarkly::Impl::DataSystem::ProtocolV2::PutObject.new(
              version: 100,
              kind: "some-future-kind",
              key: "otherkey",
              object: { foo: 1 }
            )
            unknown_delete = LaunchDarkly::Impl::DataSystem::ProtocolV2::DeleteObject.new(
              version: 101,
              kind: "some-future-kind",
              key: "otherkey"
            )
            known_delete = LaunchDarkly::Impl::DataSystem::ProtocolV2::DeleteObject.new(
              version: 101,
              kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::SEGMENT,
              key: "segmentkey"
            )
            selector = LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "p:SOMETHING:300", version: 300)

            expect(logger).not_to receive(:warn)
            expect(logger).not_to receive(:error)

            # Process a payload that mixes known and unknown object kinds
            synchronizer.send(:process_message, MockSSEEvent.new(LaunchDarkly::Interfaces::DataSystem::EventName::SERVER_INTENT, JSON.generate(server_intent.to_h)),
change_set_builder, envid)
            [known_put, unknown_put].each do |put|
              result = synchronizer.send(:process_message, MockSSEEvent.new(LaunchDarkly::Interfaces::DataSystem::EventName::PUT_OBJECT, JSON.generate(put.to_h)),
change_set_builder, envid)
              expect(result).to be_nil
            end
            [unknown_delete, known_delete].each do |delete_object|
              result = synchronizer.send(:process_message, MockSSEEvent.new(LaunchDarkly::Interfaces::DataSystem::EventName::DELETE_OBJECT, JSON.generate(delete_object.to_h)),
change_set_builder, envid)
              expect(result).to be_nil
            end
            update = synchronizer.send(:process_message, MockSSEEvent.new(LaunchDarkly::Interfaces::DataSystem::EventName::PAYLOAD_TRANSFERRED, JSON.generate(selector.to_h)),
change_set_builder, envid)

            # The payload completes as valid with only the known objects
            expect(update).not_to be_nil
            expect(update.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            expect(update.error).to be_nil
            expect(update.change_set).not_to be_nil
            expect(update.change_set.changes.length).to eq(2)
            expect(update.change_set.changes[0].action).to eq(LaunchDarkly::Interfaces::DataSystem::ChangeType::PUT)
            expect(update.change_set.changes[0].kind).to eq(LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG)
            expect(update.change_set.changes[0].key).to eq(:flagkey)
            expect(update.change_set.changes[1].action).to eq(LaunchDarkly::Interfaces::DataSystem::ChangeType::DELETE)
            expect(update.change_set.changes[1].kind).to eq(LaunchDarkly::Interfaces::DataSystem::ObjectKind::SEGMENT)
            expect(update.change_set.changes[1].key).to eq(:segmentkey)
          end

          it "rejects put and delete objects whose data is not an object" do
            [
              LaunchDarkly::Interfaces::DataSystem::EventName::PUT_OBJECT,
              LaunchDarkly::Interfaces::DataSystem::EventName::DELETE_OBJECT,
            ].each do |event_name|
              ['"x"', "[]", "null", "5"].each do |data|
                expect {
                  synchronizer.send(:process_message, MockSSEEvent.new(event_name, data), change_set_builder, envid)
                }.to raise_error(ArgumentError, "#{event_name} data must be an object")
              end
            end
          end

          it "rejects put and delete objects whose kind is not a string" do
            [
              LaunchDarkly::Interfaces::DataSystem::EventName::PUT_OBJECT,
              LaunchDarkly::Interfaces::DataSystem::EventName::DELETE_OBJECT,
            ].each do |event_name|
              object_field = event_name == LaunchDarkly::Interfaces::DataSystem::EventName::PUT_OBJECT ? ',"object":{}' : ""
              ["", '"kind":null,', '"kind":5,', '"kind":["flag"],'].each do |kind_field|
                data = '{' + kind_field + '"key":"flagkey","version":100' + object_field + '}'
                expect {
                  synchronizer.send(:process_message, MockSSEEvent.new(event_name, data), change_set_builder, envid)
                }.to raise_error(ArgumentError, "#{event_name} kind must be a string")
              end
            end
          end

          it "swallows goodbye events" do
            server_intent = LaunchDarkly::Interfaces::DataSystem::ServerIntent.new(
              payload: LaunchDarkly::Interfaces::DataSystem::Payload.new(
                id: "id",
                target: 300,
                code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
                reason: "cant-catchup"
              )
            )
            goodbye = LaunchDarkly::Impl::DataSystem::ProtocolV2::Goodbye.new(
              reason: "test reason"
            )
            selector = LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "p:SOMETHING:300", version: 300)

            # Process server intent
            event1 = MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::SERVER_INTENT,
              JSON.generate(server_intent.to_h)
            )
            synchronizer.send(:process_message, event1, change_set_builder, envid)

            # Process goodbye (should be ignored)
            event2 = MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::GOODBYE,
              JSON.generate(goodbye.to_h)
            )
            result = synchronizer.send(:process_message, event2, change_set_builder, envid)
            expect(result).to be_nil

            # Process payload transferred
            event3 = MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::PAYLOAD_TRANSFERRED,
              JSON.generate(selector.to_h)
            )
            update = synchronizer.send(:process_message, event3, change_set_builder, envid)

            expect(update).not_to be_nil
            expect(update.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            expect(update.change_set).not_to be_nil
            expect(update.change_set.changes.length).to eq(0)
          end

          it "reports a goodbye with protocolFallbackTTL as a directive with its TTL" do
            # A goodbye that carries a 60-second Fallback TTL.
            event = MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::GOODBYE,
              JSON.generate({ reason: "fdv1", protocolFallbackTTL: 60 })
            )

            # Process the goodbye.
            update = synchronizer.send(:process_message, event, change_set_builder, envid)

            # The update reports the directive and its TTL.
            expect(update.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
            expect(update.fallback_to_fdv1).to be true
            expect(update.fallback_ttl).to eq(60)
          end

          it "reports a goodbye with a non-numeric protocolFallbackTTL as a directive with no TTL" do
            # A goodbye whose Fallback TTL is not a number.
            event = MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::GOODBYE,
              JSON.generate({ reason: "fdv1", protocolFallbackTTL: "soon" })
            )

            # Process the goodbye.
            update = synchronizer.send(:process_message, event, change_set_builder, envid)

            # The update reports the directive without a TTL.
            expect(update.fallback_to_fdv1).to be true
            expect(update.fallback_ttl).to be_nil
          end

          it "error event resets changeset builder" do
            server_intent = LaunchDarkly::Interfaces::DataSystem::ServerIntent.new(
              payload: LaunchDarkly::Interfaces::DataSystem::Payload.new(
                id: "id",
                target: 300,
                code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
                reason: "cant-catchup"
              )
            )
            put = LaunchDarkly::Impl::DataSystem::ProtocolV2::PutObject.new(
              version: 100,
              kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
              key: "flagkey",
              object: { key: "flagkey" }
            )
            error = LaunchDarkly::Impl::DataSystem::ProtocolV2::Error.new(
              payload_id: "p:SOMETHING:300",
              reason: "test reason"
            )
            delete_object = LaunchDarkly::Impl::DataSystem::ProtocolV2::DeleteObject.new(
              version: 101,
              kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
              key: "flagkey"
            )
            selector = LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "p:SOMETHING:300", version: 300)

            # Process server intent
            synchronizer.send(:process_message, MockSSEEvent.new(LaunchDarkly::Interfaces::DataSystem::EventName::SERVER_INTENT, JSON.generate(server_intent.to_h)),
change_set_builder, envid)

            # Process put (should be reset by error)
            synchronizer.send(:process_message, MockSSEEvent.new(LaunchDarkly::Interfaces::DataSystem::EventName::PUT_OBJECT, JSON.generate(put.to_h)), change_set_builder, envid)

            # Process error (resets builder)
            synchronizer.send(:process_message, MockSSEEvent.new(LaunchDarkly::Interfaces::DataSystem::EventName::ERROR, JSON.generate(error.to_h)), change_set_builder, envid)

            # Process delete (after reset)
            synchronizer.send(:process_message, MockSSEEvent.new(LaunchDarkly::Interfaces::DataSystem::EventName::DELETE_OBJECT, JSON.generate(delete_object.to_h)),
change_set_builder, envid)

            # Process payload transferred
            update = synchronizer.send(:process_message, MockSSEEvent.new(LaunchDarkly::Interfaces::DataSystem::EventName::PAYLOAD_TRANSFERRED, JSON.generate(selector.to_h)),
change_set_builder, envid)

            expect(update).not_to be_nil
            expect(update.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            expect(update.change_set).not_to be_nil
            # Only delete should be in the changeset (put was reset by error)
            expect(update.change_set.changes.length).to eq(1)
            expect(update.change_set.changes[0].action).to eq(LaunchDarkly::Interfaces::DataSystem::ChangeType::DELETE)
          end

          it "stamps fallback_to_fdv1 on a TRANSFER_NONE update when the directive is pending" do
            server_intent = LaunchDarkly::Interfaces::DataSystem::ServerIntent.new(
              payload: LaunchDarkly::Interfaces::DataSystem::Payload.new(
                id: "id",
                target: 300,
                code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_NONE,
                reason: "up-to-date"
              )
            )
            event = MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::SERVER_INTENT,
              JSON.generate(server_intent.to_h)
            )

            update = synchronizer.send(:process_message, event, change_set_builder, envid, fdv1_fallback_pending: true)

            expect(update.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            expect(update.fallback_to_fdv1).to eq(true)
          end

          it "stamps fallback_to_fdv1 on a PAYLOAD_TRANSFERRED update when the directive is pending" do
            server_intent = LaunchDarkly::Interfaces::DataSystem::ServerIntent.new(
              payload: LaunchDarkly::Interfaces::DataSystem::Payload.new(
                id: "id",
                target: 300,
                code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_FULL,
                reason: "cant-catchup"
              )
            )
            selector = LaunchDarkly::Interfaces::DataSystem::Selector.new(state: "p:SOMETHING:300", version: 300)

            synchronizer.send(:process_message, MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::SERVER_INTENT,
              JSON.generate(server_intent.to_h)
            ), change_set_builder, envid)
            update = synchronizer.send(:process_message, MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::PAYLOAD_TRANSFERRED,
              JSON.generate(selector.to_h)
            ), change_set_builder, envid, fdv1_fallback_pending: true)

            expect(update.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
            expect(update.fallback_to_fdv1).to eq(true)
            expect(update.change_set).not_to be_nil
          end

          it "reports a pending directive with its TTL on a goodbye without protocolFallbackTTL" do
            # A goodbye without a directive of its own.
            event = MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::GOODBYE,
              JSON.generate({ reason: "shutdown" })
            )

            # Process the goodbye while a directive with a 120-second TTL is pending.
            update = synchronizer.send(:process_message, event, change_set_builder, envid, fdv1_fallback_pending: true, fdv1_fallback_ttl: 120)

            # The update reports the pending directive and its TTL.
            expect(update.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
            expect(update.fallback_to_fdv1).to be true
            expect(update.fallback_ttl).to eq(120)
          end

          it "reports the TTL of a goodbye's own directive instead of a pending directive's TTL" do
            # A goodbye that carries a 60-second Fallback TTL.
            event = MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::GOODBYE,
              JSON.generate({ reason: "fdv1", protocolFallbackTTL: 60 })
            )

            # Process the goodbye while a directive with a 120-second TTL is pending.
            update = synchronizer.send(:process_message, event, change_set_builder, envid, fdv1_fallback_pending: true, fdv1_fallback_ttl: 120)

            # The update reports the goodbye's TTL.
            expect(update.fallback_to_fdv1).to be true
            expect(update.fallback_ttl).to eq(60)
          end

          it "does not stamp fallback_to_fdv1 on intermediate (non-payload-completing) events" do
            # The directive is only meaningful once it can ride along on a result that
            # the consumer can act on. PUT_OBJECT, DELETE_OBJECT, ERROR don't
            # produce Updates -- intermediate events return nil even when the directive is
            # pending. The signal arrives with the next payload-completing event or goodbye.
            put = LaunchDarkly::Impl::DataSystem::ProtocolV2::PutObject.new(
              version: 100,
              kind: LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
              key: "flagkey",
              object: { key: "flagkey" }
            )
            event = MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::PUT_OBJECT,
              JSON.generate(put.to_h)
            )

            update = synchronizer.send(:process_message, event, change_set_builder, envid, fdv1_fallback_pending: true)

            expect(update).to be_nil
          end
        end

        describe '#handle_error' do
          let(:synchronizer) { LaunchDarkly::DataSystem::StreamingDataSourceBuilder.new.build(sdk_key, config) }

          it "reports a server-initiated stream close as a network error" do
            expect(logger).to receive(:warn)

            update = synchronizer.send(:handle_error, SSE::Errors::StreamClosedByServerError.new, "env-abc", false)

            expect(update.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
            expect(update.error.kind).to eq(LaunchDarkly::Interfaces::DataSource::ErrorInfo::NETWORK_ERROR)
            expect(update.environment_id).to eq("env-abc")
          end
        end

        describe '#sync' do
          let(:config) { LaunchDarkly::Config.new(logger: $null_log) }
          let(:synchronizer) { LaunchDarkly::DataSystem::StreamingDataSourceBuilder.new.build(sdk_key, config) }

          # A server intent that says the data is up to date.
          let(:up_to_date) do
            MockSSEEvent.new(
              LaunchDarkly::Interfaces::DataSystem::EventName::SERVER_INTENT,
              JSON.generate(
                LaunchDarkly::Interfaces::DataSystem::ServerIntent.new(
                  payload: LaunchDarkly::Interfaces::DataSystem::Payload.new(
                    id: "id",
                    target: 300,
                    code: LaunchDarkly::Interfaces::DataSystem::IntentCode::TRANSFER_NONE,
                    reason: "up-to-date"
                  )
                ).to_h
              )
            )
          end

          # Replaces the SSE client with a double.
          def with_handlers(synchronizer, updates)
            handlers = {}
            registered = Concurrent::Event.new
            connection = double("connection")
            # Records each handler that sync registers on the connection.
            %i[on_connect on_event on_error query_params].each do |name|
              allow(connection).to receive(name) { |&block| handlers[name] = block }
            end
            allow(SSE::Client).to receive(:new) do |_uri, **_opts, &block|
              block.call(connection)
              registered.set
              double("SSE::Client", close: nil)
            end

            # Runs sync on a thread, because sync blocks until the synchronizer stops.
            thread = Thread.new { synchronizer.sync(double("SelectorStore")) { |update| updates.update(update) } }
            registered.wait(1)
            begin
              # Yields the recorded handlers, and the thread that runs sync.
              yield handlers, thread
            ensure
              synchronizer.stop
              thread.join(1)
            end
          end

          it "reports an unexpected failure and ends sync on an unexpected status" do
            updates = ListenerSpy.new

            with_handlers(synchronizer, updates) do |handlers, thread|
              # The stream connection gets a 401.
              handlers[:on_error].call(SSE::Errors::HTTPStatusError.new(401, "Unauthorized", {}))

              # Sync returns within a second, without a stop.
              expect(thread.join(1)).not_to be_nil

              # Sync yielded only one update.
              expect(updates.statuses.length).to eq(1)

              # The update reports the 401 as an unexpected failure.
              failed = updates.statuses[0]
              expect(failed.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
              expect(failed.unexpected_failure).to be true
              expect(failed.error.kind).to eq(LaunchDarkly::Interfaces::DataSource::ErrorInfo::ERROR_RESPONSE)
              expect(failed.error.status_code).to eq(401)
            end
          end

          it "reports both an unexpected failure and the fallback directive, and ends sync" do
            updates = ListenerSpy.new

            with_handlers(synchronizer, updates) do |handlers, thread|
              # The stream connection gets a 401 that carries the fallback directive.
              handlers[:on_error].call(SSE::Errors::HTTPStatusError.new(401, "Unauthorized", { LD_FD_FALLBACK_HEADER => "true" }))

              # Sync returns within a second, without a stop.
              expect(thread.join(1)).not_to be_nil

              # Sync yielded only one update.
              expect(updates.statuses.length).to eq(1)

              # The update reports both the unexpected failure and the directive.
              failed = updates.statuses[0]
              expect(failed.state).to eq(LaunchDarkly::Interfaces::DataSource::Status::INTERRUPTED)
              expect(failed.unexpected_failure).to be true
              expect(failed.fallback_to_fdv1).to be true
            end
          end

          it "reports the Fallback TTL of a directive in the connection headers" do
            updates = ListenerSpy.new

            with_handlers(synchronizer, updates) do |handlers, _thread|
              # The stream connects with the directive and a 120-second TTL, then delivers the server intent.
              handlers[:on_connect].call({ LD_FD_FALLBACK_HEADER => "true", LD_FD_FALLBACK_TTL_HEADER => "120" })
              handlers[:on_event].call(up_to_date)

              # Wait for the update.
              statuses = updates.wait_for_count(1)

              # The update carries the directive and its TTL.
              expect(statuses[0].fallback_to_fdv1).to be true
              expect(statuses[0].fallback_ttl).to eq(120)
            end
          end

          it "reports the Fallback TTL of a directive in an error response's headers" do
            updates = ListenerSpy.new

            with_handlers(synchronizer, updates) do |handlers, _thread|
              # The stream connection gets a 503 that carries the directive with a 120-second TTL.
              handlers[:on_error].call(SSE::Errors::HTTPStatusError.new(503, "Unavailable", { LD_FD_FALLBACK_HEADER => "true", LD_FD_FALLBACK_TTL_HEADER => "120" }))

              # Wait for the update.
              statuses = updates.wait_for_count(1)

              # The update carries the directive and its TTL.
              expect(statuses[0].fallback_to_fdv1).to be true
              expect(statuses[0].fallback_ttl).to eq(120)
            end
          end

          it "does not record a successful stream init for a goodbye directive" do
            diagnostic_accumulator = double("DiagnosticAccumulator")
            # The stream init must not be recorded.
            expect(diagnostic_accumulator).not_to receive(:record_stream_init)
            synchronizer.set_diagnostic_accumulator(diagnostic_accumulator)
            updates = ListenerSpy.new

            with_handlers(synchronizer, updates) do |handlers, _thread|
              # The first event on the stream is a goodbye that carries the directive.
              handlers[:on_event].call(
                MockSSEEvent.new(LaunchDarkly::Interfaces::DataSystem::EventName::GOODBYE, JSON.generate({ reason: "fdv1", protocolFallbackTTL: 60 }))
              )

              # The goodbye was handled, and reported the directive.
              expect(updates.statuses.map(&:fallback_to_fdv1)).to eq([true])
            end
          end

          it "reports the reset threshold once the stream has been healthy for the reset interval" do
            stub_const("LaunchDarkly::Impl::RetryState::STREAMING_RESET_INTERVAL", 0.1)
            updates = ListenerSpy.new

            with_handlers(synchronizer, updates) do |handlers, _thread|
              # The stream delivers the server intent, and then nothing else.
              handlers[:on_event].call(up_to_date)

              # Sync yields a second update after the reset interval.
              statuses = updates.wait_for_count(2)
              expect(statuses.length).to eq(2)

              # The first update does not report the reset threshold.
              expect(statuses[0].reset_threshold_met).to be false

              # The second update reports the reset threshold, with no change set.
              expect(statuses[1].state).to eq(LaunchDarkly::Interfaces::DataSource::Status::VALID)
              expect(statuses[1].reset_threshold_met).to be true
              expect(statuses[1].change_set).to be_nil
            end
          end

          it "measures the reset interval again after a failure" do
            stub_const("LaunchDarkly::Impl::RetryState::STREAMING_RESET_INTERVAL", 0.2)
            updates = ListenerSpy.new

            with_handlers(synchronizer, updates) do |handlers, _thread|
              # The stream delivers the server intent, and fails halfway through the reset interval.
              handlers[:on_event].call(up_to_date)
              sleep 0.1
              handlers[:on_error].call(SSE::Errors::StreamClosedByServerError.new)

              # The new stream delivers the server intent, and then nothing else.
              handlers[:on_event].call(up_to_date)
              restarted_at = Impl::Util.monotonic_seconds

              # Sync yields a fourth update.
              statuses = updates.wait_for_count(4)
              expect(statuses.length).to eq(4)

              # The fourth update reports the reset threshold a full interval after the new stream's server intent.
              expect(statuses[3].reset_threshold_met).to be true
              expect(Impl::Util.monotonic_seconds - restarted_at).to be >= 0.2
            end
          end
        end

        describe 'SSE client options' do
          let(:config) { LaunchDarkly::Config.new(logger: $null_log) }

          def captured_sse_options(synchronizer)
            captured = nil
            allow(SSE::Client).to receive(:new) do |_uri, **opts|
              captured = opts
              double("SSE::Client", close: nil)
            end

            # Stop first so that sync returns as soon as it creates the client.
            synchronizer.stop
            synchronizer.sync(double("SelectorStore"))
            captured
          end

          it "passes the default connect timeout" do
            synchronizer = LaunchDarkly::DataSystem::StreamingDataSourceBuilder.new.build(sdk_key, config)
            opts = captured_sse_options(synchronizer)
            expect(opts[:connect_timeout]).to eq(HttpConfigOptions::DEFAULT_CONNECT_TIMEOUT)
          end

          it "passes a configured connect timeout" do
            synchronizer = LaunchDarkly::DataSystem::StreamingDataSourceBuilder.new.connect_timeout(0.5).build(sdk_key, config)
            opts = captured_sse_options(synchronizer)
            expect(opts[:connect_timeout]).to eq(0.5)
          end

          it "passes the configured client options" do
            socket_factory = Object.new
            synchronizer = LaunchDarkly::DataSystem::StreamingDataSourceBuilder.new
              .socket_factory(socket_factory)
              .initial_reconnect_delay(3)
              .build(sdk_key, config)
            opts = captured_sse_options(synchronizer)
            expect(opts).to eq(
              headers: Impl::Util.default_http_headers(sdk_key, config),
              read_timeout: STREAM_READ_TIMEOUT,
              connect_timeout: HttpConfigOptions::DEFAULT_CONNECT_TIMEOUT,
              logger: $null_log,
              socket_factory: socket_factory,
              reconnect_time: 3
            )
          end

          it "abandons a connect attempt after the connect timeout" do
            socket_factory = HangingSocketFactory.new
            synchronizer = LaunchDarkly::DataSystem::StreamingDataSourceBuilder.new
              .base_uri("http://stream.example.com")
              .connect_timeout(0.2)
              .socket_factory(socket_factory)
              .build(sdk_key, config)
            selector_store = Struct.new(:selector).new(nil)

            sync_thread = Thread.new { synchronizer.sync(selector_store) { |_update| } }
            begin
              # Without the connect timeout, the attempt blocks for the SSE client default of 10 seconds.
              blocked = socket_factory.first_blocked_duration(3)
              expect(blocked).not_to be_nil
              expect(blocked).to be < 1
            ensure
              synchronizer.stop
              sync_thread.join(5)
            end
          end
        end

        describe 'diagnostic event recording' do
          let(:synchronizer) { LaunchDarkly::DataSystem::StreamingDataSourceBuilder.new.build(sdk_key, config) }

          it "logs successful connection when diagnostic_accumulator is provided" do
            diagnostic_accumulator = double("DiagnosticAccumulator")
            expect(diagnostic_accumulator).to receive(:record_stream_init).with(
              kind_of(Integer),
              false,
              kind_of(Integer)
            )

            synchronizer.set_diagnostic_accumulator(diagnostic_accumulator)
            synchronizer.send(:log_connection_started)
            synchronizer.send(:log_connection_result, true)
          end

          it "logs failed connection when diagnostic_accumulator is provided" do
            diagnostic_accumulator = double("DiagnosticAccumulator")
            expect(diagnostic_accumulator).to receive(:record_stream_init).with(
              kind_of(Integer),
              true,
              kind_of(Integer)
            )

            synchronizer.set_diagnostic_accumulator(diagnostic_accumulator)
            synchronizer.send(:log_connection_started)
            synchronizer.send(:log_connection_result, false)
          end

          it "logs connection metrics with correct timestamp and duration" do
            diagnostic_accumulator = double("DiagnosticAccumulator")

            synchronizer.set_diagnostic_accumulator(diagnostic_accumulator)

            expect(diagnostic_accumulator).to receive(:record_stream_init) do |timestamp, failed, duration|
              expect(timestamp).to be_a(Integer)
              expect(timestamp).to be > 0
              expect(failed).to eq(false)
              expect(duration).to be_a(Integer)
              expect(duration).to be >= 0
            end

            synchronizer.send(:log_connection_started)
            sleep(0.01) # Small delay to ensure measurable duration
            synchronizer.send(:log_connection_result, true)
          end

          it "measures duration on the monotonic clock, unaffected by wall-clock steps" do
            diagnostic_accumulator = double("DiagnosticAccumulator")

            synchronizer.set_diagnostic_accumulator(diagnostic_accumulator)

            expect(diagnostic_accumulator).to receive(:record_stream_init) do |_timestamp, _failed, duration|
              # A backward wall-clock step used to produce a negative duration here.
              expect(duration).to be >= 0
              expect(duration).to be < 1000
            end

            synchronizer.send(:log_connection_started)
            Timecop.freeze(Time.now - 120) do
              synchronizer.send(:log_connection_result, true)
            end
          end

          it "only logs once per connection attempt" do
            diagnostic_accumulator = double("DiagnosticAccumulator")
            expect(diagnostic_accumulator).to receive(:record_stream_init).once

            synchronizer.set_diagnostic_accumulator(diagnostic_accumulator)
            synchronizer.send(:log_connection_started)
            synchronizer.send(:log_connection_result, true)

            # Second call should not record again (no new connection_started)
            synchronizer.send(:log_connection_result, true)
          end

          it "does not log when diagnostic_accumulator is not set" do
            # Should not raise an error
            expect { synchronizer.send(:log_connection_started) }.not_to raise_error
            expect { synchronizer.send(:log_connection_result, true) }.not_to raise_error
          end

          it "does not log when connection was not started" do
            diagnostic_accumulator = double("DiagnosticAccumulator")
            expect(diagnostic_accumulator).not_to receive(:record_stream_init)

            synchronizer.set_diagnostic_accumulator(diagnostic_accumulator)
            # Call log_connection_result without log_connection_started
            synchronizer.send(:log_connection_result, true)
          end
        end
      end
    end
  end
end
