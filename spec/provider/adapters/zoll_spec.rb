# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/zoll"

class Provider
  module Adapters
    describe ZOLL do
      before do
        VCR.insert_cassette("zoll", match_requests_on: [:method, :uri])
      end

      after { VCR.eject_cassette }

      let(:adapter) { ZOLL.new }

      it "fetches both tables for a month" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 1), upto: Date.new(2026, 12, 31))
        rates = dataset.to_h { |r| [r[:quote], r[:rate]] }

        _(dataset.map { |r| r[:date] }.uniq).must_equal([Date.new(2026, 12, 1)])
        _(dataset.map { |r| r[:base] }.uniq).must_equal(["EUR"])
        _(rates["USD"]).must_equal(BigDecimal("1.0968"))
        _(rates["AED"]).must_equal(BigDecimal("4.10292"))
      end

      it "stores a currency shared by several countries once" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 1), upto: Date.new(2026, 12, 31))

        _(dataset.map { |r| r[:quote] }.tally.values.uniq).must_equal([1])
        _(dataset.count { |r| r[:quote] == "XOF" }).must_equal(1)
      end

      it "reads after as inclusive and keeps mid-month rates on their own dates" do
        dataset = adapter.fetch(after: Date.new(2004, 1, 21), upto: Date.new(2004, 1, 31))

        _(dataset).must_equal([
          { date: Date.new(2004, 1, 21), base: "EUR", quote: "ZAR", rate: BigDecimal("9.0622") },
          { date: Date.new(2004, 1, 28), base: "EUR", quote: "TRL", rate: BigDecimal("1677660") },
        ])
      end

      it "stops at upto within a month" do
        dataset = adapter.fetch(after: Date.new(2004, 1, 21), upto: Date.new(2004, 1, 27))

        _(dataset.map { |r| r[:quote] }).must_equal(["ZAR"])
      end

      describe "#parse" do
        it "reads decimal commas behind a byte order mark, whatever the encoding tag" do
          csv = "\uFEFFTürkei;TR;55,3197;TRY;01.12.2026;31.12.2026;;\r\n".b

          _(adapter.parse(csv)).must_equal([
            { date: Date.new(2026, 12, 1), base: "EUR", quote: "TRY", rate: BigDecimal("55.3197") },
          ])
        end

        it "keeps every digit of a hyperinflation rate" do
          csv = "Venezuela;VE;4865532,40908;VES;01.10.2021;31.10.2021;;\r\n"

          _(adapter.parse(csv).first[:rate]).must_equal(BigDecimal("4865532.40908"))
        end

        it "labels the old manat's last month as TMM" do
          csv = "Turkmenistan;TM;20092,5;TMT;01.02.2009;28.02.2009;;\r\n" \
                "Turkmenistan;TM;3,6765;TMT;01.03.2009;31.03.2009;;\r\n"

          _(adapter.parse(csv).map { |r| r[:quote] }).must_equal(["TMM", "TMT"])
        end

        it "accepts a separator inside the note" do
          csv = "Turkmenistan;TM;18696;TMM;01.12.2008;31.12.2008;14.250,00 TMM geändert; dies entspricht 56,1%.;\r\n"

          _(adapter.parse(csv).map { |r| r[:rate] }).must_equal([18_696])
        end

        it "skips rows without a rate" do
          csv = "Russland;RU;;RUB;01.12.2026;31.12.2026;Die EZB setzt die Veröffentlichung aus.;\r\n" \
                "Bulgarien;BG;;;01.01.2026;31.01.2026;;\r\n" \
                "Nordkorea;KP;0;KPW;01.03.2010;31.03.2010;;\r\n"

          _(adapter.parse(csv)).must_be_empty
        end

        it "returns nothing for an empty export" do
          _(adapter.parse("\uFEFF")).must_be_empty
        end

        it "raises on a body that isn't the export" do
          error = _ { adapter.parse("<!DOCTYPE html>\n<html></html>\n") }.must_raise(RuntimeError)
          _(error.message).must_include("ZOLL")
        end
      end
    end
  end
end
