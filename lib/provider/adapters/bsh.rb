# frozen_string_literal: true

require "csv"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Bank of Albania (Banka e Shqipërisë). Fixes the lek against about 20 currencies each working day around midday
    # Tirana time, as ALL per unit of foreign currency.
    #
    # The rates page's search exports any date range as CSV, one currency per request: four header lines, the third
    # naming the currency, then one `DD.MM.YYYY,value` row per fixing. Asking for every currency at once returns no
    # rows, so fetch loops over them. The export reaches back to 2004-01-05; earlier years only survive in the yearly
    # workbooks on the archive page.
    #
    # A second group of currencies is fixed only on the 15th and the last working day of each month. HRK reads 0.00 from
    # 2023, after Croatia joined the euro, and zero rows are skipped.
    #
    # JPY, HUF and RUB are quoted per 100 units. Only the yen's label says so.
    #
    # Terms: https://www.bankofalbania.org/Term_of_Use/
    class BSH < Adapter
      URL = "https://www.bankofalbania.org/kursiexp.php?ln=2"
      COVERAGE_START = Date.new(2004, 1, 5)
      # Export categories, as group and id. The first group is the daily fixing, the second the semi-monthly one.
      CATEGORIES = [
        "1,1", "1,2", "1,3", "1,4", "1,14", "1,15", "1,16", "1,17", "1,18", "1,19", "1,26", "1,27", "1,28", "1,29",
        "1,30", "1,31", "2,3", "2,4", "2,5", "2,6", "2,7", "2,8",
      ].freeze
      ALIASES = { "SDR" => "XDR" }.freeze
      UNITS = { "JPY" => 100, "HUF" => 100, "RUB" => 100 }.freeze
      CODE = /\(([A-Z]{3})\)\s*\z/

      def fetch(after: nil, upto: nil)
        start_date = after ? after + 1 : COVERAGE_START
        end_date = upto || Date.today
        return [] if start_date > end_date

        CATEGORIES.flat_map { |category| parse(download(category, start_date, end_date)) }
      end

      def parse(csv)
        title, _interval, (_, label), _columns, *rows = CSV.parse(csv)
        raise "BSH: unexpected export #{csv[0, 80].inspect}" unless title == ["Exchange Rates"]
        return [] if rows.empty?

        code = label.to_s[CODE, 1] or raise "BSH: no currency code in #{label.inspect}"
        code = ALIASES.fetch(code, code)
        unit = UNITS.fetch(code, 1)

        rows.filter_map do |date, value|
          rate = Float(value) / unit
          next unless rate.positive?

          { date: Date.strptime(date, "%d.%m.%Y"), base: code, quote: "ALL", rate: }
        end
      end

      private

      def download(category, start_date, end_date)
        sleep(0.5)
        http.post(URL, form: {
          exp_type: "csv",
          exp_startDate: start_date.strftime("%d.%m.%Y"),
          exp_endDate: end_date.strftime("%d.%m.%Y"),
          exp_pubcat: category,
        },).to_s
      end
    end
  end
end
