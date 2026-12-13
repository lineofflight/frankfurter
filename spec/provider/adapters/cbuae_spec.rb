# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/cbuae"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe CBUAE do
      before do
        VCR.insert_cassette("cbuae", match_requests_on: [:method, :uri])
      end

      after { VCR.eject_cassette }

      let(:adapter) { CBUAE.new }

      def html(*rows, stamp: "Thursday 10 December 2026 06:01:12 PM")
        cells = rows.map { |name, value| "<tr><td></td><td>#{name}</td><td class=\"value\">#{value}</td></tr>" }
        <<~HTML
          <p class="font-r text-navy-custom fs-6">
              Last updated:

          #{stamp}                </p>
          <table><thead><tr><th></th><th>Currency</th><th>Rates</th></tr></thead>
          <tbody>#{cells.join}</tbody></table>
        HTML
      end

      it "fetches weekdays after a date" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 3), upto: Date.new(2026, 12, 8))
        dates = dataset.map { |r| r[:date] }.uniq.sort

        _(dates).must_equal([Date.new(2026, 12, 4), Date.new(2026, 12, 7), Date.new(2026, 12, 8)])
        _(dataset.map { |r| r[:quote] }.uniq).must_equal(["AED"])
      end

      it "fetches the whole table per date" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 3), upto: Date.new(2026, 12, 8))
        sample = dataset.select { |r| r[:date] == Date.new(2026, 12, 8) }
        usd = sample.find { |r| r[:base] == "USD" }

        _(sample.size).must_be(:>, 70)
        _(sample.map { |r| r[:base] }).must_include("EUR")
        _(usd[:rate]).must_equal(3.6725)
      end

      it "starts at the first day of the archive" do
        VCR.use_cassette("cbuae_coverage_start", match_requests_on: [:method, :uri], exclusive: true) do
          dataset = adapter.fetch(after: Date.new(2018, 4, 16), upto: Date.new(2018, 4, 18))

          _(dataset.map { |r| r[:date] }.uniq).must_equal([Date.new(2018, 4, 18)])
        end
      end

      it "parses AED per unit with foreign base" do
        records = adapter.parse(html(["Euro", "3.968125"]))

        _(records).must_equal([{ date: Date.new(2026, 12, 10), base: "EUR", quote: "AED", rate: 3.968125 }])
      end

      it "dates the table by its Last updated stamp" do
        records = adapter.parse(html(["US Dollar", "3.6725"], stamp: "Monday 2 January 2023 06:00:41 PM"))

        _(records.first[:date]).must_equal(Date.new(2023, 1, 2))
      end

      it "reads values in exponent notation" do
        records = adapter.parse(html(["Iranian rial", "2E-06"], ["Lebanon Pound", "4.1E-05"]))

        _(records.map { |r| r[:rate] }).must_equal([0.000002, 0.000041])
      end

      it "maps the offshore yuan to CNH" do
        records = adapter.parse(html(["Chinese Yuan - Offshore", "0.549471"], ["Chinese Yuan", "0.549693"]))

        _(records.map { |r| r[:base] }).must_equal(["CNH", "CNY"])
      end

      it "returns nothing for a day without a table" do
        _(adapter.parse(html)).must_be_empty
      end

      it "raises on a currency name it cannot map" do
        error = _ { adapter.parse(html(["Martian Dollar", "1.0"])) }.must_raise(RuntimeError)

        _(error.message).must_include("Martian Dollar")
      end
    end
  end
end
