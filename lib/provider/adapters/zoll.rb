# frozen_string_literal: true

require "bigdecimal"
require "date"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # German Customs (Zoll). Publishes the monthly customs valuation rates in foreign units per euro, in two tables:
    # currencies the ECB quotes, at its reference rate on the penultimate Wednesday of the month before, and the rest,
    # set by the Generalzolldirektion. Frequency monthly, so these never blend.
    #
    # A row is dated on the first day it applies. Until April 2016 a large move replaced a rate mid-month: Zoll closed
    # the running row early and opened another, which is kept as its own observation.
    #
    # The CSV has no header and doesn't quote its fields, and the note in the eighth may contain the separator. It has a
    # row per country, so shared currencies repeat (XOF, XAF, XCD, XPF), always at the same rate. A blank or zero rate
    # means none was set, such as RUB since April 2022.
    class ZOLL < Adapter
      URL = "https://www.zoll.de/SiteGlobals/Functions/Kurse/KursExport.csv"
      COVERAGE_START = Date.new(2004, 1, 1)

      # The kursart parameter: 1 for currencies the ECB quotes, 2 for the rest.
      TABLES = [1, 2].freeze

      # The Crawl-delay in Zoll's robots.txt, in seconds.
      PAUSE = 180

      # The February 2009 row prices the old manat under the new code: 20092.5 "TMT" per euro, between 18411 TMM in
      # January and 3.6765 TMT in March.
      PREDECESSORS = {
        "TMT" => ["TMM", Date.new(2009, 3, 1)],
      }.freeze

      class << self
        # Next month's rates appear from the penultimate Wednesday, up to two weeks ahead; a month covers any slack.
        def lead_days = 31
      end

      # Reads after as inclusive: the tables may not appear together, and the later one shares the date already stored.
      def fetch(after: nil, upto: nil)
        from = [after || COVERAGE_START, COVERAGE_START].max
        to = upto || (Date.today >> 1)

        records = TABLES.flat_map.with_index do |table, index|
          sleep(PAUSE) if index.positive?
          parse(http.get(URL, params: params(table, from, Date.new(to.year, to.month, -1))).to_s)
        end

        records.select { |r| r[:date].between?(from, to) }
      end

      def parse(csv)
        # Drop the byte order mark, which is all an empty export contains.
        lines = csv.dup.force_encoding(Encoding::UTF_8).delete_prefix("\uFEFF").lines(chomp: true)

        records = lines.reject(&:empty?).filter_map do |line|
          _country, _iso_country, value, code, start = fields = line.split(";", -1)
          raise "ZOLL: unexpected row #{line[0, 80].inspect}" if fields.size < 8

          next if value.empty?

          # Decimal input keeps every digit of the bolívar's 2020 and 2021 rates, which have more than a float holds
          # through ingestion.
          rate = BigDecimal(value.tr(",", "."))
          next unless rate.positive?

          date = Date.strptime(start, "%d.%m.%Y")
          { date:, base: "EUR", quote: historical_code(code, date), rate: }
        end

        records.uniq { |r| [r[:date], r[:quote]] }
      end

      private

      def params(table, from, to)
        {
          view: "csvexportkursesearchresultzoll",
          kursart: table,
          startdatum_tag2: from.strftime("%d"),
          startdatum_monat2: from.strftime("%m"),
          startdatum_jahr2: from.year,
          enddatum_tag2: to.strftime("%d"),
          enddatum_monat2: to.strftime("%m"),
          enddatum_jahr2: to.year,
          sort: "asc",
          spalte: "gueltigkeit",
        }
      end
    end
  end
end
