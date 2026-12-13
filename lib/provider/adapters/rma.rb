# frozen_string_literal: true

require "nokogiri"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Royal Monetary Authority of Bhutan. Publishes notes and TT buying and selling rates for 12 currencies against the
    # ngultrum (BTN), from 2024-04-29. Most days are weekdays, but some weekends carry a table too, either a repeat of
    # Friday's or a fresh one, so every calendar day is requested.
    #
    # The page is a Django form: a GET sets the csrftoken cookie and renders the token, then a POST with that token and
    # `date` returns the day's table, or "No Data Available for selected date". The token holds for the whole session,
    # so a fetch is one GET and a POST per day.
    #
    # Rates are BTN per unit of foreign currency (JPY per 100), so foreign goes in base and BTN in quote, as NBG and
    # BBK. There is no published mid, and DKK, NOK and SEK have no notes rates, so the rate is the midpoint of the TT
    # buy and sell columns. The euro is listed as EURO. A day's table tracks the previous day's market, as SAMA's does.
    #
    # Licence: no terms page, only a liability disclaimer and an "All Rights Reserved" footer. Ships under the #611 rule
    # with attribution and a courtesy notice.
    class RMA < Adapter
      URL = "https://www.rma.org.bt/exchangeRates/"
      ALIASES = { "EURO" => "EUR" }.freeze
      UNITS = { "JPY" => 100 }.freeze

      class << self
        def backfill_range = 30
      end

      def fetch(after: nil, upto: nil)
        end_date = upto || Date.today
        start_date = after ? after + 1 : end_date
        return [] if start_date > end_date

        page = http.get(URL)
        cookies = page.headers.get("Set-Cookie").map { |c| c.split(";").first }.join("; ")
        token = page.to_s[/name="csrfmiddlewaretoken" value="([^"]+)"/, 1]
        raise "RMA: CSRF token not found on #{URL}" unless token

        (start_date..end_date).flat_map do |date|
          sleep(1)
          html = http.headers("Cookie" => cookies, "Referer" => URL)
            .post(URL, form: { csrfmiddlewaretoken: token, date: date.iso8601 }).to_s
          parse(html, date:)
        end
      end

      def parse(html, date:)
        return [] if html.include?("No Data Available")

        table = Nokogiri::HTML.parse(html).at_css("table#dataTable") || raise("RMA: no rates table for #{date}")
        rows = table.css("tbody tr").map { |row| row.css("td") }.select { |cells| cells.length >= 5 }
        codes = rows.map { |cells| code(cells[0]) }
        # A code listed twice means the labels slipped: on 2025-03-01 EURO repeats, USD is gone, and every row after the
        # repeat carries the next currency's label. No label on such a table can be trusted.
        return [] if codes.compact.uniq.size < codes.compact.size

        rows.zip(codes).filter_map do |cells, code|
          buy = Float(cells[3].text.strip, exception: false)
          sell = Float(cells[4].text.strip, exception: false)
          next unless code && buy&.positive? && sell&.positive?

          unit = UNITS.fetch(code, 1)
          {
            date:,
            base: code,
            quote: "BTN",
            rate: midpoint(buy, sell) / unit,
            **prices(bid: buy, ask: sell, unit:),
          }
        end
      end

      private

      def code(cell)
        label = cell.at_css("p")&.text&.strip
        code = ALIASES.fetch(label, label)
        code if code&.match?(/\A[A-Z]{3}\z/)
      end
    end
  end
end
