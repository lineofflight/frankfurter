# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/bcrg"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe BCRG do
      before do
        VCR.insert_cassette("bcrg", match_requests_on: [:method, :uri])
      end

      after { VCR.eject_cassette }

      let(:adapter) { BCRG.new }

      it "fetches the bulletins posted in the window" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 9), upto: Date.new(2026, 12, 11))
        usd = dataset.find { |r| r[:date] == Date.new(2026, 12, 11) && r[:base] == "USD" }

        _(dataset.map { |r| r[:date] }.uniq.sort).must_equal([9, 10, 11].map { |day| Date.new(2026, 12, day) })
        _(dataset.group_by { |r| r[:date] }.values.map(&:size).uniq).must_equal([13])
        _(dataset.map { |r| r[:quote] }.uniq).must_equal(["GNF"])
        _(usd).must_equal({ date: Date.new(2026, 12, 11), base: "USD", quote: "GNF", rate: 8882.4489 })
      end

      it "maps DTS to XDR" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 9), upto: Date.new(2026, 12, 11))
        xdr = dataset.find { |r| r[:date] == Date.new(2026, 12, 11) && r[:base] == "XDR" }

        _(xdr[:rate]).must_equal(11881.0152)
      end

      it "parses French numbers and rows split across lines" do
        VCR.use_cassette("bcrg_2025", match_requests_on: [:method, :uri], exclusive: true) do
          dataset = adapter.fetch(after: Date.new(2025, 2, 7), upto: Date.new(2025, 2, 7))
          rates = dataset.to_h { |r| [r[:base], r[:rate]] }

          _(dataset.map { |r| r[:date] }.uniq).must_equal([Date.new(2025, 2, 7)])
          _(rates.keys.sort).must_equal(["CAD", "CHF", "CNY", "DKK", "EUR", "GBP", "JPY", "NOK", "SAR", "SEK", "USD",
                                         "XDR", "XOF",])
          _(rates["USD"]).must_equal(8601.996)
          # The CNY rate lands on the line above its code in the text layout.
          _(rates["CNY"]).must_equal(1180.625)
          _(rates["JPY"]).must_equal(56.3843)
        end
      end

      it "dates rows from the bulletin, not the post" do
        VCR.use_cassette("bcrg_retitled", match_requests_on: [:method, :uri], exclusive: true) do
          # Both posted on 26 May; one is titled 22/05 but carries the 21 May bulletin.
          dataset = adapter.fetch(after: Date.new(2026, 5, 26), upto: Date.new(2026, 5, 26))

          _(dataset.map { |r| r[:date] }.uniq.sort).must_equal([Date.new(2026, 5, 21), Date.new(2026, 5, 26)])
        end
      end

      it "skips posts without a bulletin" do
        VCR.eject_cassette
        source = '"source":"https:\/\/www.bcrg-guinee.org\/wp-content\/uploads\/2025\/08\/MISSING.pdf"'
        feed = [{ content: { rendered: "<script>var option = {#{source}};</script>" } },
                { content: { rendered: "<table><tr><td>14,8900</td></tr></table>" } },]

        begin
          VCR.turned_off do
            WebMock.stub_request(:get, /cours_des_devises/)
              .to_return(body: Oj.dump(feed, mode: :compat), headers: { "X-WP-TotalPages" => "1" })
            WebMock.stub_request(:get, %r{/MISSING\.pdf}).to_return(status: 404)

            _(adapter.fetch(after: Date.new(2025, 8, 4), upto: Date.new(2025, 8, 4))).must_equal([])
          end
        ensure
          WebMock.reset!
          VCR.insert_cassette("bcrg", match_requests_on: [:method, :uri])
        end
      end
    end
  end
end
