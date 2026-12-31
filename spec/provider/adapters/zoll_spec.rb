# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/zoll"

class Provider
  module Adapters
    describe ZOLL do
      before do
        VCR.insert_cassette("zoll", match_requests_on: [:method, :uri])
      end

      after { VCR.eject_cassette }

      let(:adapter) { ZOLL.new }

      it "fetches both tables for a month" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 1), upto: Date.new(2026, 12, 31))
        rates = dataset.to_h { |r| [r[:quote], r[:rate]] }

        _(dataset.map { |r| r[:date] }.uniq).must_equal([Date.new(2026, 12, 1)])
        _(dataset.map { |r| r[:base] }.uniq).must_equal(["EUR"])
        _(rates["USD"]).must_equal(BigDecimal("1.0968"))
        _(rates["AED"]).must_equal(BigDecimal("4.10292"))
      end

      it "stores a currency shared by several countries once" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 1), upto: Date.new(2026, 12, 31))

        _(dataset.map { |r| r[:quote] }.tally.values.uniq).must_equal([1])
        _(dataset.count { |r| r[:quote] == "XOF" }).must_equal(1)
      end

      it "reads after as inclusive and keeps mid-month rates on their own dates" do
        dataset = adapter.fetch(after: Date.new(2004, 1, 21), upto: Date.new(2004, 1, 31))

        _(dataset).must_equal([
          { date: Date.new(2004, 1, 21), base: "EUR", quote: "ZAR", rate: BigDecimal("9.0622") },
          { date: Date.new(2004, 1, 28), base: "EUR", quote: "TRL", rate: BigDecimal("1677660") },
        ])
      end

      it "stops at upto within a month" do
        dataset = adapter.fetch(after: Date.new(2004, 1, 21), upto: Date.new(2004, 1, 27))

        _(dataset.map { |r| r[:quote] }).must_equal(["ZAR"])
      end

      describe "#parse" do
        def row(**fields)
          { nr: 1, land: "Türkei", iso2: "TR", kurs: "55,3197", iso3: "TRY", startdatum: "01.12.2026",
            enddatum: "31.12.2026", }.merge(fields)
        end

        def parse(*rows)
          adapter.parse(JSON.generate(rows))
        end

        it "reads decimal commas" do
          _(parse(row)).must_equal([
            { date: Date.new(2026, 12, 1), base: "EUR", quote: "TRY", rate: BigDecimal("55.3197") },
          ])
        end

        it "keeps every digit of a hyperinflation rate" do
          records = parse(row(iso3: "VES", kurs: "4865532,40908", startdatum: "01.10.2021"))

          _(records.first[:rate]).must_equal(BigDecimal("4865532.40908"))
        end

        it "labels the old manat's last month as TMM" do
          records = parse(
            row(iso3: "TMT", kurs: "20092,5", startdatum: "01.02.2009"),
            row(iso3: "TMT", kurs: "3,6765", startdatum: "01.03.2009"),
          )

          _(records.map { |r| r[:quote] }).must_equal(["TMM", "TMT"])
        end

        it "stores a currency shared by several countries once" do
          records = parse(row(iso2: "BJ", iso3: "XOF", kurs: "655,957"), row(iso2: "SN", iso3: "XOF", kurs: "655,957"))

          _(records.map { |r| r[:quote] }).must_equal(["XOF"])
        end

        it "skips rows without a positive rate" do
          _(parse(row(kurs: ""), row(kurs: nil), row(kurs: "0"))).must_be_empty
        end

        it "skips rows without a currency code" do
          _(parse(row(iso3: ""), row(iso3: nil), row(kurs: "").except(:iso3))).must_be_empty
        end

        it "returns nothing for an empty array" do
          _(adapter.parse("[]")).must_be_empty
        end

        it "raises on a payload that isn't an array" do
          error = _ { adapter.parse('{"error":"nope"}') }.must_raise(RuntimeError)
          _(error.message).must_include("ZOLL")
        end

        it "raises on a row it doesn't recognize" do
          ["TRY", row.except(:kurs), row.except(:startdatum), row.except(:iso3)].each do |invalid|
            error = _ { parse(invalid) }.must_raise(RuntimeError)
            _(error.message).must_include("ZOLL")
          end
        end

        it "raises on HTML" do
          _ { adapter.parse("<!DOCTYPE html>\n<html></html>\n") }.must_raise(JSON::ParserError)
        end
      end
    end
  end
end
