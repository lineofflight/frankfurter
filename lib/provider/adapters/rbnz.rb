# frozen_string_literal: true

require "date"
require "ox"
require "stringio"
require "zip"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Reserve Bank of New Zealand. Table B1, daily exchange rates and the Trade Weighted Index, ships as three XLSX
    # workbooks: frozen archives for 1973-1998 and 1999-2017, and a current one from 2018 that gains a row each business
    # day at 3pm New Zealand time. A fetch downloads only the workbooks its window touches.
    #
    # Rates are quoted per NZ$, with units like "NZD/USD", so each row reads "1 NZD = X foreign". Until 1998 the euro
    # column is NZD/DEM. Rates were LSEG indicative rates until April 2015 and WM/LSEG 2pm fixes via NZFMA since.
    #
    # The official TWI (17-currency basket since December 2014) is an FX index, kept as TWI. The Historical TWI (June
    # 1979 = 100) is skipped.
    #
    # RBNZ's terms allow automated access at up to 120 requests an hour under a User-Agent of the form
    # RBNZ-Automated-Agent/<organisation>/<application>.
    class RBNZ < Adapter
      BASE_URL = "https://www.rbnz.govt.nz/-/media/project/sites/rbnz/files/statistics/series/b/b1/"

      # Each workbook and the dates it covers.
      WORKBOOKS = {
        "hb1-daily-1973-1998.xlsx" => ..Date.new(1998, 12, 31),
        "hb1-daily-1999-2017.xlsx" => Date.new(1999, 1, 1)..Date.new(2017, 12, 31),
        "hb1-daily.xlsx" => Date.new(2018, 1, 1)..,
      }.freeze

      # Index columns kept, by series ID.
      INDEXES = { "EXRT.DS41.NZB17" => "TWI" }.freeze

      EXCEL_EPOCH = Date.new(1899, 12, 30)

      def fetch(after: nil, upto: nil)
        WORKBOOKS.flat_map do |file, span|
          span.overlap?(after..upto) ? parse(download(file), after:, upto:) : []
        end
      end

      def parse(xlsx, after: nil, upto: nil)
        zip = Zip::File.open_buffer(StringIO.new(xlsx))
        strings = shared_strings(zip)
        sheet = Ox.parse(read(zip, "xl/worksheets/sheet1.xml"))
        rows = sheet.locate("*/sheetData/row").map { |row| cells(row, strings) }

        units = rows.find { |row| row["A"] == "Unit" } or raise "RBNZ: Unit row not found in B1 workbook"
        series = rows.find { |row| row["A"] == "Series Id" } || {}
        pairs = units.filter_map do |column, unit|
          pair = pair(unit, series[column])
          [column, pair] if pair
        end

        rows.flat_map do |row|
          next [] unless row["A"].is_a?(Float)

          date = EXCEL_EPOCH + row["A"].to_i
          next [] if (after && date < after) || (upto && date > upto)

          pairs.filter_map do |column, (base, quote)|
            rate = row[column]
            { date:, base:, quote:, rate: } if rate.is_a?(Float)
          end
        end
      end

      private

      # RBNZ admits automated access only under a User-Agent naming the organisation and application. A self-hosted
      # instance is not Line of Flight, so it says so rather than borrowing our name.
      def download(file)
        organisation = WebBotAuth.ours? ? "LineOfFlight" : "SelfHosted"
        http.headers("User-Agent" => "RBNZ-Automated-Agent/#{organisation}/Frankfurter").get(BASE_URL + file).to_s
      end

      def pair(unit, series_id)
        return ["NZD", INDEXES[series_id]] if unit == "Index" && INDEXES.key?(series_id)

        unit.to_s.match(%r{\A([A-Z]{3})/([A-Z]{3})\z})&.captures
      end

      # A row's cells by column: shared strings as String, numbers as Float. Blank cells in the archives are shared
      # empty strings, so they never read as rates.
      def cells(row, strings)
        row.locate("c").to_h do |cell|
          text = cell.locate("v").first&.text
          value = cell["t"] == "s" ? strings[text.to_i] : Float(text, exception: false) if text
          [cell["r"][/\A[A-Z]+/], value]
        end
      end

      def shared_strings(zip)
        Ox.parse(read(zip, "xl/sharedStrings.xml")).locate("sst/si").map { |si| si.locate("t").map(&:text).join }
      end

      def read(zip, name)
        entry = zip.find_entry(name) or raise "RBNZ: #{name} missing from B1 workbook"
        entry.get_input_stream.read
      end
    end
  end
end
