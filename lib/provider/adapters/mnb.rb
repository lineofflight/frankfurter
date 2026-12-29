# frozen_string_literal: true

require "date"
require "ox"
require "zip"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Magyar Nemzeti Bank. Publishes daily official rates against the Hungarian forint (HUF) as one XLSX per calendar
    # year. The first row holds the currency codes, the second the units each is quoted in (100 JPY = X HUF), and the
    # rest one day each, with an Excel serial date in column A. Every workbook has the same columns whatever the year,
    # with blank cells where a currency wasn't quoted. A year with no rates yet has just the first two rows.
    class MNB < Adapter
      URL = "https://www.mnb.hu/arfolyam-letoltes"
      EXCEL_EPOCH = Date.new(1899, 12, 30)

      # Active currencies as of 2026. The workbooks also carry retired ones, some under codes that aren't ISO 4217.
      CURRENCIES = [
        "AUD", "BRL", "CAD", "CHF", "CNY", "CZK", "DKK", "EUR", "GBP", "HKD", "IDR", "ILS", "INR", "ISK", "JPY", "KRW",
        "MXN", "MYR", "NOK", "NZD", "PHP", "PLN", "RON", "RSD", "RUB", "SEK", "SGD", "THB", "TRY", "UAH", "USD", "ZAR",
      ].freeze

      def fetch(after: nil, upto: nil)
        end_date = upto || Date.today
        years = (after || end_date).year..end_date.year
        records = years.flat_map { |year| parse(http.get(URL, params: { year: }).to_s) }
        records.select { |r| (after.nil? || r[:date] >= after) && r[:date] <= end_date }
      end

      def parse(xlsx)
        codes, units, *days = rows(xlsx)
        columns = codes.to_h.select { |_, code| CURRENCIES.include?(code) }
        raise "MNB: no currency codes in workbook" if columns.empty?

        units = columns.to_h { |column, _| [column, Integer(units[column])] }
        days.flat_map do |day|
          date = EXCEL_EPOCH + Integer(day["A"])
          columns.filter_map do |column, base|
            value = day[column].to_s
            next if value.empty?

            rate = Float(value) / units[column]
            { date:, base:, quote: "HUF", rate: } unless rate.zero?
          end
        end
      end

      private

      # Each row's cell text by column letter.
      def rows(xlsx)
        zip = Zip::File.open_buffer(xlsx)
        strings = Ox.parse(zip.read("xl/sharedStrings.xml")).locate("*/si").map { |si| si.locate("t").first&.text }
        Ox.parse(zip.read("xl/worksheets/sheet1.xml")).locate("*/sheetData/row").map do |row|
          row.locate("c").to_h do |cell|
            text = cell.locate("v").first&.text
            [cell["r"][/\A[A-Z]+/], cell["t"] == "s" ? strings[Integer(text)] : text]
          end
        end
      end
    end
  end
end
