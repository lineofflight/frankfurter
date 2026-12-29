# frozen_string_literal: true

require "json"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Canada Border Services Agency. Publishes the CAD value of one unit of ~150 currencies for customs valuation: 23
    # from the Bank of Canada, dated the day after the bank's own observation, and the rest set by the agency. Foreign
    # is the base and CAD the quote.
    #
    # Each row carries the first and last day it applies to and is stored on the first. Most of the agency's own rates
    # were weekly or monthly until May 2021. Weekends have had rows of their own only since September 2024.
    class CBSA < Adapter
      URL = "https://bcd-api-dca-ipa.cbsa-asfc.cloud-nuage.canada.ca/exchange-rate-lambda/exchange-rates"

      # A response stops here without saying so. A day has ~155 rows, 173 at most so far.
      LIMIT = 5000

      # Codes that name no currency, each on one unchanging value (1.0003, 1 and 0.000001) since May 2021.
      PLACEHOLDERS = ["ERP", "SKL", "XXD"].freeze

      class << self
        def backfill_range = 20

        # A correction can follow the rows it replaces, as on 2022-08-05. A daily run refetches the newest stored day,
        # so one made since then logs a warning.
        def revises? = true
      end

      def fetch(after: nil, upto: nil)
        start_date = [after, earliest_date].compact.max
        end_date = upto || latest_date
        return [] if start_date > end_date

        parse(http.get(URL, params: { startDate: start_date.iso8601, endDate: end_date.iso8601, limit: LIMIT }).to_s)
      end

      def parse(json)
        rows = JSON.parse(json).fetch("ForeignExchangeRates")
        raise "CBSA: response reached the #{LIMIT}-row limit" if rows.size >= LIMIT

        # Some rows come twice. The copies differ only on 2022-08-05, when a batch that repeated the previous day's Bank
        # of Canada rates was followed by the right ones, so the later row wins.
        rows.sort_by { |row| row.fetch("ExchangeRateId") }.filter_map { |row| record(row) }
          .to_h { |record| [record.values_at(:date, :base, :quote), record] }.values
      end

      private

      def record(row)
        base = row.dig("FromCurrency", "Value")
        quote = row.dig("ToCurrency", "Value")
        return if base == quote || PLACEHOLDERS.include?(base)

        # Zero stands for a rate the agency doesn't have.
        rate = Float(row.fetch("Rate"))
        return unless rate.positive?

        { date: Date.iso8601(row.fetch("ExchangeRateEffectiveTimestamp")[0, 10]), base:, quote:, rate: }
      end

      # The API answers 400 to a start date more than nine years before tomorrow. A day inside that allows for clocks
      # that disagree.
      def earliest_date
        (Date.today + 2) << (9 * 12)
      end

      # A day's rows appear the afternoon before, first with the previous Bank of Canada rates, and are final by
      # midnight in Ottawa. Backfill never overwrites, so take a day only once it has started there. Standard time,
      # UTC-5, is the later of its two midnights.
      def latest_date
        (Time.now.utc - (5 * 60 * 60)).to_date
      end
    end
  end
end
