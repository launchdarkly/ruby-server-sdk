# frozen_string_literal: true

require "spec_helper"

module LaunchDarkly
  module DataSystem
    [
      ["PollingDataSourceBuilder", PollingDataSourceBuilder],
      ["FDv1PollingDataSourceBuilder", FDv1PollingDataSourceBuilder],
    ].each do |name, builder_class|
      describe builder_class do
        let(:config) { LaunchDarkly::Config.new(logger: $null_log) }

        def build(builder)
          builder.requester(double("requester")).build("sdk-key", config)
        end

        it "#{name} uses the default poll interval when none is set" do
          expect(build(builder_class.new).poll_interval).to eq(30)
        end

        it "#{name} keeps a poll interval above the minimum" do
          expect(build(builder_class.new.poll_interval(45)).poll_interval).to eq(45)
        end

        it "#{name} clamps a poll interval below the minimum to 30 seconds" do
          expect(build(builder_class.new.poll_interval(0.5)).poll_interval).to eq(30)
        end
      end
    end
  end
end
