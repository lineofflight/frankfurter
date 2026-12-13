# frozen_string_literal: true

require "json"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Uganda Revenue Authority. Publishes the exchange rates it applies for tax purposes, UGX per unit of about 75
    # currencies, through the JSON endpoint behind its exchange rates page. Three series, none of which blend:
    #
    # - Income Tax (URA.INCOME), daily from 2009-05-01, one row per calendar day. Weekends mostly repeat Friday's rate,
    #   but not always, so every day is stored as published. Earlier days read 0 or null.
    # - Imports (URA.IMPORT), the monthly customs rate from January 2005, and Exports (URA.EXPORT) from September 2009,
    #   dated the 1st. Imports skips most months from mid-2006 to 2008.
    #
    # A fourth series, VAT, repeats Imports and is not stored.
    #
    # URA holds many rates still for months at a time, some for years: ZMK at about 5,195 and ZWD at about 380 to the US
    # dollar until 2020, SDD at about 200 until it leaves the table in 2023. These are relayed as published.
    #
    # The endpoint looks up each row it returns, about 50 ms apiece on top of a second or so per request, and nginx
    # answers a 404 once a request passes ten seconds. A day or a month of every currency takes about five, so each
    # request asks for one.
    class URA < Adapter
      URL = "https://ura.go.ug/wp-admin/admin-ajax.php"
      TYPES = { "URA.INCOME" => "Income Tax", "URA.IMPORT" => "Imports", "URA.EXPORT" => "Exports" }.freeze
      INCOME_START = Date.new(2009, 5, 1)
      PAUSE = 2

      # Labels for the zloty and the SDR that aren't the ISO 4217 codes. The zloty's values are new zloty throughout.
      ALIASES = { "PLZ" => "PLN", "SDR" => "XDR" }.freeze

      # The kwacha and Zimbabwe dollar rows keep their old labels across redenominations. Both turn on 2020-02-24 in
      # Income Tax and from March 2020 in the customs rates: ZMK from 0.7083 UGX to 251.843 (14.6 kwacha to the dollar),
      # ZWD from 9.6965 to 206.234 (17.8 RTGS dollars). ZWD turns again to gold values on 2024-05-02, and from June 2024
      # in the customs rates: 0.1244 UGX to 272.125, 13.8 ZWG to the dollar.
      SUCCESSORS = {
        "ZMK" => ["ZMW", Date.new(2020, 2, 24)],
        "ZWD" => ["ZWL", Date.new(2020, 2, 24)],
        "ZWL" => ["ZWG", Date.new(2024, 5, 2)],
      }.freeze

      # For a few months the ZWD row goes back to the last Zimbabwe dollar rate, held at its US dollar cross: 264.2629
      # UGX on 2024-09-24, 0.1206 the next day, about 30,400 to the dollar, and gold values again from 141.281 on
      # 2025-01-16. The customs rates do the same from November 2024 to January 2025.
      REVERSIONS = {
        "URA.INCOME" => Date.new(2024, 9, 25)..Date.new(2025, 1, 15),
        "URA.IMPORT" => Date.new(2024, 11, 1)..Date.new(2025, 1, 1),
        "URA.EXPORT" => Date.new(2024, 11, 1)..Date.new(2025, 1, 1),
      }.freeze

      # Rows that repeat another currency's value for the same date: label => the currency whose value it carries. In
      # Income Tax, CDF repeats XAF's frozen 5.6892 UGX from 2023-02-06 to 2024-11-05 (about 640 to the dollar, where
      # the Congolese franc traded above 2,000), GHS repeats SDG's rate on most days from October 2015 to May 2018
      # (572.6822 on 2015-11-16, against about 915 for the cedi), and HUF repeats UYU's on almost every day since
      # 2026-02-06 (107.3164 on 2026-12-11, while Imports prices the forint at 12.9). The customs rates repeat SDG for
      # GHS in November and December 2015. Relabelled, each would duplicate the row it copies, so it is skipped where
      # the two match.
      COPIES = { "CDF" => "XAF", "GHS" => "SDG", "HUF" => "UYU" }.freeze

      class << self
        def backfill_range = 30
      end

      def fetch(after: nil, upto: nil)
        upto ||= Date.today
        from = after ? after + 1 : upto
        days = [from, INCOME_START].max..upto
        months = (from..upto).select { |date| date.day == 1 }
        requests = days.map { |day| ["URA.INCOME", day] }
        months.each { |month| requests.push(["URA.IMPORT", month], ["URA.EXPORT", month]) }

        requests.flat_map.with_index do |(dataset, date), index|
          sleep(PAUSE) if index.positive?
          parse(request(TYPES.fetch(dataset), date), dataset:)
        end
      end

      def parse(json, dataset:)
        body = JSON.parse(json)
        rows = body["data"]
        # Even a day not yet published returns a row per currency, with a null rate.
        unless body["result"] == "success" && rows.is_a?(Array) && rows.any?
          raise "URA: #{dataset}: #{body["message"] || "no data"}"
        end

        published = rows.to_h { |row| [[row["date"], row["code"]], row["rate"]] }
        rows.filter_map do |row|
          code = row["code"]
          rate = row["rate"]
          # Days and months before a series starts or not yet published read 0 or null. The shilling's own row reads 1,
          # or a stray figure.
          next unless rate&.positive? && code != "UGX"
          next if COPIES.key?(code) && published[[row["date"], COPIES[code]]] == rate

          date = Date.strptime(row["date"], row["date"].length == 7 ? "%Y-%m" : "%Y-%m-%d")
          { dataset:, date:, base: label(code, date, dataset), quote: "UGX", rate: }
        end
      end

      private

      def label(code, date, dataset)
        code = historical_code(ALIASES.fetch(code, code), date)
        code == "ZWG" && REVERSIONS.fetch(dataset).cover?(date) ? "ZWL" : code
      end

      def request(type, date)
        params = {
          action: "render_exchange_rate_init",
          search_criteria: "range",
          searchDate: date.iso8601,
          startDate: date.iso8601,
          endDate: date.iso8601,
          chosen_currency: "all",
          exchange_type: type,
        }
        http.get(URL, params:).to_s
      end
    end
  end
end
