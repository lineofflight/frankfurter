# frozen_string_literal: true

require "json"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Central Bank of The Gambia. Publishes "Daily Valuation Rates" — indicative exchange rates for 32 foreign
    # currencies against the Gambian dalasi (GMD).
    #
    # Per-currency JSON time series at https://www.cbg.gm/ajax/indicative-exchange-rates/{ISO}. Each endpoint returns
    # the entire archive as a [[epoch_ms, rate], ...] array, so backfill iterates the known currency list and filters by
    # date in memory. The archive reaches back to 2000-01-07 for USD/EUR/GBP; XOF starts 2005, and the remaining
    # currencies start 2019-11-18.
    #
    # Cadence: weekly (~52/yr) from 2000 to 2023, then business-daily from 2024-01 onward. Faithful relay — gaps from
    # the weekly era are preserved as published.
    #
    # Direction: provider records "1 FOREIGN = X GMD" (e.g. 1 USD = 72.39 GMD), so foreign currency is the base and GMD
    # is the quote, matching other pivot-in-quote adapters (NBG, BBK, CBN).
    #
    # WAUA (West African Unit of Account) is published but is not ISO 4217 and is therefore not requested. Rates are
    # returned at two-decimal precision, which floors very-high-denomination currencies (GNF, VND-equivalents) to 0.01;
    # this matches what CBG publishes via this endpoint. Four currencies are quoted per 100 units and the CFA franc per
    # 5000 (UNITS), and figures of 1,000 or more lose everything past the thousands separator (TRUNCATED).
    class CBG < Adapter
      BASE_URL = "https://www.cbg.gm/ajax/indicative-exchange-rates/"
      # Currencies listed on the CBG Daily Valuation Rates table, excluding the GMD pivot and the non-ISO WAUA
      # composite.
      CURRENCIES = [
        "USD",
        "EUR",
        "GBP",
        "CHF",
        "SEK",
        "CAD",
        "XOF",
        "NOK",
        "DKK",
        "SAR",
        "JPY",
        "AUD",
        "TWD",
        "LKR",
        "THB",
        "PHP",
        "NZD",
        "AED",
        "KWD",
        "NGN",
        "HKD",
        "ZAR",
        "EGP",
        "CNY",
        "BRL",
        "INR",
        "GHS",
        "SLL",
        "TRY",
        "GNF",
        "XDR",
        "SGD",
      ].freeze

      # The SLL series carries the new leone after the 2022 redenomination without changing its label: 0.01 GMD until
      # August 2021 (the old leone, floored to two decimals), then zeros, then 4.11 on 2022-07-12.
      SUCCESSORS = { "SLL" => ["SLE", Date.new(2022, 7, 1)] }.freeze

      # The valuation table quotes these per 100 units and the CFA franc per 5000, as the PDF beside it labels them
      # ("DANISH KRONE (100)", "CFA FRANC (5000)") and the JSON omits. Each holds across the series: the implied USD
      # cross sits at about 100 times (JPY since 2007, the krones since 2019) and 5000 times (XOF since 2005) other
      # providers' rates on the same dates.
      UNITS = { "JPY" => 100, "DKK" => 100, "NOK" => 100, "SEK" => 100, "XOF" => 5000 }.freeze

      # The JSON casts the table's figures to numbers with the thousands separator left in, so the krone's 1,050.55
      # arrives as 1 (DKK on most days since 2024-08). In a series quoted in the hundreds, a whole number under 100 can
      # only be that truncation; the published figure is unrecoverable, so the day is skipped. A mistyped figure with
      # decimals (NOK 0.05 on 2025-10-15) is the source's own and stays.
      TRUNCATED = ["DKK", "NOK", "SEK"].freeze

      def fetch(after: nil, upto: nil)
        CURRENCIES.flat_map do |code|
          records = fetch_currency(code)
          records = records.select { |r| r[:date] > after } if after
          records = records.select { |r| r[:date] <= upto } if upto
          records
        end
      end

      def parse(json, code)
        data = json.is_a?(String) ? JSON.parse(json) : json
        raise "CBG: expected JSON array for #{code}, got #{data.class}" unless data.is_a?(Array)

        data.filter_map do |entry|
          next unless entry.is_a?(Array) && entry.size == 2

          epoch_ms, value = entry
          next if epoch_ms.nil? || value.nil?

          rate = Float(value)
          next if rate.zero?
          next if TRUNCATED.include?(code) && rate < 100 && (rate % 1).zero?

          date = Time.at(Integer(epoch_ms) / 1000).utc.to_date
          { date:, base: historical_code(code, date), quote: "GMD", rate: rate / UNITS.fetch(code, 1) }
        end
      end

      private

      def fetch_currency(code)
        response = http.get(BASE_URL + code).to_s
        parse(response, code)
      end
    end
  end
end
