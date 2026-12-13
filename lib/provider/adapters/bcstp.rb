# frozen_string_literal: true

require "nokogiri"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Banco Central de São Tomé e Príncipe. Publishes a daily table of buy, sell and average (Câmbio Médio) rates in
    # dobras (STN) per unit of 13 currencies and the SDR, Monday to Friday from 2012-01-03. We relay the average,
    # foreign as base and STN as quote. The SDR is labelled DES (Direito Especial de Saque).
    #
    # The dobra is pegged at 24.5 per euro. The buy rate is that peg crossed through ECB's previous-day reference rate,
    # which the page prints as "Arbitragem Euro/Dolar", and the sell rate is 1.5% above it. The euro and the SDR carry
    # no spread, so their average equals the buy rate; every other average sits 0.75% above it.
    #
    # The Cambio page is an ASP.NET form. Posting a date back to it returns that day's table, labelled "Data
    # Referência"; a weekend or holiday comes back with an empty label and no rows. A form token from any earlier GET is
    # accepted, so a fetch reads the form once and posts each weekday. History is restated in new dobras: the table for
    # 2017-12-29, before the 2018 redenomination (1000 STD = 1 STN), prices the euro at 24.5.
    class BCSTP < Adapter
      URL = "https://www.bcstp.st/Cambio"
      DATE_FIELD = "ctl00$ContentPlaceHolder1$TXTCAL"
      TOKENS = ["__VIEWSTATE", "__VIEWSTATEGENERATOR", "__EVENTVALIDATION"].freeze
      ALIASES = { "DES" => "XDR" }.freeze
      NUMBER = /\d+,\d+/

      class << self
        def backfill_range = 30
      end

      def fetch(after: nil, upto: nil)
        end_date = upto || Date.today
        start_date = after ? after + 1 : end_date
        dates = (start_date..end_date).reject { |date| date.saturday? || date.sunday? }
        return [] if dates.empty?

        form = tokens(http.get(URL).to_s)
        dates.flat_map do |date|
          sleep(0.5)
          response = http.post(URL, form: form.merge("__EVENTTARGET" => DATE_FIELD, DATE_FIELD => date.iso8601))
          records = parse(response.to_s)
          dated = records.map { |r| r[:date] }.uniq
          raise "BCSTP: asked #{URL} for #{date}, got #{dated.join(", ")}" unless dated.empty? || dated == [date]

          records
        end
      end

      def parse(html)
        doc = Nokogiri::HTML.parse(html)
        label = doc.at_css("#data-ref-bc") || raise("BCSTP: no Data Referência on #{URL}")
        return [] if label.text.strip.empty?

        date = Date.strptime(label.text.strip, "%d/%m/%Y")
        rows = doc.css("table.bc > tbody > tr")
        raise "BCSTP: no rates for #{date} on #{URL}" if rows.empty?

        rows.filter_map do |row|
          cells = row.xpath("./td").map { |cell| cell.text.strip }
          _country, _name, code, *values = cells
          # The average cell closes with a malformed "</ td>", which the parser keeps as text.
          values = values.map { |value| value[NUMBER] }
          # The header row's code column reads COD, over column titles.
          next unless code&.match?(/\A[A-Z]{3}\z/) && values.size == 3 && values.all?

          bid, ask, rate = values.map { |value| Float(value.tr(",", ".")) }
          { date:, base: ALIASES.fetch(code, code), quote: "STN", rate:, **prices(bid:, ask:, mid: rate) }
        end
      end

      private

      def tokens(html)
        doc = Nokogiri::HTML.parse(html)
        TOKENS.to_h do |name|
          [name, doc.at_css("input[name='#{name}']")&.[]("value") || raise("BCSTP: no #{name} on #{URL}")]
        end
      end
    end
  end
end
