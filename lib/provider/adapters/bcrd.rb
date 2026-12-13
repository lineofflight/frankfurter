# frozen_string_literal: true

require "bigdecimal"
require "ox"
require "stringio"
require "zip"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Banco Central de la República Dominicana.
    #
    # Publishes two workbooks on its CDN, each carrying its full daily history and refreshed every business day. The
    # dollar workbook's Diaria sheet has the spot market reference rate as a buy/sell pair from 1991, and each record is
    # their midpoint. The other-currencies workbook's Diario sheet has one convertible rate per currency, from 2004 for
    # the majors and later for the rest. Both quote pesos per unit of foreign currency (1 USD = 62.1 DOP), so the
    # foreign currency goes in `base` and DOP in `quote`. Rows are dated across three columns: year, Spanish month
    # abbreviation and day.
    #
    # The other-currencies sheet also carries the dollar, which the reference rate already covers, the SDR, the Scottish
    # pound (a duplicate of sterling) and the bolívar, whose single column spans Venezuela's redenominations. All four
    # are skipped.
    #
    # Cells hold raw doubles: crosses computed to full precision in some rows (25.838959806629834 in January 2004) and
    # binary noise in the rest (62.045000000000002). The sheets display four decimals, so values are rounded to that.
    class BCRD < Adapter
      BASE_URL = "https://cdn.bancentral.gov.do/documents/estadisticas/mercado-cambiario/documents"
      DOLLAR_URL = "#{BASE_URL}/TASA_DOLAR_REFERENCIA_MC.xlsx".freeze
      OTHERS_URL = "#{BASE_URL}/TASAS_CONVERTIBLES_OTRAS_MONEDAS.xlsx".freeze

      DECIMALS = 4

      # Column headers in the other-currencies sheet to ISO 4217 codes.
      CURRENCIES = {
        "DOLAR AUSTRALIANO" => "AUD",
        "REAL BRASILENO" => "BRL",
        "DOLAR CANADIENSE" => "CAD",
        "FRANCO SUIZO" => "CHF",
        "YUAN CHINO" => "CNY",
        "CORONA DANESA" => "DKK",
        "EURO" => "EUR",
        "LIBRA ESTERLINA" => "GBP",
        "YEN JAPONES" => "JPY",
        "CORONA NORUEGA" => "NOK",
        "CORONA SUECA" => "SEK",
      }.freeze

      # Spanish abbreviations, plus the one English label the workbooks also use.
      MONTHS = ["ENE", "FEB", "MAR", "ABR", "MAY", "JUN", "JUL", "AGO", "SEP", "OCT", "NOV", "DIC"]
        .each.with_index(1).to_h.merge("AUG" => 8).freeze

      def fetch(after: nil, upto: nil)
        records = parse_dollar(download(DOLLAR_URL)) + parse_others(download(OTHERS_URL))
        records = records.select { |r| r[:date] >= after } if after
        records = records.select { |r| r[:date] <= upto } if upto
        records
      end

      def parse_dollar(xlsx)
        header, rows = read_sheet(xlsx, "Diaria")
        unless header["D"] == "COMPRA" && header["E"] == "VENTA"
          raise "BCRD: expected Compra and Venta in columns D and E of the dollar workbook"
        end

        rows.filter_map do |row|
          buy = number(row["D"])
          sell = number(row["E"])
          next unless buy && sell

          { date: date_of(row), base: "USD", quote: "DOP", rate: midpoint(buy, sell), **prices(bid: buy, ask: sell) }
        end
      end

      def parse_others(xlsx)
        header, rows = read_sheet(xlsx, "Diario")
        columns = header.filter_map { |column, label| [column, CURRENCIES[label]] if CURRENCIES[label] }.to_h
        missing = CURRENCIES.values - columns.values
        raise "BCRD: no column for #{missing.join(", ")} in the other-currencies workbook" if missing.any?

        rows.flat_map do |row|
          columns.filter_map do |column, base|
            rate = number(row[column])
            { date: date_of(row), base:, quote: "DOP", rate: } if rate
          end
        end
      end

      private

      def download(url)
        http.get(url).to_s
      end

      # Returns the header row (the one labelled "Año" in column A) and the data rows beneath it, each a hash of column
      # letter to cell text, with shared strings resolved and labels upcased. Rows without a year, such as footnotes,
      # are dropped.
      def read_sheet(xlsx, name)
        rows = nil
        Zip::File.open_buffer(StringIO.new(xlsx)) do |zip|
          strings = shared_strings(zip)
          sheet_data = Ox.parse(zip.read(sheet_path(zip, name))).locate("worksheet/sheetData").first
          raise "BCRD: no sheetData in sheet #{name}" unless sheet_data

          rows = sheet_data.nodes.map { |row| cells(row, strings) }
        end
        index = rows.index { |row| row["A"] == "AÑO" }
        raise "BCRD: no header row in sheet #{name}" unless index

        [rows[index], rows.drop(index + 1).select { |row| row["A"]&.match?(/\A\d{4}\z/) }]
      end

      def sheet_path(zip, name)
        sheet = Ox.parse(zip.read("xl/workbook.xml")).locate("*/sheets/sheet").find { |s| s["name"] == name }
        raise "BCRD: no sheet #{name} in workbook" unless sheet

        rel = Ox.parse(zip.read("xl/_rels/workbook.xml.rels")).locate("*/Relationship")
          .find { |r| r["Id"] == sheet["r:id"] }
        raise "BCRD: no relationship for sheet #{name}" unless rel

        "xl/#{rel["Target"]}"
      end

      def shared_strings(zip)
        Ox.parse(zip.read("xl/sharedStrings.xml")).locate("*/si").map { |si| si.locate("*/^Text").join }
      end

      # Walks the nodes directly: Ox's locate is several times slower across the larger sheet's 100,000 cells.
      def cells(row, strings)
        row.nodes.each_with_object({}) do |cell, values|
          text = cell.nodes.find { |node| node.value == "v" }&.text
          next if text.nil? || text.empty?

          column = cell["r"][/\A[A-Z]+/]
          values[column] = cell["t"] == "s" ? strings[Integer(text)].strip.upcase : text
        end
      end

      def date_of(row)
        month = MONTHS[row["B"]] || raise("BCRD: unknown month #{row["B"].inspect}")
        Date.new(Integer(row["A"]), month, Integer(row["C"]))
      end

      def number(text)
        return unless text&.match?(/\A[\d.E+-]+\z/i)

        value = BigDecimal(text).round(DECIMALS).to_f
        value if value.positive?
      end
    end
  end
end
