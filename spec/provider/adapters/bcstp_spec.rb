# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/bcstp"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe BCSTP do
      let(:adapter) { BCSTP.new }

      # Mirrors the live markup, down to the malformed "</ td>" that closes each average.
      def page(date, *rows)
        cells = rows.map do |code, buy, sell, mid|
          values = [[buy, "</td>"], [sell, "</td>"], [mid, "</ td>"]].map do |value, close|
            %(<td align="center"><table class="width-100"><tr><td>#{value}#{close}</tr></table></td>)
          end
          "<tr><td>PAÍS</td><td>Moeda</td><td align=\"center\">#{code}</td>#{values.join}</tr>"
        end
        <<~HTML
          <h2>Data Referência: <span id="data-ref-bc"><span id="ContentPlaceHolder1_data_ref_bc">#{date}</span></span></h2>
          <table class="table table-striped bc"><tbody>
            <tr class="back_trans"><td>PAÍS/ZONA MONETÁRIA</td><td>MOEDA</td><td>COD</td><td>COMPRA</td><td>VENDA</td><td>CÂMBIO MÉDIO</td></tr>
            #{cells.join}
          </tbody></table>
        HTML
      end

      describe "live" do
        before { VCR.insert_cassette("bcstp", match_requests_on: [:method, :uri, :body]) }
        after { VCR.eject_cassette }

        it "fetches weekdays after a date" do
          dataset = adapter.fetch(after: Date.new(2026, 12, 4), upto: Date.new(2026, 12, 9))

          _(dataset.map { |r| r[:date] }.uniq).must_equal((Date.new(2026, 12, 7)..Date.new(2026, 12, 9)).to_a)
          _(dataset.map { |r| r[:quote] }.uniq).must_equal(["STN"])
        end

        it "relays the average with buy and sell" do
          dataset = adapter.fetch(after: Date.new(2026, 12, 4), upto: Date.new(2026, 12, 9))
          day = dataset.select { |r| r[:date] == Date.new(2026, 12, 7) }
          usd = day.find { |r| r[:base] == "USD" }

          _(day.size).must_equal(14)
          _(day.map { |r| r[:base] }).must_include("XDR")
          _(day.find { |r| r[:base] == "EUR" }[:rate]).must_equal(24.5)
          _(usd.slice(:rate, :bid, :ask, :mid)).must_equal({ rate: 22.8532, bid: 22.6831, ask: 23.0233, mid: 22.8532 })
        end
      end

      it "starts at the first table of the archive" do
        VCR.use_cassette("bcstp_coverage_start", match_requests_on: [:method, :uri, :body], exclusive: true) do
          dataset = adapter.fetch(after: Date.new(2011, 12, 29), upto: Date.new(2012, 1, 3))

          _(dataset.map { |r| r[:date] }.uniq).must_equal([Date.new(2012, 1, 3)])
        end
      end

      it "prices tables before the 2018 redenomination in new dobras" do
        VCR.use_cassette("bcstp_redenomination", match_requests_on: [:method, :uri, :body], exclusive: true) do
          dataset = adapter.fetch(after: Date.new(2017, 12, 28), upto: Date.new(2018, 1, 3))
          eur = dataset.select { |r| r[:base] == "EUR" }.to_h { |r| [r[:date], r[:rate]] }

          _(eur).must_equal({ Date.new(2017, 12, 29) => 24.5, Date.new(2018, 1, 3) => 24.5 })
        end
      end

      it "parses STN per unit with foreign base" do
        records = adapter.parse(page("11/12/2026", ["USD", "22,5702", "22,9088", "22,7395"]))

        _(records).must_equal([{ date: Date.new(2026, 12, 11), base: "USD", quote: "STN", rate: 22.7395,
                                 bid: 22.5702, ask: 22.9088, mid: 22.7395, }])
      end

      it "maps DES to XDR" do
        records = adapter.parse(page("11/12/2026", ["DES", "30,1896", "30,1896", "30,1896"]))

        _(records.first[:base]).must_equal("XDR")
      end

      it "returns nothing for a day without a table" do
        _(adapter.parse(page(""))).must_be_empty
      end

      it "raises when the page has no reference date" do
        _ { adapter.parse("<html></html>") }.must_raise(RuntimeError)
      end
    end
  end
end
