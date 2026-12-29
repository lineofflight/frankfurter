# frozen_string_literal: true

require "bigdecimal"
require "json"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Korea Customs Service. Sets the customs rates for each week, Sunday to Saturday, from the previous week's average
    # under article 18 of the Customs Act, and posts them the Friday before. KRW per single foreign unit, JPY and IDR
    # included, for imports (KCS.IMPORT) and exports (KCS.EXPORT). Weekly, so these never blend.
    #
    # Reads the JSON endpoint behind the weekly rate page of CLIP, the customs law portal, which returns one week per
    # request. Exports start in October 1994 with the US dollar alone, imports in March 1996. The two are equal since
    # 2022-09-18. Before that they straddle the market, by 1% a side for major currencies and up to 9% for minor ones.
    #
    # The currencies the euro replaced stay in the table until 2022-09-11, priced at the euro's rate over their fixed
    # conversion rates. These are relayed as published.
    class KCS < Adapter
      URL = "https://unipass.customs.go.kr/clip/com/bsopcomn/baseinfo/retrieveCOM0101049Q.do"
      SERIES = { "KCS.IMPORT" => "weekFxrtIm", "KCS.EXPORT" => "weekFxrtEx" }.freeze
      COVERAGE_START = Date.new(1994, 10, 10)
      PAGE_SIZE = 100

      ALIASES = { "ECU" => "XEU" }.freeze

      # The riel is quoted per 100 until the week of 2020-04-05, when imports go from 33.51 to 0.3273. Nothing in the
      # response gives the unit.
      PER_HUNDRED_UNTIL = { "KHR" => Date.new(2020, 4, 5) }.freeze

      class << self
        def backfill_range = 91

        # The coming week's rates are up by the Friday before.
        def lead_days = 7
      end

      # Reads after as exclusive.
      def fetch(after: nil, upto: nil)
        from = after ? after + 1 : COVERAGE_START
        upto ||= Date.today + self.class.lead_days

        # The endpoint takes any date and returns the week around it.
        ((from - from.wday)..upto).step(7).flat_map.with_index do |sunday, index|
          sleep(0.5) if index.positive?
          parse(request(sunday)).select { |record| record[:date].between?(from, upto) }
        end
      end

      def parse(json)
        body = JSON.parse(json)
        items = body.fetch("items")
        raise "KCS: #{items.size} of #{body["count"]} rows returned" if items.size != body["count"]

        items.flat_map do |item|
          code = item.fetch("currCd")
          next [] if code == "KRW"

          date = Date.strptime(item.fetch("aplyBgnDt"), "%Y%m%d")
          units = PER_HUNDRED_UNTIL.key?(code) && date < PER_HUNDRED_UNTIL[code] ? 100 : 1

          SERIES.filter_map do |dataset, field|
            rate = BigDecimal(item.fetch(field))
            # A series that hasn't started reads 0.
            next unless rate.positive?

            { dataset:, date:, base: ALIASES.fetch(code, code), quote: "KRW", rate: rate / units }
          end
        end
      end

      private

      def request(date)
        params = { pageIndex: 1, pageUnit: PAGE_SIZE, aplyBgnDt: date.iso8601, fxrtTpcd: "", currCd: "" }
        http.get(URL, params:).to_s
      end
    end
  end
end
