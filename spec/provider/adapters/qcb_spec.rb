# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/qcb"

class Provider
  module Adapters
    describe QCB do
      before do
        VCR.insert_cassette("qcb", match_requests_on: [:method, :uri])
      end

      after { VCR.eject_cassette }

      let(:adapter) { QCB.new }

      def row(code, datetime, rate, fixed: "N")
        { "CURR_CODE" => code, "RATE_DATETIME" => datetime, "RATE_AMOUT" => rate, "FIX_FLAG" => fixed }
      end

      # Serves pages in order, linked by odata.nextLink.
      def stub_pages(*pages)
        urls = pages.each_index.map { |i| "https://www.qcb.gov.qa/page#{i}" }
        pages.each_with_index do |rows, i|
          body = { "value" => rows, "odata.nextLink" => urls[i + 1] }.compact.to_json
          pattern = i.zero? ? /getbytitle\('ExchangeRates'\)/ : urls[i]
          WebMock.stub_request(:get, pattern).to_return(body:)
        end
      end

      it "fetches rates for a date range" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 24), upto: Date.new(2026, 12, 27))

        _(dataset.map { |r| r[:date] }.uniq.sort).must_equal((Date.new(2026, 12, 24)..Date.new(2026, 12, 27)).to_a)
        _(dataset.map { |r| r[:base] }.uniq.sort).must_equal(["AUD", "CAD", "CHF", "EUR", "GBP", "HKD"])
        _(dataset.map { |r| r[:quote] }.uniq).must_equal(["QAR"])
        _(dataset.size).must_equal(24)
      end

      it "keeps QAR per foreign unit as published" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 27), upto: Date.new(2026, 12, 27))
        rates = dataset.to_h { |r| [r[:base], r[:rate]] }

        _(rates["EUR"]).must_equal(3.9056)
        _(rates["CHF"]).must_equal(4.2257)
      end

      it "takes the date as written" do
        page = { "value" => [row("EUR", "2024-11-07T21:00:00Z", 3.939)] }

        _(adapter.parse(page)).must_equal([{ date: Date.new(2024, 11, 7), base: "EUR", quote: "QAR", rate: 3.939 }])
      end

      it "skips the USD parity, frozen rows and blank rates" do
        page = { "value" => [
          row("USD", "2024-02-06T00:00:00Z", 3.64, fixed: "Y"),
          row("CNH", "2022-10-25T00:00:00Z", 0.5146),
          row("JPY", "2021-12-27T07:00:00Z", 0.0321),
          row("GBP", "2026-12-27T06:00:00Z", nil),
        ] }

        _(adapter.parse(page)).must_be_empty
      end

      describe "paging" do
        before { VCR.eject_cassette }

        after do
          WebMock.reset!
          VCR.insert_cassette("qcb", match_requests_on: [:method, :uri])
        end

        it "keeps the newest import of a restated day" do
          VCR.turned_off do
            stub_pages(
              [row("EUR", "2025-10-09T09:00:00Z", 4.2276)],
              [row("EUR", "2025-10-09T06:00:00Z", 4.2458)],
            )

            _(adapter.fetch.map { |r| r[:rate] }).must_equal([4.2276])
          end
        end

        it "stops at the page that passes the window" do
          VCR.turned_off do
            stub_pages(
              [row("EUR", "2025-10-09T06:00:00Z", 4.2458), row("JPY", "2021-12-27T07:00:00Z", 0.0321)],
              [row("EUR", "2025-10-08T06:00:00Z", 4.24), row("EUR", "2025-10-07T06:00:00Z", 4.26)],
              [row("GBP", "2025-10-09T06:00:00Z", 4.8898)],
            )
            dataset = adapter.fetch(after: Date.new(2025, 10, 8))

            _(dataset.map { |r| [r[:base], r[:date].day] }).must_equal([["EUR", 9], ["EUR", 8]])
          end
        end
      end

      it "raises when the response has no rows key" do
        _ { adapter.parse({ "odata.error" => {} }) }.must_raise(KeyError)
      end
    end
  end
end
