# frozen_string_literal: true

require "date"
require "nokogiri"
require "oj"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Central Bank of Barbados. Publishes daily buying and selling rates in BBD for BZD, XCD, GYD, USD, CAD, GBP and EUR
    # on its exchange rates page, with history back to 2010-01-04. BBD is pegged at 2 per USD.
    #
    # The page loads one date at a time from a Laravel endpoint: a POST with the date and the page's CSRF token (sent as
    # X-CSRF-TOKEN alongside the session cookies from the GET) returns JSON holding the date's tables as HTML. A date
    # without a publication (weekends, holidays) returns the latest earlier one, labelled with its own date, so the
    # adapter keys each response on that label rather than on the date it asked for. A date before the archive starts
    # hangs until the gateway times out, so requests never go earlier than FIRST_DATE.
    #
    # Each response carries three tabs: Notes, Telegraphic Transfer and Demand / Sight. We take the midpoint of the
    # Telegraphic Transfer pair, the one for bank transfers, which also quotes GYD (Notes does not).
    #
    # Direction: foreign currency in base, BBD in quote (1 USD = X BBD), as published.
    class CBB < Adapter
      BASE_URL = "https://www.centralbank.org.bb"
      PAGE_URL = "#{BASE_URL}/exchange-rates".freeze
      RATES_URL = "#{BASE_URL}/get_exchange_rates".freeze
      FIRST_DATE = Date.new(2010, 1, 4)
      TAB = "cat_t"
      CURRENCIES = {
        "Belizean Dollar" => "BZD",
        "East Caribbean Dollar" => "XCD",
        "Guyana Dollar" => "GYD",
        "United States Dollar" => "USD",
        "Canadian Dollar" => "CAD",
        "Pound Sterling" => "GBP",
        "Euro" => "EUR",
      }.freeze

      class << self
        def backfill_range = 30
      end

      def fetch(after: nil, upto: nil)
        upto ||= Date.today
        dates = ([after ? after + 1 : upto, FIRST_DATE].max..upto).reject { |date| date.saturday? || date.sunday? }
        return [] if dates.empty?

        token, cookies = open_session
        records = dates.each_with_index.flat_map do |date, i|
          sleep(0.5) unless i.zero?
          parse(post_date(date, token:, cookies:))
        end

        records.select! { |record| record[:date] <= upto && (after.nil? || record[:date] > after) }
        records.uniq { |record| [record[:date], record[:base]] }
      end

      def parse(json)
        data = Oj.load(json, mode: :strict)
        label = Nokogiri::HTML.fragment(data["datehtml"].to_s).text.strip
        raise "CBB: no date in response" if label.empty?

        date = Date.strptime(label, "%d-%b-%Y")
        rows = Nokogiri::HTML.fragment(data["html"].to_s).css("##{TAB} tbody tr")
        raise "CBB: no Telegraphic Transfer table for #{date}" if rows.empty?

        rows.filter_map do |row|
          name, buy, sell = row.css("td").map { |cell| cell.text.strip }
          code = CURRENCIES[name]
          next unless code

          buy = Float(buy)
          sell = Float(sell)
          { date:, base: code, quote: "BBD", rate: midpoint(buy, sell), **prices(bid: buy, ask: sell) }
        end
      end

      private

      def open_session
        response = http.get(PAGE_URL)
        token = Nokogiri::HTML.parse(response.to_s).at_css("meta[name='csrf-token']")&.[]("content")
        raise "CBB: CSRF token not found on #{PAGE_URL}" unless token

        cookies = response.headers.get("Set-Cookie").map { |cookie| cookie.split(";").first }.join("; ")
        [token, cookies]
      end

      def post_date(date, token:, cookies:)
        http
          .headers("X-CSRF-TOKEN" => token, "Cookie" => cookies, "Referer" => PAGE_URL)
          .post(RATES_URL, form: { start_date: date.to_s, dateDropDown: "N", IsHome: "N" })
          .to_s
      end
    end
  end
end
