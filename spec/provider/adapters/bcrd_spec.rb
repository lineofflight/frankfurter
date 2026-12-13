# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/bcrd"

class Provider < Sequel::Model(:providers)
  module Adapters
    # Every fetch parses both whole workbooks, a couple of seconds each, so the fetch tests are few and broad.
    describe BCRD do
      before do
        VCR.insert_cassette("bcrd", match_requests_on: [:method, :host, :path])
      end

      after { VCR.eject_cassette }

      let(:adapter) { BCRD.new }

      it "fetches the dollar midpoint and eleven other currencies against DOP" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 7), upto: Date.new(2026, 12, 11))

        _(dataset.map { |r| r[:quote] }.uniq).must_equal(["DOP"])
        _(dataset.map { |r| r[:date] }.uniq.sort).must_equal((Date.new(2026, 12, 7)..Date.new(2026, 12, 11)).to_a)
        _(dataset.map { |r| r[:base] }.uniq.sort).must_equal(
          ["AUD", "BRL", "CAD", "CHF", "CNY", "DKK", "EUR", "GBP", "JPY", "NOK", "SEK", "USD"],
        )

        usd = dataset.select { |r| r[:base] == "USD" }

        _(usd.size).must_equal(5)
        _(usd.find { |r| r[:date] == Date.new(2026, 12, 8) }).must_equal(
          { date: Date.new(2026, 12, 8), base: "USD", quote: "DOP", rate: 61.829, bid: 61.613, ask: 62.045, mid: nil },
        )
      end

      it "covers the dollar from 1991 and the rest from 2004, rounded to four decimals" do
        dataset = adapter.fetch(after: Date.new(1991, 1, 2), upto: Date.new(2004, 1, 2))

        _(dataset.first).must_equal(
          { date: Date.new(1991, 1, 2), base: "USD", quote: "DOP", rate: 11.35, bid: 11.2, ask: 11.5, mid: nil },
        )
        _(dataset.reject { |r| r[:base] == "USD" }.map { |r| r[:date] }.uniq).must_equal([Date.new(2004, 1, 2)])

        # The sheet stores 25.838959806629834 and 0.31232941988950275.
        _(dataset.find { |r| r[:base] == "CAD" }[:rate]).must_equal(25.839)
        _(dataset.find { |r| r[:base] == "JPY" }[:rate]).must_equal(0.3123)
      end

      it "raises when a currency column goes missing" do
        header = { "A" => "AÑO", "B" => "MES", "C" => "DÍA", "K" => "EURO" }

        adapter.stub(:read_sheet, [header, []]) do
          error = _ { adapter.parse_others("") }.must_raise(RuntimeError)
          _(error.message).must_include("AUD")
        end
      end

      it "raises on an unknown month label" do
        row = { "A" => "2026", "B" => "DECEMBER", "C" => "1", "D" => "61.5", "E" => "62.0" }

        adapter.stub(:read_sheet, [{ "A" => "AÑO", "D" => "COMPRA", "E" => "VENTA" }, [row]]) do
          _ { adapter.parse_dollar("") }.must_raise(RuntimeError)
        end
      end
    end
  end
end
