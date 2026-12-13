# frozen_string_literal: true

require "date"
require "ox"
require "zip"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Banco Central de Honduras. Publishes the daily price of the US dollar as one full-history XLSX from 2000-01-03,
    # with a row per date and side: the Excel serial date in column A, "Compra" or "Venta" in column B, and lempiras per
    # dollar in column C. The buying price is the official reference rate (Tipo de Cambio de Referencia); the selling
    # price adds a margin, so only Compra rows are kept. Prices are stored as doubles and displayed to four decimals, so
    # rates are rounded to four to keep float noise out of stored digits.
    #
    # Each rate is dated the business day after it is published, which puts it up to ten days ahead across the Holy Week
    # and Morazán week holidays.
    #
    # Terms: https://www.bch.hn/marco-legal/aviso-legal (reproduction allowed when cited as the source and unaltered)
    class BCH < Adapter
      URL = "https://www.bch.hn/estadisticos/GIE/Series%20pblicas/Precio%20Diario%20del%20D%C3%B3lar-EUA.xlsx"
      EXCEL_EPOCH = Date.new(1899, 12, 30)

      class << self
        # The two-day grace plus eight covers the ten-day holiday gaps.
        def lead_days = 8
      end

      def fetch(after: nil, upto: nil)
        parse(http.get(URL).to_s, after:, upto:)
      end

      def parse(xlsx, after: nil, upto: nil)
        strings, sheet = read_workbook(xlsx)
        records = Ox.parse(sheet).locate("*/sheetData/row").filter_map do |row|
          cells = row.locate("c").to_h { |cell| [cell["r"].to_s.sub(/\d+\z/, ""), cell] }
          next unless cells["B"] && cells["B"]["t"] == "s" && strings[cell_text(cells["B"]).to_i] == "Compra"

          rate = Float(cell_text(cells["C"]), exception: false) if cells["C"]
          next unless rate

          { date: EXCEL_EPOCH + Integer(cell_text(cells["A"])), base: "USD", quote: "HNL", rate: rate.round(4) }
        end
        raise "BCH: no Compra rows in workbook" if records.empty?

        records.select { |r| (after.nil? || r[:date] >= after) && (upto.nil? || r[:date] <= upto) }
      end

      private

      def read_workbook(xlsx)
        sheet = nil
        strings = nil

        Zip::File.open_buffer(xlsx) do |zip|
          sheet = zip.find_entry("xl/worksheets/sheet1.xml")&.get_input_stream&.read
          strings = zip.find_entry("xl/sharedStrings.xml")&.get_input_stream&.read
        end
        raise "BCH: sheet1.xml missing from workbook" unless sheet
        raise "BCH: sharedStrings.xml missing from workbook" unless strings

        [Ox.parse(strings).locate("*/si").map { |si| si.locate("t").map(&:text).join }, sheet]
      end

      def cell_text(cell)
        cell.locate("v").first&.text.to_s
      end
    end
  end
end
