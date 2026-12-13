# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/bou"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe BOU do
      before do
        VCR.insert_cassette("bou", match_requests_on: [:method, :host, :path])
      end

      after do
        VCR.eject_cassette
      end

      let(:adapter) { BOU.new }

      it "fetches the USD/UGX mid-rate within the bounds" do
        dataset = adapter.fetch(after: Date.new(2026, 11, 26), upto: Date.new(2026, 11, 30))

        _(dataset).must_equal([
          { date: Date.new(2026, 11, 26), base: "USD", quote: "UGX", rate: 4297.38 },
          { date: Date.new(2026, 11, 27), base: "USD", quote: "UGX", rate: 4313.41 },
          { date: Date.new(2026, 11, 30), base: "USD", quote: "UGX", rate: 4315.95 },
        ])
      end

      it "keeps the published mid where it differs from the buy/sell midpoint" do
        dataset = adapter.fetch(after: Date.new(2016, 12, 22), upto: Date.new(2016, 12, 22))

        _(dataset.map { |r| r[:rate] }).must_equal([3568.83])
      end

      it "rounds the mid to the two decimals the workbook shows" do
        dataset = adapter.fetch(after: Date.new(2015, 3, 12), upto: Date.new(2015, 3, 12))

        _(dataset.map { |r| r[:rate] }).must_equal([3026.99])
      end

      it "rounds as Excel displays a cell, not as Float#round does" do
        dataset = adapter.fetch(after: Date.new(2005, 9, 5), upto: Date.new(2005, 9, 5))

        _(dataset.map { |r| r[:rate] }).must_equal([1835.08])
      end

      it "starts on the first day of the series" do
        dataset = adapter.fetch(upto: Date.new(2005, 9, 2))

        _(dataset.map { |r| r[:date] }).must_equal([Date.new(2005, 9, 1), Date.new(2005, 9, 2)])
      end

      it "drops the time of day from a date serial" do
        dataset = adapter.fetch(after: Date.new(2017, 7, 19), upto: Date.new(2017, 7, 19))

        _(dataset.map { |r| r[:rate] }).must_equal([3600.78])
      end

      it "raises when the download folder does not redirect" do
        VCR.eject_cassette

        begin
          VCR.turned_off do
            WebMock.stub_request(:get, BOU::FOLDER_URL).to_return(status: 200, body: "<!doctype html>")

            error = _ { adapter.workbook_url }.must_raise(RuntimeError)
            _(error.message).must_match(/did not redirect/)
          end
        ensure
          WebMock.reset!
          VCR.insert_cassette("bou", match_requests_on: [:method, :host, :path])
        end
      end
    end
  end
end
