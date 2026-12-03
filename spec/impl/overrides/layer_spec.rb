# frozen_string_literal: true

require "spec_helper"
require "model_builders"
require "ldclient-rb/impl/overrides"

module LaunchDarkly
  module Impl
    module Overrides
      describe Layer do
        let(:flag_a) { Flags.from_hash({ key: "a", version: 1, on: false, offVariation: 0, variations: ["a"] }) }
        let(:flag_b) { Flags.from_hash({ key: "b", version: 2, on: false, offVariation: 0, variations: ["b"] }) }
        let(:segment_s) { Segments.from_hash({ key: "s", version: 3, included: ["user"] }) }
        let(:top) do
          Flags.from_hash({ key: "top", version: 1, on: true, fallthrough: { variation: 0 }, offVariation: 0, variations: ["t"],
                            prerequisites: [{ key: "mid", variation: 0 }] })
        end
        let(:mid) do
          Flags.from_hash({ key: "mid", version: 1, on: true, fallthrough: { variation: 0 }, offVariation: 0, variations: ["m"],
                            rules: [{ id: "r", variation: 0, clauses: [Clauses.match_segment("seg")] }] })
        end

        subject(:layer) { Layer.new }

        def affected_by(kind, key)
          affected = Set.new
          layer.add_affected_items(affected, { kind: kind, key: key })
          affected
        end

        it "is empty when created" do
          expect(layer.empty?).to be true
          expect(layer.get(LaunchDarkly::Interfaces::DataStore::FEATURES, "a")).to be_nil
          expect(layer.all(LaunchDarkly::Interfaces::DataStore::FEATURES)).to eq({})
          expect(layer.all(LaunchDarkly::Interfaces::DataStore::SEGMENTS)).to eq({})
        end

        it "stores marked copies and leaves the caller's objects unmarked" do
          layer.set_all({ a: flag_a }, { s: segment_s })

          stored_flag = layer.get(LaunchDarkly::Interfaces::DataStore::FEATURES, "a")
          stored_segment = layer.get(LaunchDarkly::Interfaces::DataStore::SEGMENTS, :s)
          expect(stored_flag.override?).to be true
          expect(stored_segment.override?).to be true
          expect(stored_flag).to eq flag_a
          expect(stored_flag).not_to be flag_a
          expect(flag_a.override?).to be false
          expect(segment_s.override?).to be false
          expect(layer.empty?).to be false
        end

        it "reads keys given as strings or symbols" do
          layer.set_all({ a: flag_a }, {})

          expect(layer.get(LaunchDarkly::Interfaces::DataStore::FEATURES, "a")).to eq flag_a
          expect(layer.get(LaunchDarkly::Interfaces::DataStore::FEATURES, :a)).to eq flag_a
        end

        it "returns nil for a key that is not overridden and for an unknown kind" do
          layer.set_all({ a: flag_a }, {})

          expect(layer.get(LaunchDarkly::Interfaces::DataStore::FEATURES, "b")).to be_nil
          expect(layer.get(LaunchDarkly::Interfaces::DataStore::SEGMENTS, "a")).to be_nil
          expect(layer.get(LaunchDarkly::Interfaces::DataStore::DataKind.new(namespace: "other", priority: 9), "a")).to be_nil
        end

        it "replaces the whole contents on each update" do
          layer.set_all({ a: flag_a }, { s: segment_s })
          layer.set_all({ b: flag_b }, {})

          expect(layer.get(LaunchDarkly::Interfaces::DataStore::FEATURES, "a")).to be_nil
          expect(layer.get(LaunchDarkly::Interfaces::DataStore::FEATURES, "b")).to eq flag_b
          expect(layer.all(LaunchDarkly::Interfaces::DataStore::SEGMENTS)).to eq({})
        end

        it "is cleared by an empty snapshot" do
          layer.set_all({ a: flag_a }, { s: segment_s })
          layer.set_all({}, {})

          expect(layer.empty?).to be true
          expect(layer.get(LaunchDarkly::Interfaces::DataStore::FEATURES, "a")).to be_nil
        end

        it "returns the previous and the new contents from an update" do
          previous, current = layer.set_all({ a: flag_a }, {})
          expect(previous[LaunchDarkly::Interfaces::DataStore::FEATURES]).to eq({})
          expect(current[LaunchDarkly::Interfaces::DataStore::FEATURES].keys).to eq([:a])

          previous, current = layer.set_all({ b: flag_b }, { s: segment_s })
          expect(previous[LaunchDarkly::Interfaces::DataStore::FEATURES].keys).to eq([:a])
          expect(current[LaunchDarkly::Interfaces::DataStore::FEATURES].keys).to eq([:b])
          expect(current[LaunchDarkly::Interfaces::DataStore::SEGMENTS].keys).to eq([:s])
        end

        it "adds the entries that depend on an item, starting from a key given as a string or a symbol" do
          layer.set_all({ top: top, mid: mid, a: flag_a }, {})

          # The segment is not an override entry; the chain still starts from it.
          expected = Set[{ kind: LaunchDarkly::Interfaces::DataStore::SEGMENTS, key: "seg" }, { kind: LaunchDarkly::Interfaces::DataStore::FEATURES, key: "mid" },
                         { kind: LaunchDarkly::Interfaces::DataStore::FEATURES, key: "top" }]
          expect(affected_by(LaunchDarkly::Interfaces::DataStore::SEGMENTS, "seg")).to eq expected
          expect(affected_by(LaunchDarkly::Interfaces::DataStore::SEGMENTS, :seg)).to eq expected
          expect(affected_by(LaunchDarkly::Interfaces::DataStore::FEATURES, :a)).to eq Set[{ kind: LaunchDarkly::Interfaces::DataStore::FEATURES, key: "a" }]
        end

        it "rebuilds the dependency graph on each replacement" do
          layer.set_all({ top: top }, {})
          expect(affected_by(LaunchDarkly::Interfaces::DataStore::FEATURES, "mid")).to eq Set[{ kind: LaunchDarkly::Interfaces::DataStore::FEATURES, key: "mid" },
                                                                    { kind: LaunchDarkly::Interfaces::DataStore::FEATURES, key: "top" }]

          layer.set_all({}, {})
          expect(affected_by(LaunchDarkly::Interfaces::DataStore::FEATURES, "mid")).to eq Set[{ kind: LaunchDarkly::Interfaces::DataStore::FEATURES, key: "mid" }]
        end

        it "returns frozen contents that cannot be modified" do
          layer.set_all({ a: flag_a }, {})

          expect(layer.contents).to be_frozen
          expect(layer.all(LaunchDarkly::Interfaces::DataStore::FEATURES)).to be_frozen
        end

        it "always shows a reader exactly one snapshot" do
          snapshot_one = { a: flag_a }
          snapshot_two = { b: flag_b }
          stop = Concurrent::AtomicBoolean.new(false)
          mixed = Concurrent::AtomicBoolean.new(false)

          writer = Thread.new do
            i = 0
            until stop.value
              layer.set_all(i.even? ? snapshot_one : snapshot_two, {})
              i += 1
            end
          end
          reader = Thread.new do
            until stop.value
              keys = layer.all(LaunchDarkly::Interfaces::DataStore::FEATURES).keys
              mixed.make_true unless [[], [:a], [:b]].include?(keys)
            end
          end

          sleep 0.3
          stop.make_true
          [writer, reader].each(&:join)

          expect(mixed.value).to be false
        end
      end
    end
  end
end
