# frozen_string_literal: true

require "json"
require "nokogiri"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Central Bank of the Republic of China (Taiwan). Publishes daily interbank spot rates for 15+ currencies against
    # the US dollar. Rates are captured at 16:00 Taipei time (08:00 UTC). The API returns the full historical dataset
    # (no server-side date filtering); client-side filtering is applied. Historical data available from 1993-01-05.
    #
    # This open-data file (BP01D01) regenerates nightly (meta.prepared updates daily) but its content is refreshed only
    # in monthly batches in arrears (meta.last_updated): a month's daily rows all land early in the following month. The
    # provider cadence is therefore "monthly", not "daily". CBC also lists the NTD/USD interbank closing rate every
    # business day, the same series as the file's TWD column, so TWD comes from that list for dates the file doesn't
    # have yet. The other currencies still lag by about a month.
    class CBC < Adapter
      API_URL = "https://cpx.cbc.gov.tw/API/DataAPI/Get?FileName=BP01D01"
      # NTD/USD interbank closing rates, newest first. The first page of 60 reaches about three months back.
      CLOSING_URL = "https://www.cbc.gov.tw/tw/lp-645-1-1-60.html"
      # Days before the newest stored row to revisit the file. The closing rate keeps TWD, and so the row backfill
      # resumes from, up to a month ahead of the file's next batch. Three months still catches a batch a month late.
      LOOKBACK = 92
      # Column index => [quote, base] Most rates are quoted as foreign currency per 1 USD (quote=X, base=USD). GBP, AUD,
      # EUR are quoted as USD per 1 unit (quote=USD, base=X). Columns 15-17 (DEM, FRF, NLG) contain historical data
      # pre-2002.
      COLUMNS = {
        1 => ["TWD", "USD"],
        2 => ["JPY", "USD"],
        3 => ["USD", "GBP"],
        4 => ["HKD", "USD"],
        5 => ["KRW", "USD"],
        6 => ["CAD", "USD"],
        7 => ["SGD", "USD"],
        8 => ["CNY", "USD"],
        9 => ["USD", "AUD"],
        10 => ["IDR", "USD"],
        11 => ["THB", "USD"],
        12 => ["MYR", "USD"],
        13 => ["PHP", "USD"],
        14 => ["USD", "EUR"],
        15 => ["DEM", "USD"],
        16 => ["FRF", "USD"],
        17 => ["NLG", "USD"],
        18 => ["VND", "USD"],
      }.freeze

      class << self
        # A closing rate is stored before the file covers its date, and backfill never overwrites, so flag any day the
        # file disagrees.
        def revises? = true

        # Yields the revisited days apart from the new ones: backfill refreshes everything derived from a batch that
        # adds a row, and the revisited days are already stored except when a monthly batch lands.
        def fetch_each(after: nil)
          return if after && after >= Date.today

          adapter = new
          if after
            revisited = adapter.fetch(after: after - LOOKBACK, upto: after - 1)
            yield revisited if revisited.any?
          end
          records = adapter.fetch(after:)
          yield records if records.any?
        end
      end

      def fetch(after: nil, upto: nil)
        end_date = upto || Date.today
        records = parse(file_rows, after, end_date)

        # The file wins where both have a date.
        newest = file_rows.filter_map { |row| row.first if row.is_a?(Array) }.max
        start_date = [after, newest && (Date.strptime(newest, "%Y%m%d") + 1)].compact.max
        return records if start_date && start_date > end_date

        records + parse_closing(closing_html, start_date, end_date)
      end

      def parse(rows, start_date = nil, end_date = nil)
        rows.each_with_object([]) do |row, result|
          next unless row.is_a?(Array) && row.length > 1

          date = Date.strptime(row[0], "%Y%m%d")
          next if start_date && date < start_date
          next if end_date && date > end_date

          COLUMNS.each do |index, (quote, base)|
            value = row[index]
            next if value.nil? || value == "-"

            rate = Float(value)
            next if rate.zero?

            result << { date:, base:, quote:, rate: }
          end
        end
      end

      def parse_closing(html, start_date = nil, end_date = nil)
        rows = Nokogiri::HTML.parse(html).css("table.rwd-table tr").filter_map do |row|
          cells = row.css("td").map { |cell| cell.text.strip }
          cells if cells.size == 2
        end
        raise "CBC: no closing rates on #{CLOSING_URL}" if rows.empty?

        rows.filter_map do |date, rate|
          date = Date.strptime(date, "%Y/%m/%d")
          next if start_date && date < start_date
          next if end_date && date > end_date

          { date:, base: "USD", quote: "TWD", rate: Float(rate) }
        end
      end

      private

      def file_rows
        @file_rows ||= JSON.parse(http.get(API_URL).to_s).dig("data", "dataSets") || []
      end

      def closing_html
        @closing_html ||= http.get(CLOSING_URL).to_s
      end
    end
  end
end
