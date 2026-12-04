# frozen_string_literal: true

require "spec_helper"
require "aws-sdk-dynamodb"
require "ldclient-rb/impl/data_store"
require "ldclient-rb/impl/integrations/dynamodb_impl"

# These specs use the AWS SDK's stubbed client, so they run without a DynamoDB instance.
module LaunchDarkly
  module Impl
    module Integrations
      module DynamoDB
        describe DynamoDBUtil do
          let(:table) { "test-table" }

          # The client's own retries are turned off, so every attempt the specs count is one that
          # DynamoDBUtil made.
          let(:client) do
            Aws::DynamoDB::Client.new(
              stub_responses: true,
              region: "us-east-1",
              credentials: Aws::Credentials.new("key", "secret"),
              retry_limit: 0
            )
          end

          # The request batches the client received, as arrays of item keys.
          let(:batches) { [] }

          before do
            allow(DynamoDBUtil).to receive(:sleep)
          end

          def put(key)
            { put_request: { item: { "namespace" => "ns", "key" => key } } }
          end

          # By the time a stub sees the request, the client has marshalled each attribute value
          # into its wire form ({ s: "a" }).
          def key_of(request)
            key = request[:put_request][:item]["key"]
            key.is_a?(Hash) ? key[:s] : key
          end

          def keys_of(requests)
            requests.map { |r| key_of(r) }
          end

          # Each response is either an array of keys to report as unprocessed, or an error code.
          def stub_batch_writes(*responses)
            client.stub_responses(:batch_write_item, lambda { |context|
              batches << keys_of(context.params[:request_items][table])
              response = responses.length > 1 ? responses.shift : responses.first
              if response.is_a?(String)
                response
              else
                # Stubbed responses take plain attribute values, not the wire form.
                unprocessed = keys_of(context.params[:request_items][table]).select { |k| response.include?(k) }
                { unprocessed_items: unprocessed.empty? ? {} : { table => unprocessed.map { |k| put(k) } } }
              end
            })
          end

          it "retries only the items DynamoDB returned as unprocessed" do
            stub_batch_writes(%w[b], [])

            DynamoDBUtil.batch_write_requests(client, table, [put("a"), put("b"), put("c")])

            expect(batches).to eq([%w[a b c], %w[b]])
          end

          it "finishes retrying a batch before writing the next one" do
            keys = (1..30).map { |i| "k#{i}" }
            stub_batch_writes(%w[k3], [], [])

            DynamoDBUtil.batch_write_requests(client, table, keys.map { |k| put(k) })

            expect(batches).to eq([keys[0, 25], %w[k3], keys[25, 5]])
          end

          it "retries a batch that DynamoDB rejects for exceeding provisioned throughput" do
            stub_batch_writes("ProvisionedThroughputExceededException", [])

            DynamoDBUtil.batch_write_requests(client, table, [put("a")])

            expect(batches).to eq([%w[a], %w[a]])
          end

          it "raises when items remain unprocessed after the retries" do
            stub_batch_writes(%w[a])

            expect {
              DynamoDBUtil.batch_write_requests(client, table, [put("a")])
            }.to raise_error(/1 unprocessed item\(s\)/)
            expect(batches.length).to eq(DynamoDBUtil::MAX_UNPROCESSED_RETRIES + 1)
          end

          it "raises the throughput error when the last retry is also rejected" do
            stub_batch_writes("ProvisionedThroughputExceededException")

            expect {
              DynamoDBUtil.batch_write_requests(client, table, [put("a")])
            }.to raise_error(Aws::DynamoDB::Errors::ProvisionedThroughputExceededException)
            expect(batches.length).to eq(DynamoDBUtil::MAX_UNPROCESSED_RETRIES + 1)
          end

          it "does not retry other errors" do
            stub_batch_writes("ValidationException")

            expect {
              DynamoDBUtil.batch_write_requests(client, table, [put("a")])
            }.to raise_error(Aws::DynamoDB::Errors::ValidationException)
            expect(batches.length).to eq(1)
          end

          it "backs off between retries with a capped delay" do
            delays = []
            allow(DynamoDBUtil).to receive(:sleep) { |d| delays << d }
            stub_batch_writes(%w[a])

            expect {
              DynamoDBUtil.batch_write_requests(client, table, [put("a")])
            }.to raise_error(/unprocessed/)

            expect(delays.length).to eq(DynamoDBUtil::MAX_UNPROCESSED_RETRIES)
            expect(delays.first).to be_between(0.05, 0.1)
            expect(delays.max).to be <= DynamoDBUtil::UNPROCESSED_RETRY_MAX_DELAY
          end
        end

        describe DynamoDBFeatureStoreCore do
          it "fails init instead of reporting success when writes stay unprocessed" do
            allow(DynamoDBUtil).to receive(:sleep)
            client = Aws::DynamoDB::Client.new(
              stub_responses: true,
              region: "us-east-1",
              credentials: Aws::Credentials.new("key", "secret"),
              retry_limit: 0
            )
            client.stub_responses(:query, { items: [] })
            client.stub_responses(:batch_write_item, {
              unprocessed_items: { "test-table" => [{ put_request: { item: { "namespace" => "features", "key" => "flag" } } }] },
            })
            core = DynamoDBFeatureStoreCore.new("test-table", { existing_client: client, logger: $null_log })
            flag = { key: "flag", version: 1 }

            expect {
              core.init_internal({ LaunchDarkly::Impl::DataStore::FEATURES => { flag: flag }, LaunchDarkly::Impl::DataStore::SEGMENTS => {} })
            }.to raise_error(/unprocessed/)
          end
        end
      end
    end
  end
end
