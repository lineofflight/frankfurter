# frozen_string_literal: true

require "bigdecimal"
require "nokogiri"
require "pdf-reader"
require "stringio"
require "uri"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Mauritius Revenue Authority. Sets the rates of exchange applicable for customs purposes under section 7 of the
    # Customs Tariff Act for each week, Monday to Sunday, as MUR per 1 or 100 foreign units, and publishes them as a
    # one-page PDF circular on the Thursday or Friday before. Weekly customs rates, so these never blend. The index
    # lists every circular since September 2020.
    class MRA < Adapter
      INDEX_URL = "https://www.mra.mu/index.php/customs1/rate-of-exchange"
      CODE = /\A[A-Z]{3}\z/
      NUMBER = /\A\d+\.\d+\z/
      UNIT = /\A(\d+) /

      class << self
        def backfill_range = 91

        # Each week's circular is up by the Thursday or Friday before it applies.
        def lead_days = 7
      end

      # Reads after as exclusive: the latest stored week is not refetched on every poll.
      def fetch(after: nil, upto: nil)
        circulars = parse_index(http.get(INDEX_URL).to_s)
          .reject { |date, _| (after && date <= after) || (upto && date > upto) }

        circulars.flat_map.with_index do |(date, url), index|
          sleep(0.5) if index.positive?
          parse(http.get(url).to_s, date:)
        end
      end

      # Each row gives the period a circular applies to and links its PDF. The index has misdated a period (Week 1 of
      # 2025 runs from Monday 6 January but is listed from Sunday 5 January), so a period that does not start on a
      # Monday starts on the one its Sunday end closes.
      def parse_index(html)
        circulars = Nokogiri::HTML(html).css("tr").filter_map do |tr|
          cells = tr.css("td").map { |td| td.text.tr("\u00a0", " ").strip }
          link = tr.at_css("a[href$='.pdf']")
          next unless link && cells.size == 3

          [period_start(*cells.first(2)), URI.join(INDEX_URL, link["href"]).to_s]
        end
        raise "MRA: no circulars on #{INDEX_URL}" if circulars.empty?

        circulars.sort_by(&:first)
      end

      def parse(pdf_data, date:)
        reader = PDF::Reader.new(StringIO.new(pdf_data))
        parse_runs(reader.pages.flat_map(&:runs), date:)
      end

      # A row's value can wrap onto its own line in the flattened text, so pair each value with the cells sharing its
      # baseline instead: the code is the nearest to its left, the currency name next ("EMU" in the country column is
      # not a code).
      def parse_runs(runs, date:)
        records = runs.filter_map do |value|
          next unless value.text.strip.match?(NUMBER)

          row = runs.select { |run| (run.y - value.y).abs < 3 && run.x < value.x }.sort_by(&:x)
          code, label = row.reverse.map { |run| run.text.strip }
          raise "MRA: no code for #{value.text} on #{date}" unless code&.match?(CODE)

          # Currencies quoted per 100 say so in their name, such as "100 Yen".
          unit = label&.[](UNIT, 1) || 1
          { date:, base: code, quote: "MUR", rate: BigDecimal(value.text.strip) / BigDecimal(unit) }
        end
        raise "MRA: no rates on #{date}" if records.empty?

        records
      end

      private

      def period_start(from, to)
        from = Date.parse(from)
        return from if from.monday?

        to = Date.parse(to)
        raise "MRA: unexpected period #{from} to #{to}" unless to.sunday?

        to - 6
      end
    end
  end
end
