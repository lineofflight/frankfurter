# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/cbl"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe CBL do
      let(:adapter) { CBL.new }

      def page(*rows)
        cells = rows.map do |date, name, unit, average, sell, buy|
          <<~HTML
            <tr>
              <td class="uk-text-nowrap"><span class="uk-hidden@m uk-text-bold">Date: </span>#{date}</td>
              <td><span class="uk-hidden@m uk-text-bold">Currency: </span>#{name}</td>
              <td><span class="uk-hidden@m uk-text-bold">Unit: </span>#{unit}</td>
              <td class="uk-text-nowrap"><span class="uk-hidden@m uk-text-bold">Average: </span>#{average}&nbspLYD</td>
              <td class="uk-text-nowrap"><span class="uk-hidden@m uk-text-bold">Sell: </span>#{sell}&nbspLYD</td>
              <td class="uk-text-nowrap"><span class="uk-hidden@m uk-text-bold">Buy: </span>#{buy}&nbspLYD</td>
            </tr>
          HTML
        end

        <<~HTML
          <table id="currency-table">
            <thead><tr><th>Date</th><th>Currency</th><th>Unit</th><th>Average</th><th>Sell</th><th>Buy </th></tr></thead>
            <tbody>#{cells.join}</tbody>
          </table>
        HTML
      end

      def rate(records, code)
        records.find { |r| r[:base] == code }&.fetch(:rate)
      end

      describe "live" do
        before { VCR.insert_cassette("cbl", match_requests_on: [:method, :uri, :body]) }
        after { VCR.eject_cassette }

        it "fetches a few days of rates" do
          dataset = adapter.fetch(after: Date.new(2026, 12, 6), upto: Date.new(2026, 12, 10))

          _(dataset.map { |r| r[:date] }.uniq.sort).must_equal((Date.new(2026, 12, 7)..Date.new(2026, 12, 10)).to_a)
          _(dataset.map { |r| r[:base] }.uniq.size).must_equal(20)
          _(dataset.map { |r| r[:quote] }.uniq).must_equal(["LYD"])
          _(dataset).must_be(:all?) { |r| r[:rate].positive? }
        end
      end

      it "stores the published average, with buy and sell as bid and ask" do
        records = adapter.parse(page(["2026-12-10", "American Dollar", "One Dollar", "6.4962", "6.5124", "6.4799"]))

        _(records).must_equal([{ date: Date.new(2026, 12, 10), base: "USD", quote: "LYD", rate: 6.4962,
                                 bid: 6.4799, ask: 6.5124, mid: 6.4962, }])
      end

      it "maps currency names to codes and divides by the unit" do
        rows = [
          ["2026-12-10", "Japanese 100 Yen", "100 Yen", "4.04", "4.05", "4.03"],
          ["2026-12-10", "10- Algerian Dinar", "10 Dinars", "0.469", "0.47", "0.468"],
          ["2026-12-10", "10 Russian Ruble", "10 Ruble", "0.794", "0.794", "0.794"],
          ["2026-12-10", "Saudi Arabian Riyal ", "One Riyal", "1.7303", "1.7346", "1.726"],
          ["2026-12-10", "Pound", "One Pound", "8.4684", "8.4896", "8.4472"],
        ]
        records = adapter.parse(page(*rows))

        _(records.to_h { |r| [r[:base], r[:rate]] }).must_equal(
          {
            "JPY" => 0.0404, "DZD" => 0.0469, "RUB" => 0.0794, "SAR" => 1.7303, "GBP" => 8.4684,
          },
        )
      end

      it "reads every row per one unit before March 2016" do
        rows = [
          ["2016-01-31", "Japanese 100 Yen", "100 Yen", "0.0116", "0.0117", "0.0116"],
          ["2016-01-31", "100 Mauritanian Ouguiya", "100 Ouguiya", "0.0041", "0.0041", "0.0041"],
        ]
        records = adapter.parse(page(*rows))

        _(rate(records, "JPY")).must_equal(0.0116)
        _(rate(records, "MRO")).must_equal(0.0041)
      end

      it "reads the CFA franc per 100 from March 2016 to May 2020" do
        _(rate(adapter.parse(page(["2016-03-05", "African Franc", "Franc", "0.2319", "0.2325", "0.2313"])), "XAF"))
          .must_equal(0.002319)
        _(rate(adapter.parse(page(["2020-05-31", "African Franc", "Franc", "0.24", "0.24", "0.24"])), "XAF"))
          .must_equal(0.0024)
        _(rate(adapter.parse(page(["2020-06-02", "African Franc", "Franc", "0.0024", "0.0024", "0.0024"])), "XAF"))
          .must_equal(0.0024)
      end

      it "reads the ouguiya as 100 MRO before 2018 and 10 MRU after" do
        name = "100 Mauritanian Ouguiya"
        before = adapter.parse(page(["2017-12-31", name, "100 Ouguiya", "0.3856", "0.3866", "0.3846"]))
        after = adapter.parse(page(["2026-12-10", name, "100 Ouguiya", "1.59", "1.59", "1.59"]))

        _(before.first.slice(:base, :rate)).must_equal({ base: "MRO", rate: 0.003856 })
        _(after.first.slice(:base, :rate)).must_equal({ base: "MRU", rate: 0.159 })
      end

      it "takes the Arabic dollar label as USD only from 2021" do
        rows = [
          ["2020-06-01", "الدولار الأمريكي", "One Dollar", "0.2103", "0.2109", "0.2098"],
          ["2021-01-06", "الدولار الأمريكي", "One Dollar", "4.4388", "4.4499", "4.4277"],
        ]
        records = adapter.parse(page(*rows))

        _(records.map { |r| [r[:date], r[:base], r[:rate]] }).must_equal([[Date.new(2021, 1, 6), "USD", 4.4388]])
      end

      it "skips unknown currencies" do
        _(adapter.parse(page(["2026-12-10", "Klingon Darsek", "One Darsek", "1.0", "1.0", "1.0"]))).must_be_empty
      end

      it "returns nothing for a range without rates" do
        html = '<div class="uk-alert uk-padding error-msg"><div class="uk-h3">No results found!</div></div>'

        _(adapter.parse(html)).must_be_empty
      end

      it "raises when the page has neither a table nor the no-results notice" do
        _ { adapter.parse("<html><body>Maintenance</body></html>") }.must_raise(RuntimeError)
      end
    end
  end
end
