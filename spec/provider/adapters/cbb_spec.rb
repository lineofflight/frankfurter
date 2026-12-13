# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/cbb"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe CBB do
      before do
        VCR.insert_cassette("cbb", match_requests_on: [:method, :uri, :body])
      end

      after { VCR.eject_cassette }

      let(:adapter) { CBB.new }

      def response(date: "<span>11-Dec-2026</span>", rows: nil)
        rows ||= <<~HTML
          <tr><td>Belizean Dollar</td><td>0.996880</td><td>1.003130</td></tr>
          <tr><td>Guyana Dollar</td><td>0.009560</td><td>0.009620</td></tr>
          <tr><td>United States Dollar</td><td>1.993750</td><td>2.027680</td></tr>
          <tr><td>Euro</td><td>2.146950</td><td>2.187210</td></tr>
        HTML
        html = <<~HTML
          <div class="tab-content">
            <div class="tab-pane" id="cat_n"><table><tbody>
              <tr><td>United States Dollar</td><td>1.980000</td><td>2.028570</td></tr>
            </tbody></table></div>
            <div class="tab-pane" id="cat_t"><table><tbody>#{rows}</tbody></table></div>
          </div>
        HTML
        Oj.dump({ "html" => html, "selecthtml" => "", "datehtml" => date }, mode: :compat)
      end

      # Christmas and Boxing Day fall back to the 24th's publication, which is kept once.
      it "fetches rates for a date range over holidays" do
        dataset = adapter.fetch(after: Date.new(2025, 12, 23), upto: Date.new(2025, 12, 29))

        _(dataset.map { |r| r[:date] }.uniq.sort).must_equal([Date.new(2025, 12, 24), Date.new(2025, 12, 29)])
        _(dataset.map { |r| r[:quote] }.uniq).must_equal(["BBD"])
      end

      it "quotes the transfer currencies against BBD" do
        dataset = adapter.fetch(after: Date.new(2025, 12, 23), upto: Date.new(2025, 12, 29))
        bases = dataset.select { |r| r[:date] == Date.new(2025, 12, 29) }.map { |r| r[:base] }

        _(bases.sort).must_equal(["BZD", "CAD", "EUR", "GBP", "GYD", "USD", "XCD"])
      end

      it "parses the Telegraphic Transfer tab as midpoints" do
        records = adapter.parse(response)
        usd = records.find { |r| r[:base] == "USD" }

        _(usd[:date]).must_equal(Date.new(2026, 12, 11))
        _(usd[:quote]).must_equal("BBD")
        _(usd[:rate]).must_equal(2.010715)
        _(usd[:bid]).must_equal(1.99375)
        _(usd[:ask]).must_equal(2.02768)
      end

      it "keys records on the date the response is labelled with" do
        records = adapter.parse(response(date: "<span>24-Dec-2025</span>"))

        _(records.map { |r| r[:date] }.uniq).must_equal([Date.new(2025, 12, 24)])
      end

      it "skips currencies it does not know" do
        rows = "<tr><td>Some Dollar</td><td>1.0</td><td>1.1</td></tr><tr><td>Euro</td><td>2.1</td><td>2.2</td></tr>"
        records = adapter.parse(response(rows:))

        _(records.map { |r| r[:base] }).must_equal(["EUR"])
      end

      it "raises when the response has no date" do
        _ { adapter.parse(response(date: "")) }.must_raise(RuntimeError)
      end

      it "raises when the transfer table is missing" do
        json = Oj.dump({ "html" => "", "selecthtml" => "", "datehtml" => "<span>11-Dec-2026</span>" }, mode: :compat)

        _ { adapter.parse(json) }.must_raise(RuntimeError)
      end

      it "never requests dates before the archive starts" do
        _(adapter.fetch(after: Date.new(2009, 12, 1), upto: Date.new(2010, 1, 3))).must_equal([])
      end
    end
  end
end
