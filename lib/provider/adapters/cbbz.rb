# frozen_string_literal: true

require "oj"
require "zlib"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Central Bank of Belize. Publishes daily buying and selling rates against the Belize dollar (BZD), pegged at 2 per
    # USD, as a Sitefinity dataset that feeds a Google Charts table on its exchange rates page. The adapter reads the
    # "Other Rates" table rather than the wider-spread currency notes one, and takes the mid of each currency quoted
    # both ways; BBD, XCD and GYD carry a selling rate only and are skipped. The endpoint has no date filter, so every
    # fetch returns the full history: about 4 MB of JSON, a tenth of that gzipped. The adapter asks for gzip and
    # inflates it itself rather than through http.rb's auto_inflate, so cassettes keep the compressed bytes they replay.
    class CBBZ < Adapter
      DATA_URL = "https://www.centralbank.org.bz/rest-api/dataset-get-data/7d029ffc-dc54-462f-bbb3-0a22a9c33266"

      # The table's series, as the exchange rates page requests them. Without them the endpoint flattens every series
      # into one unlabelled column.
      TAXONOMY_IDS = [
        "225ad8c9-2577-476b-8eb4-ca7f1ad9dc51",
        "e794f396-9373-440a-9ff3-d885f1966274",
        "e1ccdde7-b525-46ab-8919-5cc01c23b15e",
        "499fdcae-865f-42ac-b483-2a48c6b633e8",
        "90f6974a-8aec-402c-9ba5-6cffe9ee2a3e",
        "91fd9f37-8e84-4e5c-ba6c-8ef6dc121973",
        "345bf64a-8065-4b8b-b602-2c601770b443",
        "65939916-1a2a-436d-ac2d-1eff322fd754",
        "39003e71-9710-4176-8831-07b2e52ec996",
        "1a553c30-0bd4-49a0-9b1b-e201db1c7567",
        "27bc9674-4dad-4345-be1b-33570447c3f0",
      ].freeze

      # Series label prefix => ISO code.
      CURRENCIES = {
        "Canada" => "CAD",
        "Euro" => "EUR",
        "United Kingdom" => "GBP",
        "United States" => "USD",
      }.freeze

      def fetch(after: nil, upto: nil)
        query = TAXONOMY_IDS.map { |id| "taxonomyId=#{id}" }.join("&")
        response = http.headers("Accept-Encoding" => "gzip").get("#{DATA_URL}?#{query}")
        # AWS WAF answers a challenged client with 202 and an HTML page.
        waf = response.headers["x-amzn-waf-action"]
        raise "CBBZ: AWS WAF #{waf} on #{DATA_URL}" if waf

        json = response.headers["Content-Encoding"] == "gzip" ? Zlib.gunzip(response.to_s) : response.to_s

        parse(json).select { |r| (after.nil? || r[:date] > after) && (upto.nil? || r[:date] <= upto) }
      end

      def parse(json)
        data = Oj.load(json, mode: :strict)
        labels = data.fetch("cols") { raise "CBBZ: no cols in payload from #{DATA_URL}" }.map { |col| col["label"] }

        data.fetch("rows").flat_map do |row|
          # A blank cell is an empty object.
          date, *values = row.fetch("c").map { |cell| cell.to_h["v"] }
          date = parse_date(date)
          series = labels.drop(1).zip(values).to_h

          CURRENCIES.filter_map do |name, base|
            buy = series["#{name} Buy"]
            sell = series["#{name} Sell"]
            # A zero leg is a blank cell keyed as 0, not a price.
            next unless buy&.positive? && sell&.positive?

            { date:, base:, quote: "BZD", rate: midpoint(buy, sell), **prices(bid: buy, ask: sell) }
          end
        end
      end

      private

      # Google Charts date literal with a zero-based month: "Date(2010, 0, 4)" is 4 January 2010.
      def parse_date(value)
        year, month, day = value.match(/\ADate\((\d+), (\d+), (\d+)\)\z/)&.captures&.map(&:to_i)
        raise "CBBZ: unexpected date #{value.inspect}" unless year

        Date.new(year, month + 1, day)
      end
    end
  end
end
