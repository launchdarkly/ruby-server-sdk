# frozen_string_literal: true

require "spec_helper"
require "timeout"
require "ldclient-rb/impl/data_store"
require "ldclient-rb/impl/store_data_set_sorter"

module LaunchDarkly
  module Impl
    describe FeatureStoreDataSetSorter do
      let(:features) { LaunchDarkly::Impl::DataStore::FEATURES }
      let(:segments) { LaunchDarkly::Impl::DataStore::SEGMENTS }

      # Without a bound, a regression would hang the suite instead of failing it.
      def sort(all_data)
        Timeout.timeout(2) { FeatureStoreDataSetSorter.sort_all_collections(all_data) }
      end

      it "orders prerequisites before the flags that depend on them" do
        data = {
          features => {
            a: { key: "a", prerequisites: [{ key: "b" }] },
            b: { key: "b", prerequisites: [{ key: "c" }] },
            c: { key: "c" },
          },
          segments => {},
        }

        expect(sort(data)[features].keys).to eq(%i[c b a])
      end

      it "orders segments before flags" do
        data = { features => { f: { key: "f" } }, segments => { s: { key: "s" } } }

        expect(sort(data).keys).to eq([segments, features])
      end

      it "keys each item by its map key when the item's own key differs" do
        flag = { key: "other" }
        data = { features => { flagkey: flag }, segments => {} }

        expect(sort(data)[features]).to eq({ flagkey: flag })
      end

      it "keeps prerequisite ordering when an item's own key differs from its map key" do
        prereq = { key: "mismatched" }
        dependent = { key: "dependent", prerequisites: [{ key: "prereq" }] }
        data = { features => { dependent: dependent, prereq: prereq }, segments => {} }

        expect(sort(data)[features].to_a).to eq([[:prereq, prereq], [:dependent, dependent]])
      end

      it "orders prerequisites first when the collection uses symbol keys" do
        data = {
          features => {
            a: { key: "a", prerequisites: [{ key: "b" }] },
            c: { key: "c" },
            b: { key: "b", prerequisites: [{ key: "c" }] },
          },
          segments => {},
        }

        expect(sort(data)[features].keys).to eq(%i[c b a])
      end

      it "orders prerequisites first when the collection uses string keys" do
        data = {
          features => {
            "a" => { key: "a", prerequisites: [{ key: "b" }] },
            "c" => { key: "c" },
            "b" => { key: "b", prerequisites: [{ key: "c" }] },
          },
          segments => {},
        }

        expect(sort(data)[features].keys).to eq(%w[c b a])
      end

      it "sorts a collection keyed by strings" do
        data = { features => { "a" => { key: "a" }, "b" => { key: "b" } }, segments => {} }

        expect(sort(data)[features].keys).to contain_exactly("a", "b")
      end
    end
  end
end
