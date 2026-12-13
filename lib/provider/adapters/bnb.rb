# frozen_string_literal: true

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Bulgarian National Bank. Historical lev rates, 1991-02-19 to 2025-12-30, from the period CSV download of its
    # exchange rate statistics. Since Bulgaria joined the euro on 2026-01-01 the same page republishes the ECB euro
    # reference rates in another layout, so the adapter stops at the last lev date.
    #
    # Each row is one date followed by a group per currency: code, units, lev per those units and its reciprocal, with
    # "n/a" where BNB didn't quote the currency. The adapter keeps the lev side, in BNB's direction (foreign in base,
    # lev in quote).
    #
    # Rows keep BNB's dates, which before 1999 are the day a rate applied: their crosses match the previous business
    # day's Frankfurt fixing. From 1999 they match the ECB reference rates of the same day.
    class BNB < Adapter
      URL = "https://www.bnb.bg/Statistics/StExternalSector/StExchangeRates/StERForeignCurrencies/index.htm"
      LAST_DATE = Date.new(2025, 12, 31)
      TITLE = "Foreign Exchange Rates of the Bulgarian lev"

      # BNB labels the whole series BGN, but rows before the 1000:1 redenomination price the old lev: USD is 1909.8037
      # on 1999-07-02 and 1.91148 on 1999-07-05.
      PREDECESSORS = { "BGN" => ["BGL", Date.new(1999, 7, 5)] }.freeze

      # BNB quotes the Irish pound as IRP until 1993 and as IEP from 1994.
      ALIASES = { "IRP" => "IEP" }.freeze

      # YUG, 1992-1993, spans two Yugoslav dinars (YUN, then YUR from 1992-07-01) with no break at the reform, and the
      # code itself names a third, the January 1994 dinar. There's no code that fits the series.
      SKIPPED = ["YUG"].freeze

      class << self
        # The download refuses windows much longer than three months, answering with an HTML page instead.
        def backfill_range = 90
      end

      def fetch(after: nil, upto: nil)
        start = after || Date.new(1991, 1, 1)
        finish = [upto || LAST_DATE, LAST_DATE].min
        return [] if start > finish

        parse(http.get(URL, params: params(start, finish)).to_s)
      end

      def parse(csv)
        lines = csv.delete_prefix("\uFEFF").lines(chomp: true)
        title = lines.first.to_s
        raise "BNB: expected the lev rates CSV, got #{title[0, 80].inspect}" unless title.start_with?(TITLE)

        lines.drop(2).reject { |line| line.strip.empty? }.flat_map do |line|
          fields = line.split(",").map(&:strip)
          date = Date.strptime(fields.shift, "%d.%m.%Y")
          quote = historical_code("BGN", date)

          fields.each_slice(4).filter_map do |code, units, value, _reciprocal|
            next unless code&.match?(/\A[A-Z]{3}\z/) && !SKIPPED.include?(code)

            units = Integer(units, exception: false)
            rate = Float(value, exception: false)
            next unless units&.positive? && rate&.positive?

            { date:, base: ALIASES.fetch(code, code), quote:, rate: rate / units }
          end
        end
      end

      private

      def params(start, finish)
        {
          downloadOper: "true",
          group1: "second",
          periodStartDays: start.strftime("%d"),
          periodStartMonths: start.strftime("%m"),
          periodStartYear: start.year,
          periodEndDays: finish.strftime("%d"),
          periodEndMonths: finish.strftime("%m"),
          periodEndYear: finish.year,
          search: "true",
          showChart: "false",
          showChartButton: "false",
          type: "CSV",
          lang: "EN",
        }
      end
    end
  end
end
