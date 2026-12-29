# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/cbsa"

class Provider
  module Adapters
    describe CBSA do
      before do
        VCR.insert_cassette("cbsa", match_requests_on: [:method, :uri])
      end

      after { VCR.eject_cassette }

      let(:adapter) { CBSA.new }

      def row(code, rate, id: 1, date: "2026-12-22", source: "CBSA", to: "CAD")
        {
          "ExchangeRateId" => id,
          "Rate" => rate,
          "ExchangeRateEffectiveTimestamp" => "#{date}T00:00:00.000Z",
          "ExchangeRateExpiryTimestamp" => "#{date}T23:59:59.000Z",
          "ExchangeRateSource" => source,
          "FromCurrency" => { "Value" => code },
          "ToCurrency" => { "Value" => to },
        }
      end

      def parse(*rows)
        adapter.parse({ "ForeignExchangeRates" => rows }.to_json)
      end

      def assert_requested_range(start_date, end_date)
        WebMock.assert_requested(:get, CBSA::URL, query: { startDate: start_date, endDate: end_date, limit: "5000" })
      end

      describe "over three days" do
        let(:dataset) { adapter.fetch(after: Date.new(2026, 12, 22), upto: Date.new(2026, 12, 24)) }

        it "fetches every day" do
          _(dataset.map { |r| r[:date] }.uniq.sort).must_equal((Date.new(2026, 12, 22)..Date.new(2026, 12, 24)).to_a)
        end

        it "keeps CAD per foreign unit as published" do
          rates = dataset.select { |r| r[:date] == Date.new(2026, 12, 24) }.to_h { |r| [r[:base], r[:rate]] }

          _(dataset.map { |r| r[:quote] }.uniq).must_equal(["CAD"])
          _(rates["EUR"]).must_equal(1.5344)
          _(rates["USD"]).must_equal(1.4377)
        end

        it "includes the rates of both the Bank of Canada and the agency" do
          bases = dataset.map { |r| r[:base] }.uniq

          _(bases).must_include("GBP")
          _(bases).must_include("AED")
        end

        it "leaves out placeholders and rates the agency doesn't have" do
          _(dataset.map { |r| r[:base] } & ["CAD", "ERP", "SKL", "XXD", "SYP", "MNT", "IRR"]).must_be_empty
        end

        it "emits one positive rate per pair and date" do
          _(dataset.map { |r| r.values_at(:date, :base, :quote) }.uniq.size).must_equal(dataset.size)
          _(dataset.all? { |r| r[:rate].positive? }).must_equal(true)
        end
      end

      it "drops zero rates" do
        _(parse(row("SYP", "0"), row("AED", "0.39263")).map { |r| r[:base] }).must_equal(["AED"])
      end

      it "drops placeholder codes and CAD against itself" do
        _(parse(row("SKL", "1"), row("ERP", "1.0003"), row("XXD", "0.000001"), row("CAD", "1"))).must_be_empty
      end

      it "keeps retired currencies the agency still lists" do
        _(parse(row("HRK", "0.20419")).map { |r| r[:base] }).must_equal(["HRK"])
      end

      it "collapses identical duplicates" do
        _(parse(row("ALL", "0.01715", id: 1), row("ALL", "0.01715", id: 2)).size).must_equal(1)
      end

      it "takes the later row when duplicates differ" do
        rows = [
          row("AUD", "0.8956", id: 5580628, date: "2022-08-05", source: "BoC"),
          row("AUD", "0.8913", id: 5580607, date: "2022-08-05"),
        ]

        _(parse(*rows).map { |r| r[:rate] }).must_equal([0.8956])
      end

      it "raises when a response may be truncated" do
        _ { parse(*Array.new(CBSA::LIMIT) { row("AED", "0.39263") }) }.must_raise(RuntimeError)
      end

      it "flags itself as a source that may revise published values" do
        _(CBSA.revises?).must_equal(true)
      end

      it "fits a backfill window well inside the limit" do
        _(CBSA.backfill_range * 173).must_be(:<, CBSA::LIMIT)
      end

      describe "request window" do
        before do
          VCR.eject_cassette
          VCR.turn_off!
          WebMock.reset_executed_requests!
          WebMock.stub_request(:get, /exchange-rate-lambda/).to_return(body: { "ForeignExchangeRates" => [] }.to_json)
        end

        after do
          WebMock.reset!
          VCR.turn_on!
          VCR.insert_cassette("cbsa", match_requests_on: [:method, :uri])
        end

        it "starts no earlier than the API allows" do
          Date.stub(:today, Date.new(2027, 6, 15)) do
            adapter.fetch(after: Date.new(2018, 6, 10), upto: Date.new(2018, 6, 29))
          end

          assert_requested_range("2018-06-17", "2018-06-29")
        end

        it "skips a window the API no longer serves" do
          dataset = Date.stub(:today, Date.new(2027, 6, 15)) do
            adapter.fetch(after: Date.new(2018, 1, 2), upto: Date.new(2018, 1, 21))
          end

          _(dataset).must_be_empty
          WebMock.assert_not_requested(:get, /exchange-rate-lambda/)
        end

        it "leaves a day out until it has started in Ottawa" do
          Time.stub(:now, Time.utc(2026, 12, 30, 4, 59)) { adapter.fetch(after: Date.new(2026, 12, 28)) }

          assert_requested_range("2026-12-28", "2026-12-29")

          Time.stub(:now, Time.utc(2026, 12, 30, 5)) { adapter.fetch(after: Date.new(2026, 12, 28)) }

          assert_requested_range("2026-12-28", "2026-12-30")
        end
      end
    end
  end
end
