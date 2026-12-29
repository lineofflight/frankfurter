# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/mnb"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe MNB do
      before do
        VCR.insert_cassette("mnb")
      end

      after { VCR.eject_cassette }

      let(:adapter) { MNB.new }

      def workbook(*rows)
        cells = rows.each.with_index(1).map do |row, number|
          columns = row.each_with_index.map do |value, index|
            ref = "#{("A".."Z").to_a[index]}#{number}"
            next %(<c r="#{ref}"><v>#{value}</v></c>) unless value.is_a?(String)

            %(<c r="#{ref}" t="s"><v>#{strings.index(value)}</v></c>)
          end
          %(<row r="#{number}">#{columns.join}</row>)
        end
        Zip::OutputStream.write_buffer do |zip|
          zip.put_next_entry("xl/sharedStrings.xml")
          zip.write("<sst>#{strings.map { |s| "<si><t>#{s}</t></si>" }.join}</sst>")
          zip.put_next_entry("xl/worksheets/sheet1.xml")
          zip.write("<worksheet><sheetData>#{cells.join}</sheetData></worksheet>")
        end.string
      end

      let(:strings) { ["Dátum/ISO", "Egység", "EUR", "JPY", "BGN", "1", "100", ""] }
      let(:codes) { ["Dátum/ISO", "EUR", "JPY", "BGN"] }
      let(:units) { ["Egység", "1", "100", "1"] }

      it "fetches the days in the window" do
        dates = adapter.fetch(after: Date.new(2025, 3, 24), upto: Date.new(2025, 3, 28)).map { |r| r[:date] }

        _(dates.uniq).must_equal((Date.new(2025, 3, 24)..Date.new(2025, 3, 28)).to_a)
      end

      it "fetches every active currency against the forint" do
        rows = adapter.fetch(after: Date.new(2025, 3, 24), upto: Date.new(2025, 3, 24))

        _(rows.map { |r| r[:base] }.sort).must_equal(MNB::CURRENCIES)
        _(rows.map { |r| r[:quote] }.uniq).must_equal(["HUF"])
      end

      it "fetches a workbook per year the window touches" do
        dates = adapter.fetch(after: Date.new(2025, 12, 31), upto: Date.new(2026, 1, 5)).map { |r| r[:date] }

        _(dates.uniq).must_equal([Date.new(2025, 12, 31), Date.new(2026, 1, 5)])
      end

      it "divides by the unit" do
        rows = adapter.parse(workbook(codes, units, [45740, 398.44, 251.25, 203.72]))

        _(rows).must_equal([
          { date: Date.new(2025, 3, 24), base: "EUR", quote: "HUF", rate: 398.44 },
          { date: Date.new(2025, 3, 24), base: "JPY", quote: "HUF", rate: 2.5125 },
        ])
      end

      it "skips blank and zero cells" do
        _(adapter.parse(workbook(codes, units, [45740, "", 0, ""]))).must_be_empty
      end

      it "returns nothing for a year without rates" do
        _(adapter.parse(workbook(codes, units))).must_be_empty
      end

      it "raises when the workbook has no currency codes" do
        _(-> { adapter.parse(workbook(units)) }).must_raise(RuntimeError)
      end
    end
  end
end
