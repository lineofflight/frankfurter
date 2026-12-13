# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/cbiir"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe CBIIR do
      before do
        VCR.insert_cassette("cbiir", match_requests_on: [:method, :uri])
      end

      after { VCR.eject_cassette }

      let(:adapter) { CBIIR.new }

      def page(*rows, date: "12/12/2026", title: "Exchange Rates")
        cells = rows.map { |label, value| "<tr><td>#{label}</td><td>Name</td><td>#{value}</td><td></td></tr>" }
        table = <<~HTML unless rows.empty?
          <table class="table table-hover table-condensed exrate">
            <tr class="grayheader"><th colspan="6"><span>#{title}</span>&nbsp;<span dir="ltr"><span>#{date}</span></span></th></tr>
            #{cells.join}
          </table>
        HTML
        <<~HTML
          <html><body>
            <select name="ctl00$ucBody$ucContent$ctl00$ddlYear" id="ctl00_ucBody_ucContent_ctl00_ddlYear"></select>
            #{table}
          </body></html>
        HTML
      end

      # Friday 2026-12-11 repeats Thursday's table under its own date.
      it "skips a day that repeats the day before" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 10), upto: Date.new(2026, 12, 12))

        _(dataset.map { |r| r[:date] }.uniq).must_equal([Date.new(2026, 12, 12)])
        _(dataset.map { |r| r[:quote] }.uniq).must_equal(["IRR"])
      end

      it "fetches the whole table per date" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 10), upto: Date.new(2026, 12, 12))

        _(dataset.size).must_equal(47)
        _(dataset.find { |r| r[:base] == "USD" }[:rate]).must_equal(2_011_249.0)
        _(dataset.find { |r| r[:base] == "KRW" }[:rate]).must_equal(1517.462)
      end

      it "starts at the first day of the archive" do
        VCR.use_cassette("cbiir_coverage_start", match_requests_on: [:method, :uri], exclusive: true) do
          dataset = adapter.fetch(after: Date.new(1992, 3, 24), upto: Date.new(1992, 3, 25))

          _(dataset.map { |r| r[:date] }.uniq).must_equal([Date.new(1992, 3, 25)])
          _(dataset.to_h { |r| [r[:base], r[:rate]] }.values_at("USD", "BEF", "TRL", "XEU"))
            .must_equal([1439.0, 42.04, 0.241, 1536.0])
        end
      end

      it "parses IRR per unit with foreign base" do
        records = adapter.parse(page(["USD", "2,011,249"]))

        _(records).must_equal([{ date: Date.new(2026, 12, 12), base: "USD", quote: "IRR", rate: 2_011_249.0 }])
      end

      it "divides by the unit in the label" do
        records = adapter.parse(page(["JPY100", "1,246,817"], ["IDR1000", "109,302"]))

        _(records.map { |r| [r[:base], r[:rate]] }).must_equal([["JPY", 12_468.17], ["IDR", 109.302]])
      end

      it "dates the table by its heading" do
        records = adapter.parse(page(["USD", "1,439"], date: "01/06/1992", title: "Reference Exchange Rates"))

        _(records.first[:date]).must_equal(Date.new(1992, 6, 1))
      end

      it "prices the units the early archive leaves out of the label" do
        records = adapter.parse(page(["BEF", "4,351"], ["ITL", "119"], ["TRL", "137"], date: "21/04/1997"))

        _(records.map { |r| [r[:base], r[:rate]] }).must_equal([["BEF", 43.51], ["ITL", 1.19], ["TRL", 0.0137]])
      end

      it "swaps the riyal and lira rows until 1993-07-08" do
        records = adapter.parse(page(["SAR", "211"], ["TRL", "385"], date: "01/06/1992"))

        _(records.map { |r| [r[:base], r[:rate]] }).must_equal([["TRL", 0.211], ["SAR", 385.0]])
      end

      it "keeps the riyal's row from 1993-07-08" do
        records = adapter.parse(page(["SAR", "1,230"], date: "08/07/1993"))

        _(records.map { |r| [r[:base], r[:rate]] }).must_equal([["SAR", 1230.0]])
      end

      it "prices the taka per one until 2019-01-06" do
        early = adapter.parse(page(["BDT100", "37"], date: "01/06/1992"))
        late = adapter.parse(page(["BDT100", "50,165"], date: "06/01/2019"))

        _(early.first[:rate]).must_equal(37.0)
        _(late.first[:rate]).must_equal(501.65)
      end

      it "returns nothing for a day without a table" do
        _(adapter.parse(page)).must_be_empty
      end

      it "raises on the firewall's rejection page" do
        html = "<html><head><title>Request Rejected</title></head><body>The requested URL was rejected.</body></html>"

        _ { adapter.parse(html) }.must_raise(RuntimeError)
      end
    end
  end
end
