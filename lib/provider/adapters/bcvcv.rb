# frozen_string_literal: true

require "date"
require "json"
require "nokogiri"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Banco de Cabo Verde. Publishes daily buying and selling rates for 13 currencies against the Cape Verdean escudo
    # (CVE), compiled from the ECB's euro reference rates through the escudo's peg of 110.265 per euro. History reaches
    # back to 2019-01-01.
    #
    # The rates page takes a date range in its query string (the search form posts back and redirects there) and returns
    # the latest table plus one chart per currency whose data attributes hold the daily buy and sell series for the
    # whole range. The charts are titled by country, so the table maps each title to its ISO code and unit (100 for CHF,
    # DKK, JPY, NOK, SEK, XOF and CNY). A year comes back in one request.
    #
    # Rates are CVE per unit of foreign currency (1 USD = 101.58 CVE), so foreign goes in base and CVE in quote. Buy and
    # sell are coerced to a mid via midpoint.
    class BCVCV < Adapter
      URL = "https://www.bcv.cv/pt/PoliticaMonetaria/EstatisticasCambiais/Paginas/Estatisticas_Cambiais.aspx"
      COVERAGE_START = Date.new(2019, 1, 1)
      NO_RESULTS = "Não existem resultados"

      class << self
        def backfill_range = 365
      end

      def fetch(after: nil, upto: nil)
        start_date = after || COVERAGE_START
        end_date = upto || Date.today
        return [] if start_date > end_date

        params = { "_sd" => start_date.strftime("%d.%m.%Y"), "_fd" => end_date.strftime("%d.%m.%Y") }
        parse(http.get(URL, params:).to_s).select { |r| r[:date].between?(start_date, end_date) }
      end

      def parse(html)
        doc = Nokogiri::HTML(html)
        charts = doc.css("canvas.chart").uniq { |chart| chart["data-title"] }
        if charts.empty?
          return [] if html.include?(NO_RESULTS)

          raise "BCVCV: no rate charts on #{URL}"
        end

        currencies = extract_currencies(doc)
        records = charts.flat_map do |chart|
          code, unit = currencies.fetch(chart["data-title"]) { raise "BCVCV: no table row for #{chart["data-title"]}" }
          series(chart).filter_map { |date, buy, sell| record(date, code, unit, buy, sell) }
        end

        # A chart occasionally lists a date twice with the same values (GBP on 2024-11-18, ZAR on 2025-06-11).
        records.uniq { |r| [r[:date], r[:base]] }
      end

      private

      def record(date, code, unit, buy, sell)
        return unless buy&.positive? && sell&.positive?

        components = prices(bid: buy, ask: sell, unit:)
        { date:, base: code, quote: "CVE", rate: midpoint(components[:bid], components[:ask]), **components }
      end

      def series(chart)
        labels = JSON.parse(chart["data-labels"])
        data = JSON.parse(chart["data-series"]).to_h { |s| [s["label"], s["data"]] }
        buy = data.fetch("Compra")
        sell = data.fetch("Venda")
        unless buy.size == labels.size && sell.size == labels.size
          raise "BCVCV: series length mismatch for #{chart["data-title"]}"
        end

        labels.map.with_index { |label, i| [Date.strptime(label, "%d/%m/%Y"), buy[i], sell[i]] }
      end

      # Country name => [ISO code, unit], from the rates table the charts accompany.
      def extract_currencies(doc)
        rows = doc.css("table.table tbody tr").map { |tr| tr.css("td").map { |td| td.text.strip } }
        rows.select { |cells| cells.size >= 3 }.to_h { |country, code, unit| [country, [code, Integer(unit)]] }
      end
    end
  end
end
