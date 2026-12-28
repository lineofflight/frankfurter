# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/rma"

class Provider
  module Adapters
    describe RMA do
      before do
        VCR.insert_cassette("rma", match_requests_on: [:method, :uri, :body])
      end

      after { VCR.eject_cassette }

      let(:adapter) { RMA.new }

      def page(rows)
        <<~HTML
          <table class="table table-bordered" id="dataTable">
            <thead><tr><th>CURRENCY</th><th>Notes</th><th>TT</th></tr></thead>
            <tbody>#{rows}</tbody>
          </table>
        HTML
      end

      def row(code, notes_buy, notes_sell, tt_buy, tt_sell)
        <<~HTML
          <tr>
            <td><div class="col-10 col-md d-md-none"><p>#{code}</p></div></td>
            <td class="text-center">#{notes_buy}</td>
            <td class="text-center">#{notes_sell}</td>
            <td class="text-center">#{tt_buy}</td>
            <td class="text-center">#{tt_sell}</td>
          </tr>
        HTML
      end

      it "fetches each day's table and skips days without one" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 9), upto: Date.new(2026, 12, 12))

        _(dataset.map { |r| r[:date] }.uniq).must_equal([Date.new(2026, 12, 10), Date.new(2026, 12, 11)])
        _(dataset.count { |r| r[:date] == Date.new(2026, 12, 11) }).must_equal(12)
        _(dataset.map { |r| r[:quote] }.uniq).must_equal(["BTN"])
        _(dataset.map { |r| r[:base] }).must_include("EUR")
      end

      it "takes the TT midpoint in BTN per unit" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 10), upto: Date.new(2026, 12, 11))
        aud = dataset.find { |r| r[:base] == "AUD" }

        _(aud[:rate]).must_equal(61.12)
        _(aud[:bid]).must_equal(60.92)
        _(aud[:ask]).must_equal(61.32)
      end

      it "normalizes JPY from per 100" do
        record = adapter.parse(page(row("JPY", "57.00", "59.00", "58.10", "58.50")), date: Date.new(2026, 12, 11)).first

        _(record[:rate]).must_be_close_to(0.583, 1e-9)
        _(record[:bid]).must_be_close_to(0.581, 1e-9)
      end

      it "maps EURO to EUR" do
        record = adapter.parse(page(row("EURO", "-", "-", "99.10", "99.50")), date: Date.new(2026, 12, 11)).first

        _(record[:base]).must_equal("EUR")
      end

      it "keeps TT-only rows" do
        records = adapter.parse(page(row("DKK", "-", "-", "13.45", "13.55")), date: Date.new(2026, 12, 11))

        _(records.first[:rate]).must_equal(13.5)
      end

      # RMA's 2025-03-01 table as published: EURO twice, no USD, and every label after the repeat one row early.
      let(:slipped) do
        [
          ["AUD", "54.83", "55.22"], ["CAD", "60.7", "61.18"], ["DKK", "12.23", "12.32"], ["EURO", "91.2", "91.87"],
          ["EURO", "11.19", "11.27"], ["HKD", "58.01", "58.46"], ["JPY", "7.79", "7.85"], ["NOK", "110.32", "111.08"],
          ["GBP", "64.86", "65.38"], ["SGD", "8.16", "8.22"], ["SEK", "96.88", "97.64"], ["CHF", "86.99", "87.64"],
        ].map { |code, buy, sell| row(code, "-", "-", buy, sell) }.join
      end

      it "relabels the slipped 2025-03-01 table" do
        rates = adapter.parse(page(slipped), date: Date.new(2025, 3, 1)).to_h { |r| [r[:base], r[:rate]] }

        _(rates).must_equal(
          {
            "AUD" => 55.025, "CAD" => 60.94, "DKK" => 12.275, "EUR" => 91.535, "HKD" => 11.23, "JPY" => 0.58235,
            "NOK" => 7.82, "GBP" => 110.7, "SGD" => 65.12, "SEK" => 8.19, "CHF" => 97.26, "USD" => 87.315,
          },
        )
      end

      it "skips and warns on a repeated code on any other day" do
        logged = nil
        records = Log.stub(:warn, ->(message) { logged = message }) do
          adapter.parse(page(slipped), date: Date.new(2026, 12, 11))
        end

        _(records).must_be_empty
        _(logged).must_include("EUR")
      end

      it "returns nothing for a day without data" do
        html = "<div>No Data Available for selected date</div>"

        _(adapter.parse(html, date: Date.new(2026, 12, 12))).must_be_empty
      end

      it "raises when the table is missing" do
        _ { adapter.parse("<html></html>", date: Date.new(2026, 12, 11)) }.must_raise(RuntimeError)
      end
    end
  end
end
