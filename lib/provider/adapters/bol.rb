# frozen_string_literal: true

require "nokogiri"

require "provider/adapters/adapter"

class Provider < Sequel::Model(:providers)
  module Adapters
    # Bank of the Lao P.D.R. Publishes two series against the Lao kip (LAK) on Lao working days:
    #
    # - BOL.EXCHANGE, the "Exchange Rate" table: buy and sell rates for 14 currencies (21 until about 2021), one date
    #   per request, from 2018-12-04. BOL publishes no mid, so the rate is the midpoint.
    # - BOL.REFERENCE, the official USD reference rate, over a date range, from 2018-01-02.
    #
    # Both pages are forms that POST back to themselves. Ranges beyond about half a year come back empty, so the
    # reference rate is fetched per backfill window.
    #
    # Rates are LAK per 1 foreign unit (JPY, KRW and VND included), so LAK goes in quote. Numbers use "." for thousands
    # and "," for decimals: "22.511" is 22511 and "140,68" is 140.68.
    class BOL < Adapter
      EXCHANGE_URL = "https://www.bol.gov.la/en/ExchangRate"
      REFERENCE_URL = "https://www.bol.gov.la/en/referencerate"
      ALIASES = { "SDR" => "XDR" }.freeze
      # The table is empty before this date, while the reference rate starts eleven months earlier.
      EXCHANGE_START = Date.new(2018, 12, 4)

      class << self
        # The table takes one date per request.
        def backfill_range = 30
      end

      # Reads after as exclusive.
      def fetch(after: nil, upto: nil)
        upto ||= Date.today
        from = after + 1
        return [] if from > upto

        reference = http.post(REFERENCE_URL, form: { from_date: date_param(from), to_date: date_param(upto) })
        records = parse_reference(reference.to_s)
        [from, EXCHANGE_START].max.upto(upto) do |date|
          sleep(0.5)
          records.concat(parse_exchange(http.post(EXCHANGE_URL, form: { date: date_param(date) }).to_s, date:))
        end

        records
      end

      def parse_exchange(html, date:)
        rows(html).filter_map do |cells|
          next unless cells.size == 6

          code = cells[3]
          buy = number(cells[4])
          sell = number(cells[5])
          next unless buy && sell

          { dataset: "BOL.EXCHANGE", date:, base: ALIASES.fetch(code, code), quote: "LAK", rate: midpoint(buy, sell),
            **prices(bid: buy, ask: sell), }
        end
      end

      def parse_reference(html)
        rows(html).filter_map do |cells|
          next unless cells.size == 6
          raise "BOL: unexpected reference rate currency #{cells[2].inspect}" unless cells[2] == "KIP/USD"

          rate = number(cells[1])
          next unless rate

          { dataset: "BOL.REFERENCE", date: Date.strptime(cells[4], "%d-%m-%Y"), base: "USD", quote: "LAK", rate: }
        end
      end

      private

      def rows(html)
        table = Nokogiri::HTML.parse(html).at_css("table")
        raise "BOL: no rates table in response" unless table

        table.css("tbody tr").map { |row| row.css("td").map { |cell| cell.text.strip } }
      end

      def number(text)
        Float(text.delete(".").tr(",", "."), exception: false)
      end

      def date_param(date) = date.strftime("%d-%m-%Y")
    end
  end
end
