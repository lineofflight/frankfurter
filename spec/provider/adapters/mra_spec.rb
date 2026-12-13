# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/mra"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe MRA do
      before { VCR.insert_cassette("mra", match_requests_on: [:method, :uri]) }
      after { VCR.eject_cassette }

      let(:adapter) { MRA.new }

      describe "#fetch" do
        let(:rows) { adapter.fetch(after: Date.new(2026, 11, 29), upto: Date.new(2026, 12, 7)) }
        let(:week) { rows.select { |r| r[:date] == Date.new(2026, 12, 7) }.to_h { |r| [r[:base], r[:rate]] } }

        it "fetches weeks keyed by their Monday as MUR per foreign unit" do
          _(rows.map { |r| r[:date] }.uniq).must_equal([Date.new(2026, 11, 30), Date.new(2026, 12, 7)])
          _(rows.all? { |r| r[:quote] == "MUR" }).must_equal(true)
          _(week.size).must_equal(55)
          _(week["USD"]).must_equal(BigDecimal("47.9133"))
          _(week["CMD"]).must_equal(BigDecimal("47.9133"))
          _(week.keys).wont_include("EMU")
        end

        it "divides currencies quoted per 100 units" do
          _(week["JPY"]).must_equal(BigDecimal("0.3"))
          _(week["VND"]).must_equal(BigDecimal("0.001829"))
        end

        it "pairs values that wrap above their row" do
          _(week["DKK"]).must_equal(BigDecimal("6.9645"))
          _(week["SGD"]).must_equal(BigDecimal("39.16"))
          _(week["SEK"]).must_equal(BigDecimal("4.6493"))
        end
      end

      it "keeps the coming week, published ahead, through validation" do
        rows = adapter.fetch(after: Date.new(2026, 11, 30), upto: Date.new(2026, 12, 7))

        Date.stub(:today, Date.new(2026, 12, 3)) do
          RateValidation.reject!(rows, lead_days: MRA.lead_days)
        end

        _(rows.map { |r| r[:date] }.uniq).must_equal([Date.new(2026, 12, 7)])
        _(rows.size).must_equal(55)
      end

      it "starts at the first circular in September 2020" do
        rows = adapter.fetch(after: Date.new(2020, 9, 6), upto: Date.new(2020, 9, 13))

        _(rows.map { |r| r[:date] }.uniq).must_equal([Date.new(2020, 9, 7)])
        _(rows.find { |r| r[:base] == "USD" }[:rate]).must_equal(BigDecimal("39.8433"))
      end

      it "keeps weekly customs rates out of blends" do
        _(Dataset["MRA"].blends?).must_equal(false)
      end

      describe "#parse_index" do
        def index(*rows)
          cells = rows.map do |from, to, week|
            link = "<a href=\"/download/RateOfExchangeWk#{week}.pdf\">Circular</a>"
            "<tr><td>#{from}</td><td>#{to}</td><td>#{link}</td></tr>"
          end
          "<table>#{cells.join}</table>"
        end

        it "starts a misdated period on the Monday its Sunday end closes" do
          html = index(
            ["05 January 2025", "12 January 2025", "012025"],
            ["30 December 2024", "05 January 2025", "522024"],
          )

          _(adapter.parse_index(html)).must_equal([
            [Date.new(2024, 12, 30), "https://www.mra.mu/download/RateOfExchangeWk522024.pdf"],
            [Date.new(2025, 1, 6), "https://www.mra.mu/download/RateOfExchangeWk012025.pdf"],
          ])
        end

        it "reads non-breaking spaces and ignores a mistyped end year" do
          html = index(["17 November&nbsp;2025", "23 November 2023", "462025"])

          _(adapter.parse_index(html).first.first).must_equal(Date.new(2025, 11, 17))
        end

        it "raises when the index lists no circulars" do
          _ { adapter.parse_index("<table></table>") }.must_raise(RuntimeError)
        end
      end

      describe "#parse_runs" do
        let(:date) { Date.new(2026, 12, 7) }

        def text_run(text, xpos, ypos)
          PDF::Reader::TextRun.new(xpos, ypos, 20, 10, text)
        end

        it "raises on a value without a code beside it" do
          runs = [text_run("Customs Department", 262, 50), text_run("1.2345", 532, 50)]

          _ { adapter.parse_runs(runs, date:) }.must_raise(RuntimeError)
        end

        it "raises when a circular has no rates" do
          _ { adapter.parse_runs([text_run("MAURITIUS REVENUE AUTHORITY", 202, 700)], date:) }.must_raise(RuntimeError)
        end
      end
    end
  end
end
