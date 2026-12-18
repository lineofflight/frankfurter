# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/rbnz"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe RBNZ do
      let(:adapter) { RBNZ.new }

      describe "fetch" do
        before { VCR.insert_cassette("rbnz", match_requests_on: [:method, :host, :path]) }
        after { VCR.eject_cassette }

        let(:dataset) { adapter.fetch(after: Date.new(2026, 12, 14), upto: Date.new(2026, 12, 17)) }

        it "fetches NZD-based rates within the window" do
          _(dataset).wont_be_empty
          _(dataset.map { |r| r[:base] }.uniq).must_equal(["NZD"])
          _(dataset.map { |r| r[:date] }.uniq.sort).must_equal((Date.new(2026, 12, 14)..Date.new(2026, 12, 17)).to_a)
        end

        it "covers the seventeen currencies and the TWI" do
          quotes = dataset.map { |r| r[:quote] }.uniq.sort

          _(quotes).must_equal([
            "AUD", "CAD", "CNY", "EUR", "GBP", "HKD", "IDR", "INR", "JPY", "KRW", "MYR", "PHP", "SGD", "THB", "TWD",
            "TWI", "USD", "VND",
          ])
        end

        it "quotes USD per NZD" do
          usd = dataset.find { |r| r[:quote] == "USD" }

          _(usd[:rate]).must_be(:>, 0.4)
          _(usd[:rate]).must_be(:<, 0.8)
        end
      end

      describe "workbooks" do
        def requested(after: nil, upto: nil)
          files = []
          download = lambda do |file|
            files << file
            workbook([["Unit", "NZD/USD"]])
          end
          adapter.stub(:download, download) { adapter.fetch(after:, upto:) }
          files
        end

        it "downloads only the current workbook for a recent window" do
          _(requested(after: Date.new(2026, 12, 14))).must_equal(["hb1-daily.xlsx"])
        end

        it "downloads each workbook a window spans" do
          _(requested(after: Date.new(2017, 12, 20), upto: Date.new(2018, 1, 10)))
            .must_equal(["hb1-daily-1999-2017.xlsx", "hb1-daily.xlsx"])
        end

        it "downloads all three for a full backfill" do
          _(requested.size).must_equal(3)
        end
      end

      describe "download" do
        after { WebMock.reset! }

        def user_agent_sent
          url = "#{RBNZ::BASE_URL}hb1-daily.xlsx"
          sent = nil
          WebMock.stub_request(:get, url).to_return do |request|
            sent = request.headers["User-Agent"]
            { body: "" }
          end
          adapter.send(:download, "hb1-daily.xlsx")
          sent
        end

        it "names Line of Flight in the User-Agent RBNZ requires" do
          turn_on_web_bot_auth

          _(user_agent_sent).must_equal("RBNZ-Automated-Agent/LineOfFlight/Frankfurter")
        end

        it "names a self-hosted instance as such" do
          _(user_agent_sent).must_equal("RBNZ-Automated-Agent/SelfHosted/Frankfurter")
        end
      end

      describe "parse" do
        # 36159 and 36160 are 1998-12-30 and 1998-12-31.
        let(:xlsx) do
          workbook([
            [nil, "TWI", "Exchange rates (quoted per NZ$)", "Exchange rates (quoted per NZ$)", "Historical TWI"],
            ["Notes"],
            ["Unit", "Index", "NZD/USD", "NZD/DEM", "Index"],
            ["Series Id", "EXRT.DS41.NZB17", "EXR.DS11.D06", "EXR.DS11.D25", "EXRT.DS41.N"],
            [36159, 60.75, 0.5265, "", 59.1],
            [36160, 60.8, 0.5269, 0.8846, 59.2],
          ])
        end

        it "reads each column's pair from its unit" do
          _(adapter.parse(xlsx)).must_equal([
            { date: Date.new(1998, 12, 30), base: "NZD", quote: "TWI", rate: 60.75 },
            { date: Date.new(1998, 12, 30), base: "NZD", quote: "USD", rate: 0.5265 },
            { date: Date.new(1998, 12, 31), base: "NZD", quote: "TWI", rate: 60.8 },
            { date: Date.new(1998, 12, 31), base: "NZD", quote: "USD", rate: 0.5269 },
            { date: Date.new(1998, 12, 31), base: "NZD", quote: "DEM", rate: 0.8846 },
          ])
        end

        it "keeps dates within after and upto" do
          dates = adapter.parse(xlsx, after: Date.new(1998, 12, 31)).map { |r| r[:date] }.uniq

          _(dates).must_equal([Date.new(1998, 12, 31)])
          _(adapter.parse(xlsx, upto: Date.new(1998, 12, 30)).map { |r| r[:date] }.uniq)
            .must_equal([Date.new(1998, 12, 30)])
        end

        it "raises without a Unit row" do
          error = assert_raises(RuntimeError) { adapter.parse(workbook([["Series Id", "EXR.DS11.D06"], [36160, 0.5]])) }

          _(error.message).must_include("Unit row")
        end
      end

      # Build a workbook shaped like B1: labels as shared strings, numbers inline, blanks as shared empty strings.
      def workbook(rows)
        strings = rows.flatten.grep(String).uniq
        sheet_rows = rows.map.with_index(1) do |row, r|
          cells = row.map.with_index do |value, i|
            ref = "#{("A".ord + i).chr}#{r}"
            case value
            when String then %(<c r="#{ref}" t="s"><v>#{strings.index(value)}</v></c>)
            when Numeric then %(<c r="#{ref}"><v>#{value}</v></c>)
            end
          end
          %(<row r="#{r}">#{cells.join}</row>)
        end

        Zip::OutputStream.write_buffer do |zip|
          zip.put_next_entry("xl/worksheets/sheet1.xml")
          zip.write(%(<?xml version="1.0"?><worksheet><sheetData>#{sheet_rows.join}</sheetData></worksheet>))
          zip.put_next_entry("xl/sharedStrings.xml")
          zip.write(%(<?xml version="1.0"?><sst>#{strings.map { |s| "<si><t>#{s}</t></si>" }.join}</sst>))
        end.string
      end
    end
  end
end
