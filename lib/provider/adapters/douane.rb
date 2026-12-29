# frozen_string_literal: true

require "csv"
require "date"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # French Customs (Direction générale des douanes et droits indirects). Publishes monthly customs valuation rates for
    # about 150 currencies against the euro, as 1 EUR = X foreign. For the currencies the ECB fixes, the coming month's
    # file carries the fixings of the penultimate Wednesday of this one.
    #
    # The download needs a session cookie, which the menu page hands out; the public link in data_url redirects there.
    # Without one it answers 200 with an error page.
    #
    # Rows are per country and dated by validity period. Until April 2016 a sharp move added a row starting mid-month,
    # kept here as a second observation. A fixed rate has one open-ended row that every later file repeats (XOF since
    # 2011-08-01); it is stored once, on the date it took effect.
    #
    # Some currencies are stale or mistyped for months (KPW, SYP, SSP, IRR). They are relayed as published. So are CHL
    # and USE, which label Liechtenstein's franc and the dollar of Ecuador and Turks and Caicos until March 2011: their
    # values differ from the CHF and USD rows of the same date.
    #
    # Licence: etalab-2.0, attribution required (see terms_url).
    class DOUANE < Adapter
      SESSION_URL = "https://www.douane.gouv.fr/debweb/cf.srv?etape=menuTaux"
      DATA_URL = "https://www.douane.gouv.fr/debweb/cf.srv"
      HEADER = "Libelle pays;Code Pays;Date Debut validite;Date Fin Validite;Cours;Code Monnaie"
      COVERAGE_START = Date.new(2004, 1, 1)

      # CFA is the label for both CFA francs until July 2011; the country tells them apart.
      CENTRAL_AFRICA = ["CF", "CG", "CM", "GA", "GQ", "TD"].freeze

      # The October 2008 file still says ZWD but prices the third dollar: 34.6 per USD, against 29,700 in June.
      SUCCESSORS = { "ZWD" => ["ZWR", Date.new(2008, 8, 1)] }.freeze

      # For nine months after Cuba retired the CUC, its row carries the CUP rate of 24 per USD. It then returns to par.
      CUP_LABELLED_CUC = Date.new(2021, 3, 1)...Date.new(2021, 12, 1)

      class << self
        def backfill_range = 365

        # Next month's file appears after the penultimate Wednesday, so its rows sit up to two weeks ahead.
        def lead_days = 31
      end

      def fetch(after: nil, upto: nil)
        start_date = [after || COVERAGE_START, COVERAGE_START].max
        # Look one month past today for the coming month's file. Before publication it holds only the open-ended rows.
        end_date = upto || (Date.today >> 1)
        cookie = open_session

        months = (start_date..end_date).map { |date| Date.new(date.year, date.month, 1) }.uniq
        records = months.flat_map do |month|
          sleep(0.2)
          parse(fetch_month(month, cookie))
        end

        records.uniq { |r| [r[:date], r[:quote]] }.select { |r| r[:date].between?(start_date, end_date) }
      end

      def parse(csv)
        csv = csv.dup.force_encoding(Encoding::ISO_8859_1)
        raise "DOUANE: unexpected response instead of the rates CSV" unless csv.start_with?(HEADER)

        records = CSV.parse(csv, headers: true, col_sep: ";").filter_map do |row|
          date = Date.strptime(row.fetch("Date Debut validite"), "%d/%m/%Y")
          code = currency(row.fetch("Code Monnaie"), row.fetch("Code Pays"), date)
          next if code == "EUR"

          # The file prints a double's full binary expansion (4.029589999999999783...), which reads back as 4.02959.
          { date:, base: "EUR", quote: code, rate: Float(row.fetch("Cours")) }
        end
        records.uniq { |r| [r[:date], r[:quote]] }
      end

      private

      def currency(label, country, date)
        case label
        when "CFA" then CENTRAL_AFRICA.include?(country) ? "XAF" : "XOF"
        when "CFP" then "XPF"
        when "CUC" then CUP_LABELLED_CUC.cover?(date) ? "CUP" : "CUC"
        else historical_code(label, date)
        end
      end

      def open_session
        response = http.get(SESSION_URL)
        cookie = response.headers.get("Set-Cookie").find { |c| c.start_with?("JSESSIONID=") }
        raise "DOUANE: no session cookie from #{SESSION_URL}" unless cookie

        cookie.split(";").first
      end

      def fetch_month(month, cookie)
        params = {
          etape: "traitementTauxTele",
          mois: month.strftime("%m"),
          annee: month.year,
          suivant: "Telecharger les Taux",
        }
        http.headers("Cookie" => cookie).get(DATA_URL, params:).to_s
      end
    end
  end
end
