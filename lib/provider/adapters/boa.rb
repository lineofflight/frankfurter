# frozen_string_literal: true

require "date"
require "nokogiri"
require "ox"
require "stringio"
require "zip"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Bank of Algeria — daily reference rate (cours moyen) against DZD for 17 quote currencies. The full series is
    # published as a single consolidated XLSX with one sheet per quote currency. The archive is refreshed roughly once a
    # month, so it lags by up to ~3 weeks. A daily page carries the same rates for the five latest business days and
    # bridges the gap until the next refresh. The archive wins where both have a rate.
    #
    # The page keeps the row backfill resumes from current, so each fetch also revisits the archive a few months back: a
    # refresh then fills any date the page dropped before we caught it (an outage of a week or more).
    #
    # The XLSX URL embeds the publication year and month under /stoodroa/YYYY/MM/, so the adapter scrapes the
    # donnees-historiques hub for the current link rather than hardcoding a path.
    #
    # Each sheet is named "<CCY> - DZD" (with "EURO" used in place of "EUR") and contains two columns: Excel serial
    # dates in column A, "1 CCY = X DZD" rates in column B. We emit records with the foreign currency as base and DZD as
    # quote. JPY is published per 100, normalised here.
    #
    # MRO is the legacy Mauritanian ouguiya (replaced by MRU in 2018). The Money gem already recognises it, so no patch
    # is needed. The archive has no MRU sheet, so MRU comes from the page alone: forward-only, with a gap wherever the
    # page dropped a date before we caught it.
    #
    # The page lays out one table per day, newest first, with DD-MM-YYYY headers. Only the first table carries the
    # currency labels; the rest list their rates in the same row order. Its SDR row is skipped.
    #
    # Records are returned in BoA's native direction — foreign currency as base, DZD as quote — matching the convention
    # used by other pivot-in-quote adapters (e.g. NBG, BBK).
    class BOA < Adapter
      HUB_URL = "https://www.bank-of-algeria.dz/donnees-historiques/"
      ARCHIVE_LINK = %r{href="(https://www\.bank-of-algeria\.dz/stoodroa/\d{4}/\d{2}/[^"/]*Cotation-DZD-[^"]+\.xlsx)"}
      DAILY_URL = "https://www.bank-of-algeria.dz/taux-de-change-journalier/"
      EXCEL_EPOCH = Date.new(1899, 12, 30)
      JPY_UNITS = 100
      # Days before the newest stored row to revisit the archive. A refresh lands up to about three weeks into the next
      # month, so a dropped date can be some 50 days old by then. Three months still catches a refresh a month late.
      LOOKBACK = 92

      # Map non-ISO sheet labels back to ISO 4217 codes. The workbook uses "EURO" in place of "EUR".
      SHEET_NAME_OVERRIDES = {
        "EURO" => "EUR",
      }.freeze

      class << self
        # A page rate is stored before the archive covers its date, and backfill never overwrites, so flag any day the
        # archive disagrees.
        def revises? = true

        # Yields the revisited days apart from the new ones: backfill refreshes everything derived from a batch that
        # adds a row, and the revisited days are already stored except when a refresh fills a gap.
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
        records.select { |r| (after.nil? || r[:date] >= after) && (upto.nil? || r[:date] <= upto) }
      end

      def parse_daily(html)
        tables = Nokogiri::HTML.parse(html).css("table")
        codes = tables.first&.css("tbody tr")&.map { |row| row.css("td").first.text.strip }
        raise "BoA: no rate table on #{DAILY_URL}" if codes.nil? || codes.empty?

        tables.flat_map do |table|
          date = Date.strptime(table.css("thead th").last.text.strip, "%d-%m-%Y")
          values = table.css("tbody tr").map { |row| row.css("td").last.text.strip }
          raise "BoA: #{date} has #{values.size} rates for #{codes.size} currencies" unless values.size == codes.size

          codes.zip(values).filter_map do |code, text|
            next if code == "SDR"

            value = Float(text)
            { date: date, base: code, quote: "DZD", rate: code == "JPY" ? value / JPY_UNITS : value }
          end
        end
      end

      def parse(xlsx_data)
        dataset = []

        Zip::File.open_buffer(StringIO.new(xlsx_data)) do |zip|
          workbook = Ox.parse(zip.read("xl/workbook.xml"))
          rels = parse_rels(zip.read("xl/_rels/workbook.xml.rels"))

          workbook.locate("*/sheets/sheet").each do |sheet_node|
            base = sheet_name_to_currency(sheet_node["name"])
            next unless base

            rid = sheet_node["r:id"] || sheet_node["id"]
            target = rels[rid]
            next unless target

            sheet_path = "xl/#{target}"
            sheet_xml = zip.read(sheet_path)
            dataset.concat(parse_sheet(sheet_xml, base))
          end
        end

        dataset
      end

      private

      # Both sources in full, fetched once per adapter so the revisited and new batches share them. The archive wins
      # where both have a rate.
      def records
        @records ||= begin
          archive = parse(download(locate_archive_url))
          archived = archive.to_set { |r| [r[:date], r[:base]] }
          archive + parse_daily(download(DAILY_URL)).reject { |r| archived.include?([r[:date], r[:base]]) }
        end
      end

      def locate_archive_url
        body = download(HUB_URL)
        match = body.match(ARCHIVE_LINK)
        raise "BoA: archive XLSX link not found on #{HUB_URL}" unless match

        match[1]
      end

      def download(url)
        http.get(url).to_s
      end

      def parse_rels(xml)
        Ox.parse(xml).locate("*/Relationship").to_h do |rel|
          [rel["Id"], rel["Target"]]
        end
      end

      def sheet_name_to_currency(name)
        return unless name

        code = name.split(%r{\s*[-/]\s*}, 2).first.to_s.strip.upcase
        code = SHEET_NAME_OVERRIDES.fetch(code, code)
        return unless code.match?(/\A[A-Z]{3}\z/)

        code
      end

      def parse_sheet(xml, base)
        doc = Ox.parse(xml)
        records = []

        doc.locate("*/sheetData/row").each do |row|
          serial = nil
          value = nil

          row.locate("c").each do |cell|
            ref = cell["r"]
            next unless ref

            col = ref.match(/\A([A-Z]+)/)[1]
            cell_type = cell["t"]
            next if cell_type == "s" # shared-string header cell

            v_node = cell.locate("v").first
            next unless v_node

            text = v_node.text
            next if text.nil? || text.empty?

            case col
            when "A"
              serial = Integer(text, exception: false) || Float(text, exception: false)&.to_i
            when "B"
              value = Float(text, exception: false)
            end
          end

          next unless serial && value

          date = EXCEL_EPOCH + serial
          rate = base == "JPY" ? value / JPY_UNITS : value
          next if rate.zero?

          records << { date: date, base: base, quote: "DZD", rate: rate }
        end

        records
      end
    end
  end
end
