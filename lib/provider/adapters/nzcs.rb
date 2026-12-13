# frozen_string_literal: true

require "ox"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # New Zealand Customs Service. Sets rates of exchange for two-week periods and publishes them 11 days ahead, as
    # foreign units per New Zealand dollar (NZD) to two decimals. The feeds date each rate on its period's last day, a
    # Sunday; rows are keyed by the period's first. Frequency fortnightly, so these never blend.
    #
    # The current file holds the period in force and the next. The historic file holds every period since May 1997 and
    # serves backfill.
    #
    # Attribution required (CC BY 4.0): "Source: New Zealand Customs Service and licensed by NZCS for re-use under the
    # Creative Commons Attribution 4.0 International licence." Terms:
    # https://www.customs.govt.nz/about-us/about-this-website/copyright/
    class NZCS < Adapter
      CURRENT_URL = "https://www.customs.govt.nz/media/tybjeibz/currentexchange.xml"
      HISTORIC_URL = "https://www.customs.govt.nz/media/v0pnq1nx/historicexchange.xml"
      PERIOD = 14

      # Date and rate fields per row. A current row carries two periods, a historic row one.
      FIELDS = {
        "exchangeRate" => [["dateNow", "rateNow"], ["dateFuture", "rateFuture"]],
        "historicExchangeRate" => [["date", "rate"]],
      }.freeze

      class << self
        # The next period appears 11 days before it starts, 12 in UTC. A fortnight covers any slack.
        def lead_days = PERIOD
      end

      def fetch(after: nil, upto: nil)
        records = parse(http.get(CURRENT_URL).to_s)
        raise "NZCS: no rates in #{CURRENT_URL}" if records.empty?

        # A window opening more than a period before the current file needs the full history.
        records = parse(http.get(HISTORIC_URL).to_s) if after.nil? || records.map { |r| r[:date] }.min > after + PERIOD

        records.select { |r| (after.nil? || r[:date] > after) && (upto.nil? || r[:date] <= upto) }
      end

      def parse(xml)
        doc = Ox.load(xml)
        FIELDS.flat_map do |element, fields|
          doc.locate("*/#{element}").flat_map do |row|
            quote = text(row, "currencyCode")
            fields.filter_map do |date_field, rate_field|
              period_end = text(row, date_field)
              rate = text(row, rate_field)
              next unless period_end && rate

              { date: Date.parse(period_end) - (PERIOD - 1), base: "NZD", quote:, rate: Float(rate) }
            end
          end
        end
      end

      private

      def text(row, field)
        value = row.locate("#{field}/^Text").first&.strip
        value unless value.nil? || value.empty?
      end
    end
  end
end
