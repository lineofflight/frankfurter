# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/bch"
require "rate_validation"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe BCH do
      before do
        VCR.insert_cassette("bch")
      end

      after { VCR.eject_cassette }

      let(:adapter) { BCH.new }

      it "fetches the buying rate as lempiras per dollar" do
        rows = adapter.fetch(after: Date.new(2026, 12, 9), upto: Date.new(2026, 12, 11))

        _(rows).must_equal([
          { date: Date.new(2026, 12, 9), base: "USD", quote: "HNL", rate: 26.9006 },
          { date: Date.new(2026, 12, 10), base: "USD", quote: "HNL", rate: 26.8926 },
          { date: Date.new(2026, 12, 11), base: "USD", quote: "HNL", rate: 26.8891 },
        ])
      end

      it "reaches the 2000-01-03 archive start" do
        rows = adapter.fetch(after: Date.new(2000, 1, 3), upto: Date.new(2000, 1, 4))

        _(rows.map { |r| r[:date] }).must_equal([Date.new(2000, 1, 3), Date.new(2000, 1, 4)])
        _(rows.map { |r| r[:rate] }).must_equal([14.5, 14.5])
      end

      it "keeps a rate published ahead of a holiday week" do
        rows = adapter.fetch(after: Date.new(2025, 9, 26), upto: Date.new(2025, 10, 6))
        Date.stub(:today, Date.new(2025, 9, 26)) { RateValidation.reject!(rows, lead_days: BCH.lead_days) }

        _(rows.map { |r| r[:date] }).must_equal([Date.new(2025, 9, 26), Date.new(2025, 10, 6)])
      end

      it "rounds float noise to the four decimals the workbook displays" do
        cells = '<c r="A2"><v>46367</v></c><c r="B2" t="s"><v>1</v></c><c r="C2"><v>26.889100000000013</v></c>'
        rows = adapter.parse(workbook("<row r=\"2\">#{cells}</row>"))

        _(rows).must_equal([{ date: Date.new(2026, 12, 11), base: "USD", quote: "HNL", rate: 26.8891 }])
      end

      it "raises on a workbook without Compra rows" do
        _ { adapter.parse(workbook('<row r="1"><c r="A1" t="s"><v>0</v></c></row>')) }.must_raise(RuntimeError)
      end

      def workbook(rows)
        Zip::OutputStream.write_buffer do |zip|
          zip.put_next_entry("xl/sharedStrings.xml")
          zip.write("<sst><si><t>Fecha</t></si><si><t>Compra</t></si></sst>")
          zip.put_next_entry("xl/worksheets/sheet1.xml")
          zip.write("<worksheet><sheetData>#{rows}</sheetData></worksheet>")
        end.string
      end
    end
  end
end
