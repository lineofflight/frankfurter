# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/bol"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe BOL do
      before do
        VCR.insert_cassette("bol", match_requests_on: [:method, :uri, :body])
      end

      after { VCR.eject_cassette }

      let(:adapter) { BOL.new }

      it "fetches both datasets for a date range" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 10), upto: Date.new(2026, 12, 12))
        exchange = dataset.select { |r| r[:dataset] == "BOL.EXCHANGE" }
        reference = dataset.select { |r| r[:dataset] == "BOL.REFERENCE" }

        _(exchange.map { |r| r[:date] }.uniq).must_equal([Date.new(2026, 12, 11)])
        _(exchange.size).must_equal(14)
        _(exchange.map { |r| r[:quote] }.uniq).must_equal(["LAK"])
        _(reference).must_equal([{ dataset: "BOL.REFERENCE", date: Date.new(2026, 12, 11), base: "USD", quote: "LAK",
                                   rate: 22512.0, }])
      end

      it "takes the midpoint of buy and sell" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 10), upto: Date.new(2026, 12, 12))
        rates = dataset.select { |r| r[:dataset] == "BOL.EXCHANGE" }.to_h { |r| [r[:base], r] }

        _(rates["USD"].slice(:rate, :bid, :ask)).must_equal({ rate: 22622.5, bid: 22511.0, ask: 22734.0 })
        _(rates["JPY"][:rate]).must_equal(142.085)
        _(rates["VND"][:rate]).must_equal(0.8563)
      end

      it "relabels SDR as XDR" do
        dataset = VCR.use_cassette("bol_sdr", match_requests_on: [:method, :uri, :body], exclusive: true) do
          adapter.fetch(after: Date.new(2018, 12, 3), upto: Date.new(2018, 12, 4))
        end
        bases = dataset.select { |r| r[:dataset] == "BOL.EXCHANGE" }.map { |r| r[:base] }

        _(bases).must_include("XDR")
        _(bases).wont_include("SDR")
      end

      it "fetches only the reference rate before the table starts" do
        dataset = VCR.use_cassette("bol_reference", match_requests_on: [:method, :uri, :body], exclusive: true) do
          adapter.fetch(after: Date.new(2018, 1, 1), upto: Date.new(2018, 1, 3))
        end

        _(dataset.map { |r| [r[:dataset], r[:date], r[:rate]] }).must_equal([
          ["BOL.REFERENCE", Date.new(2018, 1, 3), 8288.0],
          ["BOL.REFERENCE", Date.new(2018, 1, 2), 8290.0],
        ])
      end

      it "reads thousands and decimal separators" do
        html = <<~HTML
          <table><tbody>
            <tr><td>1</td><td></td><td>Euro</td><td>EUR</td><td>8.000,34</td><td>8.001,66</td></tr>
            <tr><td>2</td><td></td><td>Norway Kron</td><td>NOK</td><td>946</td><td>965</td></tr>
          </tbody></table>
        HTML
        rates = adapter.parse_exchange(html, date: Date.new(2018, 12, 4)).to_h { |r| [r[:base], r[:rate]] }

        _(rates).must_equal({ "EUR" => 8001.0, "NOK" => 955.5 })
      end

      it "skips rows without both prices" do
        html = <<~HTML
          <table><tbody>
            <tr><td>1</td><td></td><td>Euro</td><td>EUR</td><td></td><td>24.576</td></tr>
          </tbody></table>
        HTML

        _(adapter.parse_exchange(html, date: Date.new(2026, 12, 11))).must_be_empty
      end

      it "returns nothing for a day without rates" do
        html = "<table><thead><tr><th>No.</th></tr></thead><tbody></tbody></table>"

        _(adapter.parse_exchange(html, date: Date.new(2026, 12, 13))).must_be_empty
      end

      it "raises when the table is missing" do
        _ { adapter.parse_exchange("<p>blocked</p>", date: Date.new(2026, 12, 11)) }.must_raise(RuntimeError)
      end

      it "raises on a reference rate in another currency" do
        html = <<~HTML
          <table><tbody>
            <tr><td>1</td><td>24.330</td><td>KIP/EUR</td><td>1/x</td><td>11-12-2026</td><td></td></tr>
          </tbody></table>
        HTML

        _ { adapter.parse_reference(html) }.must_raise(RuntimeError)
      end
    end
  end
end
