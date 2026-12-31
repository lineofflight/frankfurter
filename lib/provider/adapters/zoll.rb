# frozen_string_literal: true

require "bigdecimal"
require "date"
require "json"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # German Customs (Zoll). Publishes the monthly customs valuation rates in foreign units per euro, in two tables:
    # currencies the ECB quotes, at its reference rate on the penultimate Wednesday of the month before, and the rest,
    # set by the Generalzolldirektion. Frequency monthly, so these never blend.
    #
    # Each table is an open data file holding the whole history, published under dl-de/by-2-0. The URLs are the
    # permanent redirect targets of https://www.zoll.de/opendata/kurse-notiert-json and
    # https://www.zoll.de/opendata/kurse-nichtnotiert-json, the links in the GovData catalog.
    #
    # A row is dated on the first day it applies. Until April 2016 a large move replaced a rate mid-month: Zoll closed
    # the running row early and opened another, which is kept as its own observation.
    #
    # There is a row per country, so shared currencies repeat (XOF, XAF, XCD, XPF), always at the same rate. A blank or
    # zero rate means none was set, such as RUB since April 2022.
    class ZOLL < Adapter
      URLS = [
        "https://medien.zoll.bund.de/daten/opendata/zoll_notierte-kurse.json",
        "https://medien.zoll.bund.de/daten/opendata/zoll_nicht-notierte-kurse.json",
      ].freeze

      # The February 2009 row prices the old manat under the new code: 20092.5 "TMT" per euro, between 18411 TMM in
      # January and 3.6765 TMT in March.
      PREDECESSORS = {
        "TMT" => ["TMM", Date.new(2009, 3, 1)],
      }.freeze

      class << self
        # Next month's rates appear ahead of time: the ECB's from the penultimate Wednesday, the rest usually mid-month.
        def lead_days = 31
      end

      # Reads after as inclusive: the tables may not appear together, and the later one shares the date already stored.
      def fetch(after: nil, upto: nil)
        records = URLS.flat_map { |url| parse(http.get(url).to_s) }

        records.reject { |r| (after && r[:date] < after) || (upto && r[:date] > upto) }
      end

      def parse(json)
        rows = JSON.parse(json)
        raise "ZOLL: expected JSON array, got #{rows.class}" unless rows.is_a?(Array)

        records = rows.filter_map do |row|
          valid = row.is_a?(Hash) && row.key?("kurs") && row.key?("startdatum")
          # A row without a rate may omit the code, as Bulgaria's does after it joined the euro.
          valid &&= row.key?("iso3") || row["kurs"].to_s.empty?
          raise "ZOLL: unexpected row #{row.inspect[0, 80]}" unless valid

          value = row["kurs"].to_s
          code = row["iso3"].to_s
          next if value.empty? || code.empty?

          # Decimal input keeps every digit of the bolívar's 2020 and 2021 rates, which have more than a float holds
          # through ingestion.
          rate = BigDecimal(value.tr(",", "."))
          next unless rate.positive?

          date = Date.strptime(row["startdatum"], "%d.%m.%Y")
          { date:, base: "EUR", quote: historical_code(code, date), rate: }
        end

        records.uniq { |r| [r[:date], r[:quote]] }
      end
    end
  end
end
