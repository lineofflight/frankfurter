# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/bcvcv"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe BCVCV do
      before do
        VCR.insert_cassette("bcvcv", allow_playback_repeats: true)
      end

      after { VCR.eject_cassette }

      let(:adapter) { BCVCV.new }
      let(:dataset) { adapter.fetch(after: Date.new(2026, 12, 7), upto: Date.new(2026, 12, 11)) }

      it "fetches every currency for every date in the range" do
        _(dataset.map { |r| r[:date] }.uniq.sort).must_equal((7..11).map { |d| Date.new(2026, 12, d) })
        _(dataset.map { |r| r[:base] }.uniq.sort).must_equal(
          ["BRL", "CAD", "CHF", "CNY", "DKK", "EUR", "GBP", "JPY", "NOK", "SEK", "USD", "XOF", "ZAR"],
        )
      end

      it "quotes CVE per unit of foreign currency" do
        usd = dataset.find { |r| r[:base] == "USD" && r[:date] == Date.new(2026, 12, 11) }

        _(usd).must_equal({ date: Date.new(2026, 12, 11), base: "USD", quote: "CVE", rate: 101.58, bid: 101.479,
                            ask: 101.681, mid: nil, })
      end

      it "normalizes per-100 quotes" do
        jpy = dataset.find { |r| r[:base] == "JPY" && r[:date] == Date.new(2026, 12, 11) }

        _(jpy[:bid]).must_equal(0.62952)
        _(jpy[:rate]).must_equal(0.630155)
      end

      it "carries the euro at the peg" do
        eur = dataset.select { |r| r[:base] == "EUR" }

        _(eur.map { |r| r[:rate] }.uniq).must_equal([110.265])
      end

      it "parses a chart per currency" do
        rows = [["Estados Unidos", "USD", "1"], ["Japão", "JPY", "100"]]
        charts = [
          ["Estados Unidos", ["01/06/2026", "02/06/2026"], [100.1, 100.2], [100.3, 100.4]],
          ["Japão", ["01/06/2026", "02/06/2026"], [63.1, 63.2], [63.3, 63.4]],
        ]
        records = adapter.parse(page(rows:, charts:))

        _(records.length).must_equal(4)
        _(records.first).must_equal({ date: Date.new(2026, 6, 1), base: "USD", quote: "CVE", rate: 100.2, bid: 100.1,
                                      ask: 100.3, mid: nil, })
        _(records.find { |r| r[:base] == "JPY" }[:rate]).must_equal(0.632)
      end

      it "drops a date the chart repeats" do
        labels = ["15/11/2024", "18/11/2024", "18/11/2024"]
        charts = [["Reino Unido", labels, [132.4, 131.9, 131.9], [132.7, 132.2, 132.2]]]
        records = adapter.parse(page(rows: [["Reino Unido", "GBP", "1"]], charts:))

        _(records.map { |r| r[:date] }).must_equal([Date.new(2024, 11, 15), Date.new(2024, 11, 18)])
      end

      it "skips non-positive values" do
        charts = [["Brasil", ["01/06/2026", "02/06/2026"], [0, 18.7], [18.7, 18.8]]]
        records = adapter.parse(page(rows: [["Brasil", "BRL", "1"]], charts:))

        _(records.map { |r| r[:date] }).must_equal([Date.new(2026, 6, 2)])
      end

      it "returns empty when the range has no rates" do
        _(adapter.parse("<p>Não existem resultados para esta pesquisa</p>")).must_be_empty
      end

      it "raises on a page without charts" do
        error = assert_raises(RuntimeError) { adapter.parse("<html><body>Câmbios</body></html>") }

        _(error.message).must_match(/BCVCV/)
      end

      it "raises on a chart the table does not name" do
        html = page(rows: [], charts: [["Atlantis", ["01/06/2026"], [1.0], [1.1]]])
        error = assert_raises(RuntimeError) { adapter.parse(html) }

        _(error.message).must_match(/Atlantis/)
      end

      def page(rows:, charts:)
        body = rows.map { |cells| "<tr>#{cells.map { |c| "<td>#{c}</td>" }.join}</tr>" }.join
        canvases = charts.map do |title, labels, buy, sell|
          series = [{ label: "Compra", data: buy }, { label: "Venda", data: sell }]
          "<canvas class=\"chart\" data-title=\"#{title}\" data-labels='#{labels.to_json}' " \
            "data-series='#{series.to_json}'></canvas>"
        end
        "<table class=\"table\"><tbody>#{body}</tbody></table>#{canvases.join}"
      end
    end
  end
end
