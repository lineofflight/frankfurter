# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/cbbz"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe CBBZ do
      before do
        VCR.insert_cassette("cbbz", match_requests_on: [:method, :uri], preserve_exact_body_bytes: true)
      end

      after { VCR.eject_cassette }

      let(:adapter) { CBBZ.new }

      def payload(*rows, labels: ["United States Buy", "United States Sell"])
        cols = [{ label: "End of Period", type: "date" }] + labels.map { |label| { label:, type: "number" } }
        Oj.dump({ cols:, rows: rows.map { |row| { c: row.map { |v| v.nil? ? {} : { v: } } } } }, mode: :compat)
      end

      it "fetches rates with date range" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 6), upto: Date.new(2026, 12, 11))

        _(dataset).wont_be_empty
        _(dataset.map { |r| r[:date] }.uniq.sort).must_equal((Date.new(2026, 12, 7)..Date.new(2026, 12, 11)).to_a)
      end

      it "fetches the four currencies quoted both ways" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 6), upto: Date.new(2026, 12, 11))
        sample = dataset.select { |r| r[:date] == Date.new(2026, 12, 11) }

        _(sample.map { |r| r[:base] }.sort).must_equal(["CAD", "EUR", "GBP", "USD"])
        _(sample.map { |r| r[:quote] }.uniq).must_equal(["BZD"])
      end

      it "parses the mid of buying and selling" do
        records = adapter.parse(payload(["Date(2026, 11, 11)", 2.0, 2.0175]))

        _(records.length).must_equal(1)
        _(records.first[:date]).must_equal(Date.new(2026, 12, 11))
        _(records.first[:base]).must_equal("USD")
        _(records.first[:quote]).must_equal("BZD")
        _(records.first[:rate]).must_equal(2.00875)
      end

      it "skips currencies with a selling rate only" do
        labels = ["Barbados Sell", "Eastern Caribbean Sell"]
        records = adapter.parse(payload(["Date(2026, 11, 11)", 1.0088, 0.7472], labels:))

        _(records).must_be_empty
      end

      it "skips a currency when either leg is blank or zero" do
        labels = ["Euro Buy", "Euro Sell", "United States Buy", "United States Sell"]
        records = adapter.parse(payload(["Date(2021, 3, 23)", 0.0, 0.0095, nil, 2.0175], labels:))

        _(records).must_be_empty
      end

      it "raises on an unexpected payload" do
        _ { adapter.parse("{}") }.must_raise(RuntimeError)
      end

      it "raises on an unexpected date" do
        _ { adapter.parse(payload(["2026-12-11", 2.0, 2.0175])) }.must_raise(RuntimeError)
      end
    end
  end
end
