# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/kcs"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe KCS do
      before do
        VCR.insert_cassette("kcs", match_requests_on: [:method, :uri])
      end

      after { VCR.eject_cassette }

      let(:adapter) { KCS.new }

      it "fetches a week of import and export rates per request" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 12), upto: Date.new(2026, 12, 20))

        _(dataset.map { |r| r[:date] }.uniq).must_equal([Date.new(2026, 12, 13), Date.new(2026, 12, 20)])
        _(dataset.map { |r| r[:dataset] }.uniq.sort).must_equal(["KCS.EXPORT", "KCS.IMPORT"])
        _(dataset.map { |r| r[:quote] }.uniq).must_equal(["KRW"])
        _(dataset.map { |r| r[:base] }).wont_include("KRW")
      end

      it "reads after as exclusive" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 13), upto: Date.new(2026, 12, 20))

        _(dataset.map { |r| r[:date] }.uniq).must_equal([Date.new(2026, 12, 20)])
      end

      it "quotes yen per unit" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 19), upto: Date.new(2026, 12, 20))
        yen = dataset.find { |r| r[:base] == "JPY" }

        _(yen[:rate]).must_equal(8.2709)
      end

      it "leaves out each series before it starts" do
        dataset = adapter.fetch(after: Date.new(1996, 3, 2), upto: Date.new(1996, 3, 10))
        imports, exports = ["KCS.IMPORT", "KCS.EXPORT"].map { |key| dataset.select { |r| r[:dataset] == key } }

        _(imports.map { |r| r[:date] }.uniq).must_equal([Date.new(1996, 3, 10)])
        _(exports.map { |r| [r[:date], r[:base]] }).must_equal(
          [[Date.new(1996, 3, 3), "USD"], [Date.new(1996, 3, 10), "USD"]],
        )
      end

      describe "#parse" do
        def week(*rows, count: rows.size)
          items = rows.map do |date, code, import, export|
            { aplyBgnDt: date, currCd: code, weekFxrtIm: import, weekFxrtEx: export }
          end
          { count:, items: }.to_json
        end

        it "quotes KRW per foreign unit for each dataset" do
          records = adapter.parse(week(["20000528", "USD", "1141.99", "1119.67"]))

          _(records).must_equal([
            { dataset: "KCS.IMPORT", date: Date.new(2000, 5, 28), base: "USD", quote: "KRW", rate: 1141.99 },
            { dataset: "KCS.EXPORT", date: Date.new(2000, 5, 28), base: "USD", quote: "KRW", rate: 1119.67 },
          ])
        end

        it "divides the riel by 100 until April 2020" do
          records = adapter.parse(week(["20200329", "KHR", "33.51", "28.55"], ["20200405", "KHR", "0.3273", "0.279"]))

          _(records.map { |r| r[:rate].to_f }).must_equal([0.3351, 0.2855, 0.3273, 0.279])
        end

        it "relabels the ECU" do
          records = adapter.parse(week(["19981227", "ECU", "1423.32", "1395.5"]))

          _(records.map { |r| r[:base] }.uniq).must_equal(["XEU"])
        end

        it "skips the won and zero rates" do
          records = adapter.parse(week(["19960107", "USD", "0", "778.17"], ["19960107", "KRW", "1", "1"]))

          _(records.map { |r| [r[:dataset], r[:base]] }).must_equal([["KCS.EXPORT", "USD"]])
        end

        it "returns nothing for a week not yet published" do
          _(adapter.parse(week)).must_be_empty
        end

        it "raises when rows are missing" do
          _ { adapter.parse(week(["20261220", "USD", "1337.85", "1337.85"], count: 58)) }.must_raise(RuntimeError)
        end
      end
    end
  end
end
