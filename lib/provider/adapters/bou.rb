# frozen_string_literal: true

require "bigdecimal"
require "ox"
require "uri"
require "zip"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Bank of Uganda. Publishes the Interbank Foreign Exchange Market (IFEM) rate in the "Daily Exchange Rates" sheet of
    # its "Exchange Rates" statistics workbook: one row per business day from 2005-09-01, with an Excel serial date in
    # column A, the average buying and selling rates in B and C, and the mid-rate in D. Rates are shillings per US
    # dollar (1 USD = 3,700 UGX), so the published mid is emitted with USD in `base` and UGX in `quote`.
    #
    # The workbook is refreshed once a month, early in the month, with the previous month's days, so the latest row
    # trails by up to five weeks. Each refresh is uploaded under a new hashed filename. The statistical portal links a
    # download folder that redirects to the current upload, so the adapter resolves that redirect rather than hardcoding
    # the file.
    #
    # The other sheets are monthly, quarterly and annual aggregates of the same market and are not consumed. The bank's
    # opening-rate sheets carry more currencies but hold one day each, overwritten in place, so they are not used
    # either.
    class BOU < Adapter
      FOLDER_URL = "https://bou.or.ug/api/download-folder/26332"
      SHEET = "Daily Exchange Rates"
      MID_HEADER = "Mid-rate"

      # Excel stores dates as days since this epoch (with the 1900 leap-year quirk baked into the offset).
      EXCEL_EPOCH = Date.new(1899, 12, 30)

      REDIRECTS = [301, 302, 303, 307, 308].freeze

      def fetch(after: nil, upto: nil)
        records = parse(http.get(workbook_url).to_s)
        records = records.select { |r| r[:date] >= after } if after
        records = records.select { |r| r[:date] <= upto } if upto
        records
      end

      # The shared client fails any non-2xx response, so this one request lets redirects through and follows the
      # Location itself. Anything else (the folder serving the SPA shell, say) means the link has moved.
      def workbook_url
        response = http.use(ensure_success: { ignore: [*REDIRECTS, 429] }).get(FOLDER_URL)
        location = response.headers["Location"] if REDIRECTS.include?(response.code)
        raise "BOU: #{FOLDER_URL} did not redirect to a workbook (HTTP #{response.code})" unless location

        URI.join(FOLDER_URL, location).to_s
      end

      def parse(xlsx)
        records = []

        Zip::File.open_buffer(xlsx) do |zip|
          strings = shared_strings(zip)
          rows = Ox.parse(zip.read(sheet_path(zip))).root.nodes.find { |node| node.value == "sheetData" }&.nodes
          raise "BOU: no sheetData in #{SHEET}" unless rows

          header = rows.index { |row| string(cell(row, "D"), strings)&.strip == MID_HEADER }
          raise "BOU: no #{MID_HEADER} column in #{SHEET}" unless header

          rows.drop(header + 1).each do |row|
            serial = number(cell(row, "A"))
            mid = number(cell(row, "D"))
            next unless serial && mid

            records << { date: EXCEL_EPOCH + serial.to_i, base: "USD", quote: "UGX", rate: displayed(mid) }
          end
        end

        records
      end

      private

      def sheet_path(zip)
        sheet = Ox.parse(zip.read("xl/workbook.xml")).locate("*/sheets/sheet").find { |node| node["name"] == SHEET }
        raise "BOU: no #{SHEET} sheet in workbook" unless sheet

        rel = Ox.parse(zip.read("xl/_rels/workbook.xml.rels")).locate("*/Relationship")
          .find { |node| node["Id"] == sheet["r:id"] }
        raise "BOU: #{SHEET} sheet has no relationship" unless rel

        target = rel["Target"]
        target.start_with?("/") ? target.delete_prefix("/") : "xl/#{target}"
      end

      def shared_strings(zip)
        Ox.parse(zip.read("xl/sharedStrings.xml")).locate("*/si").map do |si|
          (si.locate("t") + si.locate("r/t")).map(&:text).join
        end
      end

      # The sheet is 9 MB, with styled empty cells running far to the right of the data, so look a cell up by its full
      # reference and stop at the first match rather than collecting the row.
      def cell(row, column)
        ref = "#{column}#{row["r"]}"
        row.nodes.find { |c| c["r"] == ref }
      end

      def value(cell)
        cell&.nodes&.find { |node| node.value == "v" }&.text
      end

      def string(cell, strings)
        strings[Integer(value(cell))] if cell && cell["t"] == "s"
      end

      def number(cell)
        Float(value(cell), exception: false) if cell && [nil, "n"].include?(cell["t"])
      end

      # The mid cells hold the bank's unrounded averages (3026.9948761340556) but show two decimals (3,026.99), and the
      # shown figure is the one people cite. Excel reads a cell at 15 significant digits before applying its format, so
      # 1835.0749999999998 shows as 1835.08, not the 1835.07 a plain Float#round gives. Round the same way.
      def displayed(value)
        BigDecimal(format("%.15g", value)).round(2).to_f
      end
    end
  end
end
