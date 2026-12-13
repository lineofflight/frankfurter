# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/boa"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe BOA do
      before do
        VCR.insert_cassette("boa", match_requests_on: [:method, :host, :path])
      end

      after { VCR.eject_cassette }

      let(:adapter) { BOA.new }

      it "fetches rates with DZD as the quote currency" do
        dataset = adapter.fetch(after: Date.new(2026, 4, 28), upto: Date.new(2026, 4, 30))

        _(dataset).wont_be_empty
        _(dataset.map { |r| r[:quote] }.uniq).must_equal(["DZD"])
      end

      it "covers multiple base currencies in a single fetch" do
        dataset = adapter.fetch(after: Date.new(2026, 4, 28), upto: Date.new(2026, 4, 30))

        bases = dataset.map { |r| r[:base] }.uniq.sort

        _(bases).must_include("USD")
        _(bases).must_include("EUR")
        _(bases).must_include("GBP")
        _(bases).must_include("JPY")
      end

      it "maps the EURO sheet to EUR" do
        dataset = adapter.fetch(after: Date.new(2026, 4, 28), upto: Date.new(2026, 4, 30))
        eur = dataset.find { |r| r[:base] == "EUR" && r[:date] == Date.new(2026, 4, 30) }

        _(eur).wont_be_nil
        _(eur[:rate]).must_be_close_to(154.76, 0.5)
      end

      it "normalises JPY from per-100 to per-unit" do
        dataset = adapter.fetch(after: Date.new(2026, 4, 28), upto: Date.new(2026, 4, 30))
        jpy = dataset.find { |r| r[:base] == "JPY" && r[:date] == Date.new(2026, 4, 30) }

        _(jpy).wont_be_nil
        _(jpy[:rate]).must_be_close_to(0.828, 0.05)
      end

      it "filters records by the requested date range" do
        dataset = adapter.fetch(after: Date.new(2026, 4, 28), upto: Date.new(2026, 4, 30))

        _(dataset.map { |r| r[:date] }.min).must_equal(Date.new(2026, 4, 28))
        _(dataset.map { |r| r[:date] }.max).must_equal(Date.new(2026, 4, 30))
      end

      it "returns USD/DZD in a plausible range" do
        dataset = adapter.fetch(after: Date.new(2026, 4, 30), upto: Date.new(2026, 4, 30))
        usd = dataset.find { |r| r[:base] == "USD" }

        _(usd).wont_be_nil
        _(usd[:rate]).must_be_close_to(132.5, 5.0)
      end

      it "adds the daily page's dates past the archive" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 7), upto: Date.new(2026, 12, 11))
        usd = dataset.find { |r| r[:base] == "USD" && r[:date] == Date.new(2026, 12, 11) }
        eur = dataset.find { |r| r[:base] == "EUR" && r[:date] == Date.new(2026, 12, 7) }

        _(dataset.map { |r| r[:date] }.uniq.sort).must_equal((Date.new(2026, 12, 7)..Date.new(2026, 12, 11)).to_a)
        _(usd[:rate]).must_equal(138.6954)
        _(eur[:rate]).must_equal(150.0504)
      end

      it "prefers the archive where both have a rate" do
        archived = { date: Date.new(2026, 12, 11), base: "USD", quote: "DZD", rate: 138.0 }

        adapter.stub(:parse, [archived]) do
          dataset = adapter.fetch(after: Date.new(2026, 12, 11), upto: Date.new(2026, 12, 11))

          _(dataset.select { |r| r[:base] == "USD" }).must_equal([archived])
          _(dataset.map { |r| r[:base] }).must_include("EUR")
        end
      end

      it "yields revisited days apart from new ones" do
        batches = []
        BOA.fetch_each(after: Date.new(2026, 5, 15)) { |records| batches << records }
        revisited, fresh = batches

        _(batches.size).must_equal(2)
        _(revisited.map { |r| r[:date] }.max).must_equal(Date.new(2026, 4, 30))
        _(revisited.map { |r| r[:date] }.min).must_be(:>=, Date.new(2026, 5, 15) - BOA::LOOKBACK)
        _(fresh.map { |r| r[:date] }.min).must_equal(Date.new(2026, 12, 7))
      end

      describe "#parse_daily" do
        let(:html) do
          <<~HTML
            <table><thead><tr><th></th><th>11-12-2026</th></tr></head><tbody><tr><td>USD</td><td>138.6954</td>
            <tr><td>JPY</td><td>86.0367</td><tr><td>MRU</td><td>3.3902</td><tr><td>SDR</td><td>185.5156</td></tr>
            </tbody></table>
            <table><thead><tr><th>10-12-2026</th></tr></head><tbody><tr><td>138.3322</td><tr><td>85.7874</td>
            <tr><td>3.3813</td><tr><td>185.0851</td></tr></tbody></table>
          HTML
        end

        it "labels later tables by the first table's row order" do
          dataset = adapter.parse_daily(html)
          usd = dataset.find { |r| r[:base] == "USD" && r[:date] == Date.new(2026, 12, 10) }
          mru = dataset.find { |r| r[:base] == "MRU" && r[:date] == Date.new(2026, 12, 10) }

          _(usd[:rate]).must_equal(138.3322)
          _(mru[:rate]).must_equal(3.3813)
        end

        it "normalises JPY from per-100 to per-unit and skips SDR" do
          dataset = adapter.parse_daily(html)
          jpy = dataset.find { |r| r[:base] == "JPY" && r[:date] == Date.new(2026, 12, 11) }

          _(jpy[:rate]).must_be_close_to(0.860367, 1e-9)
          _(dataset.map { |r| r[:base] }).wont_include("SDR")
        end

        it "raises when a day's table is short of rows" do
          short = html.sub("<tr><td>3.3813</td>", "")

          assert_raises(RuntimeError) { adapter.parse_daily(short) }
        end

        it "raises when the page has no rate table" do
          assert_raises(RuntimeError) { adapter.parse_daily("<html><body></body></html>") }
        end
      end

      it "finds an archive link with a prefixed file name" do
        url = "https://www.bank-of-algeria.dz/stoodroa/2026/10/clean_Cotation-DZD-2000-2026-journalier.xlsx"
        hub = %(<a href="https://www.bank-of-algeria.dz/stoodroa/2026/01/Cours-moyens-annuels-1994-2025.xlsx">
          <a href="#{url}">)

        adapter.stub(:download, hub) do
          _(adapter.send(:locate_archive_url)).must_equal(url)
        end
      end

      it "raises when the archive link is missing from the hub page" do
        adapter.stub(:download, "<html><body>no link here</body></html>") do
          assert_raises(RuntimeError) { adapter.fetch }
        end
      end
    end
  end
end
