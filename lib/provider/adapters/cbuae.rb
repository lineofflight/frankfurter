# frozen_string_literal: true

require "date"
require "nokogiri"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Central Bank of the UAE. Publishes AED per unit of 60 to 80 currencies each weekday around 18:00 Dubai time, as
    # "exchange rates against UAE Dirham for VAT related obligations", from 2018-04-18. Foreign is the base and AED the
    # quote (pivot-in-quote, as NBG and BBK). Values carry six decimal places, so the weakest currencies (IRR, LBP, VND,
    # IDR) keep one or two significant figures; they are relayed as published. So is the kuna, which the table kept
    # after Croatia's switch to the euro, frozen from 2023; its terminal date keeps it out of the blend.
    #
    # The exchange rates page is behind a Cloudflare challenge, but the Umbraco surface controller it calls for a date
    # answers a plain request with an HTML fragment: a "Currency / Rates" table keyed by English currency name and a
    # "Last updated" stamp. The stamp, not the requested date, dates the table. Weekends return an empty table, before
    # the 2022 switch to a Saturday-Sunday weekend too, so they are not requested. Cloudflare rate-limits bursts and the
    # block outlasts half an hour, so requests are spaced well apart.
    #
    # An unmapped name raises rather than drop the row: the archive is dated, so once the name is mapped the next
    # backfill fills the gap, whereas a dropped currency would be lost for good.
    #
    # Licence: open data under the UAE Federal Open Data Licence, free to use and share with attribution to the source.
    class CBUAE < Adapter
      URL = "https://centralbank.ae/umbraco/Surface/Exchange/GetExchangeRateAllCurrencyDate"
      STAMP = /Last updated:\s*\w+\s+(\d{1,2} [A-Za-z]+ \d{4})/
      PAUSE = 15

      CURRENCIES = {
        "Algerian Dinar" => "DZD",
        "Argentine Peso" => "ARS",
        "Australian Dollar" => "AUD",
        "Azerbaijan manat" => "AZN",
        "Bahrani Dinar" => "BHD",
        "Bangladesh Taka" => "BDT",
        "Belarus Rouble" => "BYN",
        "Botswana Pula" => "BWP",
        "Brazilian Real" => "BRL",
        "Brunei Dollar" => "BND",
        "Bulgarian lev" => "BGN",
        "Canadian Dollar" => "CAD",
        "Chilean Peso" => "CLP",
        "Chinese Yuan" => "CNY",
        "Chinese Yuan - Offshore" => "CNH",
        "Colombian Peso" => "COP",
        "Croatian kuna" => "HRK",
        "Czech Koruna" => "CZK",
        "Danish Krone" => "DKK",
        "Egypt Pound" => "EGP",
        "Ethiopian birr" => "ETB",
        "Euro" => "EUR",
        "GB Pound" => "GBP",
        "Hongkong Dollar" => "HKD",
        "Hungarian Forint" => "HUF",
        "Iceland Krona" => "ISK",
        "Indian Rupee" => "INR",
        "Indonesia Rupiah" => "IDR",
        "Iranian rial" => "IRR",
        "Iraqi dinar" => "IQD",
        "Israeli new shekel" => "ILS",
        "Japanese Yen" => "JPY",
        "Jordan Dinar" => "JOD",
        "Kazakhstan Tenge" => "KZT",
        "Kenya Shilling" => "KES",
        "Korean Won" => "KRW",
        "Kuwaiti Dinar" => "KWD",
        "Lebanon Pound" => "LBP",
        "Libyan dinar" => "LYD",
        "Macedonia Denar" => "MKD",
        "Malaysia Ringgit" => "MYR",
        "Mauritian rupee" => "MUR",
        "Mexican Peso" => "MXN",
        "Moroccan Dirham" => "MAD",
        "Nepalese rupee" => "NPR",
        "NewZealand Dollar" => "NZD",
        "Nigerian Naira" => "NGN",
        "Norwegian Krone" => "NOK",
        "Omani Rial" => "OMR",
        "Pakistan Rupee" => "PKR",
        "Peru Sol" => "PEN",
        "Philippine Piso" => "PHP",
        "Polish Zloty" => "PLN",
        "Qatari Riyal" => "QAR",
        "Romanian leu" => "RON",
        "Russia Rouble" => "RUB",
        "Saudi Riyal" => "SAR",
        "Serbian Dinar" => "RSD",
        "Singapore Dollar" => "SGD",
        "South Africa Rand" => "ZAR",
        "Sri Lanka Rupee" => "LKR",
        "Sudanese Pound" => "SDG",
        "Swedish Krona" => "SEK",
        "Swiss Franc" => "CHF",
        "Syrian pound" => "SYP",
        "Taiwan Dollar" => "TWD",
        "Tanzania Shilling" => "TZS",
        "Thai Baht" => "THB",
        "Trin Tob Dollar" => "TTD",
        "Tunisian Dinar" => "TND",
        "Turkish Lira" => "TRY",
        "Turkmen manat" => "TMT",
        "US Dollar" => "USD",
        "Uganda Shilling" => "UGX",
        "Uzbekistani som" => "UZS",
        "Vietnam Dong" => "VND",
        "Yemen Rial" => "YER",
        "Zambian Kwacha" => "ZMW",
      }.freeze

      class << self
        def backfill_range = 30
      end

      def fetch(after: nil, upto: nil)
        end_date = upto || Date.today
        start_date = after ? after + 1 : end_date

        dates = (start_date..end_date).reject { |date| date.saturday? || date.sunday? }
        records = dates.flat_map do |date|
          sleep(PAUSE) unless date == dates.first
          parse(http.get(URL, params: { dateTime: date.iso8601 }).to_s)
        end
        records.uniq { |r| [r[:date], r[:base]] }
      end

      def parse(html)
        doc = Nokogiri::HTML.fragment(html)
        rows = doc.css("tbody tr").map { |tr| tr.css("td").map { |td| td.text.strip } }
        return [] if rows.empty?

        stamp = doc.text[STAMP, 1] or raise "CBUAE: no Last updated stamp"
        date = Date.strptime(stamp, "%d %B %Y")

        rows.map do |_, name, value|
          code = CURRENCIES[name] or raise "CBUAE: unknown currency #{name.inspect}"

          { date:, base: code, quote: "AED", rate: Float(value) }
        end
      end
    end
  end
end
