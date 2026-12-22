# frozen_string_literal: true

require "spec_helper"
require "aws-sdk-dynamodb"
require "ldclient-rb/impl/integrations/dynamodb_impl"

# These specs use the AWS SDK's stubbed client, so they run without a DynamoDB instance.
module LaunchDarkly
  module Impl
    module Integrations
      module DynamoDB
        describe "DynamoDB batch writes" do
          let(:table) { "test-table" }

          # The client's own retries are turned off, so each call that the specs count is one that the
          # store made.
          let(:client) do
            Aws::DynamoDB::Client.new(
              stub_responses: true,
              region: "us-east-1",
              credentials: Aws::Credentials.new("key", "secret"),
              retry_limit: 0
            )
          end

          # The batches the client received. Each request is a string such as "put features:flag".
          let(:batches) { [] }

          # The items written with put_item, as "namespace:key" strings.
          let(:single_puts) { [] }

          def put(key)
            { put_request: { item: { "namespace" => "ns", "key" => key } } }
          end

          # By the time a stub sees the request, the client has marshalled each attribute value into its
          # wire form ({ s: "a" }).
          def wire_key(attrs)
            "#{attrs['namespace'][:s]}:#{attrs['key'][:s]}"
          end

          def describe_request(request)
            if request[:put_request]
              "put #{wire_key(request[:put_request][:item])}"
            else
              "delete #{wire_key(request[:delete_request][:key])}"
            end
          end

          # Each response is an array of "namespace:key" strings to report as unprocessed, or an error
          # code. The last response repeats.
          def stub_batch_writes(*responses)
            client.stub_responses(:batch_write_item, lambda { |context|
              requests = context.params[:request_items][table]
              batches << requests.map { |r| describe_request(r) }
              response = responses.length > 1 ? responses.shift : responses.first
              next response if response.is_a?(String)

              unprocessed = requests.select { |r| response.include?(describe_request(r).split(" ").last) }
              # Stubbed responses take plain attribute values, not the wire form.
              plain = unprocessed.map do |r|
                ns, key = describe_request(r).split(" ").last.split(":", 2)
                { put_request: { item: { "namespace" => ns, "key" => key } } }
              end
              { unprocessed_items: plain.empty? ? {} : { table => plain } }
            })
            client.stub_responses(:put_item, lambda { |context|
              single_puts << wire_key(context.params[:item])
              {}
            })
          end

          describe DynamoDBUtil do
            it "raises when DynamoDB returns unprocessed items" do
              stub_batch_writes(["ns:b"])

              expect {
                DynamoDBUtil.batch_write_requests(client, table, [put("a"), put("b"), put("c")])
              }.to raise_error(/did not process 1 of 3 item\(s\)/)
              expect(batches.length).to eq(1)
            end

            it "does not send later batches after a batch has unprocessed items" do
              keys = (1..30).map { |i| "k#{i}" }
              stub_batch_writes(["ns:k3"], [])

              expect {
                DynamoDBUtil.batch_write_requests(client, table, keys.map { |k| put(k) })
              }.to raise_error(/did not process/)
              expect(batches).to eq([keys[0, 25].map { |k| "put ns:#{k}" }])
            end

            it "lets a provisioned throughput error propagate without another attempt" do
              stub_batch_writes("ProvisionedThroughputExceededException", [])

              expect {
                DynamoDBUtil.batch_write_requests(client, table, [put("a")])
              }.to raise_error(Aws::DynamoDB::Errors::ProvisionedThroughputExceededException)
              expect(batches.length).to eq(1)
            end
          end

          describe DynamoDBFeatureStoreCore do
            let(:core) { DynamoDBFeatureStoreCore.new(table, { existing_client: client, logger: $null_log }) }
            let(:all_data) do
              {
                LaunchDarkly::Interfaces::DataStore::FEATURES => {
                  flag: LaunchDarkly::Interfaces::DataStore::SerializedItemDescriptor.new(
                    version: 1, deleted: false, serialized_item: '{"key":"flag","version":1}'
                  ),
                },
                LaunchDarkly::Interfaces::DataStore::SEGMENTS => {},
              }
            end

            before do
              client.stub_responses(:query, { items: [] })
            end

            # Every item that DynamoDB stored with a batch write, which is each put that it did not
            # return as unprocessed.
            def processed_puts(unprocessed)
              batches.flatten.select { |r| r.start_with?("put ") }.map { |r| r.split(" ").last } - unprocessed
            end

            it "does not write $inited when a data batch has unprocessed items" do
              stub_batch_writes(["features:flag"])

              expect { core.init(all_data) }.to raise_error(/did not process/)
              expect(processed_puts(["features:flag"])).not_to include("$inited:$inited")
              expect(single_puts).to be_empty
            end

            it "writes $inited on its own after the data" do
              stub_batch_writes([])

              core.init(all_data)

              expect(batches).to eq([["put features:flag"]])
              expect(single_puts).to eq(["$inited:$inited"])
            end
          end
        end
      end
    end
  end
end
