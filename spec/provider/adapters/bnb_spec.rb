# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/bnb"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe BNB do
      before do
        VCR.insert_cassette("bnb", match_requests_on: [:method, :uri])
      end

      after { VCR.eject_cassette }

      let(:adapter) { BNB.new }

      def csv(*rows)
        <<~CSV
          \uFEFFForeign Exchange Rates of the Bulgarian lev and Price of Gold valid from 01.01.1995 to 31.03.1995
          Period, Code, per,BGN, per 1 BGN
          #{rows.join("\n")}

        CSV
      end

      it "fetches rates across the redenomination" do
        dataset = adapter.fetch(after: Date.new(1999, 7, 1), upto: Date.new(1999, 7, 6))
        usd = dataset.select { |r| r[:base] == "USD" }.to_h { |r| [r[:date], r] }

        _(usd[Date.new(1999, 7, 2)][:quote]).must_equal("BGL")
        _(usd[Date.new(1999, 7, 2)][:rate]).must_equal(1909.8037)
        _(usd[Date.new(1999, 7, 5)][:quote]).must_equal("BGN")
        _(usd[Date.new(1999, 7, 5)][:rate]).must_equal(1.91148)
      end

      it "stops at the last lev date" do
        dataset = adapter.fetch(after: Date.new(2025, 12, 29), upto: Date.new(2026, 1, 5))

        _(dataset.map { |r| r[:date] }.uniq).must_equal([Date.new(2025, 12, 29), Date.new(2025, 12, 30)])
        _(dataset.map { |r| r[:quote] }.uniq).must_equal(["BGN"])
      end

      it "returns nothing after the last lev date" do
        _(adapter.fetch(after: Date.new(2026, 1, 1), upto: Date.new(2026, 3, 31))).must_be_empty
      end

      it "parses quoted currencies and skips n/a" do
        records = adapter.parse(csv("02.01.1995, USD, 1,66.105, n/a, BRL, n/a,n/a, n/a, XAU, 1,25281.7, n/a, "))

        _(records).must_equal([
          { date: Date.new(1995, 1, 2), base: "USD", quote: "BGL", rate: 66.105 },
          { date: Date.new(1995, 1, 2), base: "XAU", quote: "BGL", rate: 25281.7 },
        ])
      end

      it "normalizes rates by units" do
        records = adapter.parse(csv("01.10.2025, HUF, 1000,5.03172, 198.739, JPY, 100,1.13401, 88.1826, "))

        _(records.map { |r| [r[:base], r[:quote]] }).must_equal([["HUF", "BGN"], ["JPY", "BGN"]])
        _(records[0][:rate]).must_be_close_to(0.00503172, 1e-12)
        _(records[1][:rate]).must_be_close_to(0.0113401, 1e-12)
      end

      it "relabels the Irish pound and skips the Yugoslav dinar" do
        records = adapter.parse(csv("06.04.1992, IRP, 1,37.218, n/a, YUG, 100,16.372, n/a, "))

        _(records.map { |r| r[:base] }).must_equal(["IEP"])
      end

      it "raises on a page that isn't the lev CSV" do
        _ { adapter.parse("\uFEFF\n \n<!DOCTYPE html><html></html>") }.must_raise(RuntimeError)
      end

      it "raises on the euro-era layout" do
        euro = "\uFEFFExchange Rates of Foreign Currencies valid for  from 01.01.2026 to 31.03.2026\n" \
               "Period, Code, Currency per 1 euro, Euro per unit of currency\n"

        _ { adapter.parse(euro) }.must_raise(RuntimeError)
      end
    end
  end
end
