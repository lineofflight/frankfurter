# frozen_string_literal: true

require "bigdecimal"
require "date"
require "nokogiri"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Central Bank of Libya (CBL). Publishes buy, sell and average rates for 20 currencies against the Libyan dinar,
    # Sunday to Thursday, on a server-rendered WordPress page. Its date-range form posts back to the page and returns
    # every day in the range as one HTML table, back to 2013-01-02, so a year takes one request (#394).
    #
    # The Average column is the published rate. It is not always the midpoint of buy and sell, so it is stored as is,
    # with buy and sell as the components. Direction is LYD per foreign unit: the pivot sits in quote.
    #
    # Rows name the currency rather than its code, and the Unit column is today's unit stamped across the whole history.
    # The values disagree with it in three places:
    #
    # - Until the gap in February 2016 every row is per one unit, whatever the label: the yen reads 0.0144 LYD on
    #   2013-01-02, not per 100. The labelled units (100 yen, 10 roubles, 10 dinars, 100 ouguiya) hold from 2016-03-05.
    # - The CFA franc, labelled per one, is quoted per 100 from 2016-03-05 until 2020-06-01.
    # - The ouguiya stays in old-ouguiya magnitudes after Mauritania's 2018 redenomination: "100 Ouguiya" reads 1.59 LYD
    #   on 2026-12-10, which is 100 MRO, or 10 MRU. It is MRO until 2018 and MRU per 10 from then.
    #
    # "African Franc" does not say which CFA franc it is. Both are pegged at 655.957 to the euro, so the value holds
    # either way; it is stored as XAF.
    #
    # Thirteen rows carry the US dollar's Arabic name. In January 2021 each is that day's only dollar row and matches
    # its value. The earlier ones stand in for other currencies (the krone in June 2020, the ouguiya on 2018-08-09), so
    # they are skipped.
    class CBL < Adapter
      URL = "https://cbl.gov.ly/en/currency-exchange-rates/"
      START = Date.new(2013, 1, 2)

      # English names with the unit digits and hyphens stripped ("10- Algerian Dinar", "Japanese 100 Yen").
      CURRENCIES = {
        "African Franc" => "XAF",
        "Algerian Dinar" => "DZD",
        "American Dollar" => "USD",
        "Australian Dollar" => "AUD",
        "Canadian Dollar" => "CAD",
        "Chinese Yuan Renminbi" => "CNY",
        "Danish Krone" => "DKK",
        "Euro" => "EUR",
        "Japanese Yen" => "JPY",
        "Mauritanian Ouguiya" => "MRU",
        "Moroccan Dirham" => "MAD",
        "Norwegian Krone" => "NOK",
        "Pound" => "GBP",
        "Russian Ruble" => "RUB",
        "Saudi Arabian Riyal" => "SAR",
        "Swedish Krona" => "SEK",
        "Swiss Franc" => "CHF",
        "Tunisian Dinar" => "TND",
        "Turkish Lira" => "TRY",
        "United Arab Emirates Dirham" => "AED",
      }.freeze

      ARABIC_DOLLAR = "الدولار الأمريكي"
      ARABIC_DOLLAR_FROM = Date.new(2021, 1, 1)

      PREDECESSORS = { "MRU" => ["MRO", Date.new(2018, 1, 1)] }.freeze

      LABELLED_UNITS_FROM = Date.new(2016, 3, 5)
      FRANC_PER_ONE_FROM = Date.new(2020, 6, 2)

      class << self
        def backfill_range = 365
      end

      def fetch(after: nil, upto: nil)
        from = after ? after + 1 : START
        upto ||= Date.today
        return [] if from > upto

        html = http.post(URL, form: { pub_date: "#{from} - #{upto}" }).to_s
        sleep(1)

        parse(html)
      end

      def parse(html)
        doc = Nokogiri::HTML.parse(html)
        table = doc.at_css("#currency-table")
        return [] if table.nil? && doc.at_css(".error-msg")
        raise "CBL: no rate table on #{URL}" unless table

        table.css("tbody tr").filter_map do |row|
          date, name, unit, average, sell, buy = row.css("td").map { |td| td.xpath("text()").text.strip }
          next unless date && buy

          date = Date.iso8601(date)
          code = code(name, date)
          next unless code

          code = historical_code(code, date)
          units = units(code, unit, date)
          average, sell, buy = [average, sell, buy].map { |value| value[/\d+(?:\.\d+)?/] }
          next unless average

          { date:, base: code, quote: "LYD", rate: (BigDecimal(average) / units).to_f,
            **prices(bid: buy, ask: sell, mid: average, unit: units), }
        end
      end

      private

      def code(name, date)
        return "USD" if name == ARABIC_DOLLAR && date >= ARABIC_DOLLAR_FROM

        CURRENCIES[name.gsub(/[\d-]/, "").squeeze(" ").strip]
      end

      def units(code, label, date)
        return 1 if date < LABELLED_UNITS_FROM
        return 100 if code == "XAF" && date < FRANC_PER_ONE_FROM
        return 10 if code == "MRU"

        label[/\d+/]&.to_i || 1
      end
    end
  end
end
