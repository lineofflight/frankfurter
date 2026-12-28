# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/ura"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe URA do
      before do
        VCR.insert_cassette("ura", match_requests_on: [:method, :uri])
      end

      after { VCR.eject_cassette }

      let(:adapter) { URA.new }

      def response(*rows, type: "Income Tax")
        data = rows.map do |code, date, rate|
          { exchange_type: type, currency: code, code:, date:, rate: }
        end
        { result: "success", message: "Results found, please proceed", notice: nil, data: }.to_json
      end

      it "fetches income tax rates for every day and the month's customs rates" do
        dataset = adapter.fetch(after: Date.new(2026, 11, 28), upto: Date.new(2026, 12, 1))

        _(dataset.map { |r| [r[:dataset], r[:date]] }.uniq.sort).must_equal([
          ["URA.EXPORT", Date.new(2026, 12, 1)],
          ["URA.IMPORT", Date.new(2026, 12, 1)],
          ["URA.INCOME", Date.new(2026, 11, 29)],
          ["URA.INCOME", Date.new(2026, 11, 30)],
          ["URA.INCOME", Date.new(2026, 12, 1)],
        ])
        _(dataset.map { |r| r[:quote] }.uniq).must_equal(["UGX"])
      end

      it "quotes UGX per US dollar in each series" do
        dataset = adapter.fetch(after: Date.new(2026, 11, 30), upto: Date.new(2026, 12, 1))
        usd = dataset.select { |r| r[:base] == "USD" }.to_h { |r| [r[:dataset], r[:rate]] }

        _(usd).must_equal({ "URA.INCOME" => 4314.29, "URA.IMPORT" => 4198.4545, "URA.EXPORT" => 4158.4545 })
      end

      it "starts each series where the source does" do
        dataset = [[2004, 12, 31], [2009, 4, 30], [2009, 8, 31]].flat_map do |year, month, day|
          after = Date.new(year, month, day)
          adapter.fetch(after:, upto: after + 1)
        end

        _(dataset.map { |r| [r[:dataset], r[:date]] }.uniq.sort).must_equal([
          ["URA.EXPORT", Date.new(2009, 9, 1)],
          ["URA.IMPORT", Date.new(2005, 1, 1)],
          ["URA.IMPORT", Date.new(2009, 5, 1)],
          ["URA.IMPORT", Date.new(2009, 9, 1)],
          ["URA.INCOME", Date.new(2009, 5, 1)],
          ["URA.INCOME", Date.new(2009, 9, 1)],
        ])
      end

      describe "#parse" do
        it "quotes UGX per unit with the foreign currency as base" do
          records = adapter.parse(response(["USD", "2026-12-11", 4313.05]), dataset: "URA.INCOME")

          _(records).must_equal([
            { dataset: "URA.INCOME", date: Date.new(2026, 12, 11), base: "USD", quote: "UGX", rate: 4313.05 },
          ])
        end

        it "dates monthly rows on the 1st" do
          records = adapter.parse(response(["USD", "2026-12", 4198.45], type: "Imports"), dataset: "URA.IMPORT")

          _(records.first[:date]).must_equal(Date.new(2026, 12, 1))
        end

        it "skips null and zero rates and the shilling's own row" do
          records = adapter.parse(
            response(["USD", "2009-04-30", 0], ["EUR", "2009-04-30", nil], ["UGX", "2009-04-30", 1]),
            dataset: "URA.INCOME",
          )

          _(records).must_be_empty
        end

        it "relabels the zloty and the SDR" do
          records = adapter.parse(
            response(["PLZ", "2026-12-11", 1184.5], ["SDR", "2026-12-11", 5890.1]),
            dataset: "URA.INCOME",
          )

          _(records.map { |r| r[:base] }).must_equal(["PLN", "XDR"])
        end

        it "moves the old kwacha and Zimbabwe dollar labels to their successors" do
          records = adapter.parse(
            response(
              ["ZMK", "2020-02-21", 0.7083],
              ["ZMK", "2020-02-24", 251.843],
              ["ZWD", "2020-02-21", 9.6965],
              ["ZWD", "2020-02-24", 206.234],
              ["ZWD", "2024-05-01", 0.1244],
              ["ZWD", "2024-05-02", 272.125],
            ),
            dataset: "URA.INCOME",
          )

          _(records.map { |r| [r[:date].iso8601, r[:base]] }).must_equal([
            ["2020-02-21", "ZMK"],
            ["2020-02-24", "ZMW"],
            ["2020-02-21", "ZWD"],
            ["2020-02-24", "ZWL"],
            ["2024-05-01", "ZWL"],
            ["2024-05-02", "ZWG"],
          ])
        end

        it "labels the Zimbabwe dollar's return as ZWL in each series" do
          income = adapter.parse(
            response(["ZWD", "2024-09-24", 264.2629], ["ZWD", "2024-09-25", 0.1206], ["ZWD", "2025-01-16", 141.281]),
            dataset: "URA.INCOME",
          )
          imports = adapter.parse(
            response(
              ["ZWD", "2024-10", 226.9226],
              ["ZWD", "2024-11", 0.1203],
              ["ZWD", "2025-02", 140.4811],
              type: "Imports",
            ),
            dataset: "URA.IMPORT",
          )

          _(income.map { |r| r[:base] }).must_equal(["ZWG", "ZWL", "ZWG"])
          _(imports.map { |r| r[:base] }).must_equal(["ZWG", "ZWL", "ZWG"])
        end

        it "skips a row that repeats another currency's value" do
          records = adapter.parse(
            response(
              ["HUF", "2026-12-11", 107.3164],
              ["UYU", "2026-12-11", 107.3164],
              ["CDF", "2026-12-11", 1.4602],
              ["XAF", "2026-12-11", 7.0571],
            ),
            dataset: "URA.INCOME",
          )

          _(records.map { |r| [r[:base], r[:rate]] }).must_equal([["UYU", 107.3164], ["CDF", 1.4602], ["XAF", 7.0571]])
        end

        it "raises when the endpoint fails" do
          json = { result: "error", message: "Something went wrong", data: [] }.to_json

          _ { adapter.parse(json, dataset: "URA.INCOME") }.must_raise(RuntimeError)
        end

        it "raises on an empty result" do
          _ { adapter.parse(response, dataset: "URA.INCOME") }.must_raise(RuntimeError)
        end
      end
    end
  end
end
