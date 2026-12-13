# frozen_string_literal: true

require "bigdecimal"
require "date"
require "nokogiri"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Central Bank of Iran (CBI). Publishes reference rates for about 47 currencies against the rial, one page per date
    # from 1992-03-25. Rows read `CODE[units] Name value`: "JPY100 Japanese 100 Yens 1,246,817" is IRR per 100 yen.
    # Foreign is the base and IRR the quote (pivot-in-quote, as NBG and BBK). Values are whole rials, so the early rows
    # of weak currencies carry two or three significant figures; they are relayed as published.
    #
    # The reference rate is the official rate, which sat far below the market for years (42,000 per dollar from 2018);
    # it is relayed as published.
    #
    # The page for a date the bank did not fix repeats the previous day's table under the new date: Fridays from at
    # least 2010, and public holidays such as Nowruz. A table identical to the previous day's is skipped, so each window
    # also fetches the day before it.
    #
    # The site sits behind a WAF that answers a refused request with 200 and a "Request Rejected" page. A page without
    # the date picker raises rather than pass for a day without rates.
    #
    # Keyed CBIIR because CBI is the Central Bank of Iraq.
    class CBIIR < Adapter
      URL = "https://www.cbi.ir/ExRates/rates_en.aspx"
      PAUSE = 1

      # Units the early archive leaves out of the label. The franc, peseta and lira are priced per 100 until they leave
      # the table in 2000, and the Turkish lira per 10,000 from its return in 1997 until 2002: BEF 4,351 on 1992-06-01
      # is 43.51 IRR, or 33.1 francs to the dollar at 1,439, as other providers have it.
      UNITS = { "BEF" => 100, "ESP" => 100, "ITL" => 100, "TRL" => 10_000 }.freeze

      # Labels that mean another currency or unit before a date: label => [date, code, units].
      #
      # - Until 1993-07-07 the riyal's row carries the Turkish lira per 1,000, and the lira's row (until 1993-03-13) the
      #   riyal: on 1992-06-01 "SAR" reads 211 and "TRL" 385, while the riyal's peg gives 384 and other providers' lira
      #   gives 210 per 1,000. From 1993-07-08 the riyal's row repeats the peseta's value until it leaves the table in
      #   November; that is relayed as published, and the riyal's peg keeps it out of the blend.
      # - The taka is labelled per 100 but priced per one until it leaves the table in 2002: 37 IRR on 1992-06-01, or 39
      #   taka to the dollar. It returns on 2019-01-06 priced per 100, as labelled.
      RELABELLED = {
        "BDT100" => [Date.new(2019, 1, 6), "BDT", 1],
        "SAR" => [Date.new(1993, 7, 8), "TRL", 1000],
        "TRL" => [Date.new(1993, 7, 8), "SAR", 1],
      }.freeze

      # The European Currency Unit, on a few pages before the euro.
      ALIASES = { "ECU" => "XEU" }.freeze

      class << self
        def backfill_range = 30
      end

      def fetch(after: nil, upto: nil)
        upto ||= Date.today
        from = after ? after + 1 : upto
        previous = after ? rates(after) : []

        (from..upto).flat_map do |date|
          records = rates(date)
          copy = records.any? && same?(records, previous)
          previous = records
          copy ? [] : records
        end
      end

      def parse(html)
        doc = Nokogiri::HTML.parse(html)
        raise "CBIIR: unexpected page from #{URL}" unless doc.at_css("select[id$='ddlYear']")

        table = doc.at_css("table.exrate")
        return [] unless table

        heading = table.at_css("tr.grayheader").text
        date = Date.strptime(heading[%r{\d{2}/\d{2}/\d{4}}] || raise("CBIIR: no date in #{heading.strip}"), "%d/%m/%Y")

        table.css("tr").filter_map do |row|
          label, _, value = row.css("td").map { |td| td.text.strip }
          next unless value

          code, units = currency(label, date)
          { date:, base: code, quote: "IRR", rate: (BigDecimal(value.delete(",")) / units).to_f }
        end
      end

      private

      def rates(date)
        sleep(PAUSE)
        parse(http.get(URL, params: { date: "#{date.year}/#{date.month}/#{date.day}" }).to_s)
      end

      def currency(label, date)
        before, code, units = RELABELLED[label]
        return [code, units] if before && date < before

        code, units = label.match(/\A([A-Z]{3})(\d*)\z/)&.captures || raise("CBIIR: unexpected label #{label}")
        [ALIASES.fetch(code, code), units.empty? ? UNITS.fetch(code, 1) : units.to_i]
      end

      def same?(records, previous)
        records.map { |r| r.values_at(:base, :rate) } == previous.map { |r| r.values_at(:base, :rate) }
      end
    end
  end
end
