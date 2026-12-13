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

      it "drops a table whose labels slipped" do
        rows = row("EURO", "-", "-", "91.2", "91.87") + row("EURO", "-", "-", "11.19", "11.27") +
               row("HKD", "-", "-", "58.01", "58.46")

        _(adapter.parse(page(rows), date: Date.new(2025, 3, 1))).must_be_empty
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
