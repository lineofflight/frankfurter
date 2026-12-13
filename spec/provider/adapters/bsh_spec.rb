# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/bsh"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe BSH do
      before do
        VCR.insert_cassette("bsh", match_requests_on: [:method, :uri, :body])
      end

      after { VCR.eject_cassette }

      let(:adapter) { BSH.new }

      it "fetches rates since a date" do
        dataset = adapter.fetch(after: Date.new(2026, 11, 12), upto: Date.new(2026, 11, 16))

        _(dataset.map { |r| r[:date] }.uniq.sort).must_equal([Date.new(2026, 11, 13), Date.new(2026, 11, 16)])
        _(dataset.map { |r| r[:quote] }.uniq).must_equal(["ALL"])
      end

      it "fetches the daily and semi-monthly currencies" do
        dataset = adapter.fetch(after: Date.new(2026, 11, 12), upto: Date.new(2026, 11, 16))
        codes = dataset.select { |r| r[:date] == Date.new(2026, 11, 13) }.map { |r| r[:base] }

        _(codes).must_include("USD")
        _(codes).must_include("XDR")
        _(codes).must_include("HUF")
        _(codes).must_include("MKD")
      end

      it "parses rates from the export" do
        records = adapter.parse(<<~CSV)
          Exchange Rates
          Interval,10.12.2026 - 11.12.2026
          Currency,US Dollar (USD)
          Date,Albanian Lek per  Foreign Currency Unit
          10.12.2026,82.37
          11.12.2026,82.56
        CSV

        _(records).must_equal([
          { date: Date.new(2026, 12, 10), base: "USD", quote: "ALL", rate: 82.37 },
          { date: Date.new(2026, 12, 11), base: "USD", quote: "ALL", rate: 82.56 },
        ])
      end

      it "scales currencies quoted per 100 units" do
        jpy = adapter.parse(<<~CSV)
          Exchange Rates
          Interval,11.12.2026 - 11.12.2026
          Currency,Japanese Yen   (100) (JPY)
          Date,Albanian Lek per  Foreign Currency Unit
          11.12.2026,51.23
        CSV
        huf = adapter.parse(<<~CSV)
          Exchange Rates
          Interval,27.11.2026 - 27.11.2026
          Currency,Hungarian Forint (HUF)
          Date,Albanian Lek per  Foreign Currency Unit
          27.11.2026,24.26
        CSV

        _(jpy.first[:rate]).must_be_close_to(0.5123, 1e-12)
        _(huf.first[:rate]).must_be_close_to(0.2426, 1e-12)
      end

      it "relabels SDR as XDR" do
        records = adapter.parse(<<~CSV)
          Exchange Rates
          Interval,11.12.2026 - 11.12.2026
          Currency,Special Drawing Rights (SDR)
          Date,Albanian Lek per  Foreign Currency Unit
          11.12.2026,110.43
        CSV

        _(records.first[:base]).must_equal("XDR")
      end

      it "skips zero rates" do
        records = adapter.parse(<<~CSV)
          Exchange Rates
          Interval,30.12.2022 - 16.01.2023
          Currency,Croatian Kuna (HRK)
          Date,Albanian Lek per  Foreign Currency Unit
          30.12.2022,15.21
          16.01.2023,0.00
        CSV

        _(records.map { |r| r[:date] }).must_equal([Date.new(2022, 12, 30)])
      end

      it "returns nothing for a window without fixings" do
        records = adapter.parse(<<~CSV)
          Exchange Rates
          Interval,12.12.2026 - 13.12.2026
          Currency,US Dollar (USD)
          Date,Albanian Lek per  Foreign Currency Unit
        CSV

        _(records).must_be_empty
      end

      it "raises on a response that is not an export" do
        _ { adapter.parse("") }.must_raise(RuntimeError)
      end

      it "raises on rows without a currency code" do
        _ do
          adapter.parse(<<~CSV)
            Exchange Rates
            Interval,11.12.2026 - 11.12.2026
            Currency,
            Date,
            11.12.2026,82.56
          CSV
        end.must_raise(RuntimeError)
      end
    end
  end
end
