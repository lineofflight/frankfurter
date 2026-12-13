# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/nzcs"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe NZCS do
      before { VCR.insert_cassette("nzcs", match_requests_on: [:method, :uri]) }
      after { VCR.eject_cassette }

      let(:adapter) { NZCS.new }

      it "fetches the current and next periods keyed by their first day" do
        rows = adapter.fetch(after: Date.new(2026, 12, 6), upto: Date.new(2026, 12, 21))

        _(rows.map { |r| r[:date] }.uniq).must_equal([Date.new(2026, 12, 7), Date.new(2026, 12, 21)])
        _(rows.size).must_equal(56)
        _(rows.all? { |r| r[:base] == "NZD" }).must_equal(true)
        _(rows.find { |r| r[:date] == Date.new(2026, 12, 7) && r[:quote] == "USD" }[:rate]).must_equal(0.54)
        _(rows.find { |r| r[:date] == Date.new(2026, 12, 21) && r[:quote] == "CLP" }[:rate]).must_equal(555.12)
      end

      it "keeps the next period, published ahead, through validation" do
        rows = adapter.fetch(after: Date.new(2026, 12, 7), upto: Date.new(2026, 12, 21))

        Date.stub(:today, Date.new(2026, 12, 9)) do
          RateValidation.reject!(rows, lead_days: NZCS.lead_days)
        end

        _(rows.map { |r| r[:date] }.uniq).must_equal([Date.new(2026, 12, 21)])
        _(rows.size).must_equal(28)
      end

      it "reads the history when the window opens more than a period before the current file" do
        rows = adapter.fetch(after: Date.new(2026, 11, 22), upto: Date.new(2026, 12, 7))
        usd = rows.select { |r| r[:quote] == "USD" }.to_h { |r| [r[:date], r[:rate]] }

        _(usd).must_equal({ Date.new(2026, 11, 23) => 0.55, Date.new(2026, 12, 7) => 0.54 })
      end

      it "starts at the first period in May 1997" do
        rows = adapter.fetch(after: Date.new(1997, 4, 21), upto: Date.new(1997, 5, 6))
        usd = rows.select { |r| r[:quote] == "USD" }.to_h { |r| [r[:date], r[:rate]] }

        _(usd).must_equal({ Date.new(1997, 4, 22) => 0.68, Date.new(1997, 5, 6) => 0.69 })
        _(rows.map { |r| r[:quote] }).must_include("DEM")
        _(rows.map { |r| r[:quote] }).wont_include("EUR")
      end

      it "skips a period the current file leaves blank" do
        xml = <<~XML
          <?xml version="1.0"?>
          <exchangeRateList>
              <exchangeRate>
                  <currencyCode>FJD</currencyCode>
                  <dateNow>2026-12-20</dateNow>
                  <rateNow>1.22</rateNow>
                  <dateFuture></dateFuture>
                  <rateFuture></rateFuture>
              </exchangeRate>
          </exchangeRateList>
        XML

        _(adapter.parse(xml)).must_equal([{ date: Date.new(2026, 12, 7), base: "NZD", quote: "FJD", rate: 1.22 }])
      end
    end
  end
end
