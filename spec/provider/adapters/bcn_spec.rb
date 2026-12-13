# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/bcn"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe BCN do
      before do
        VCR.insert_cassette("bcn", match_requests_on: [:method, :uri, :body])
      end

      after { VCR.eject_cassette }

      let(:adapter) { BCN.new }

      def response(*rows)
        tcs = rows.map do |date, value|
          "<Tc><Fecha>#{date}</Fecha><Valor>#{value}</Valor></Tc>"
        end.join

        <<~XML
          <?xml version="1.0" encoding="utf-8"?>
          <soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/">
            <soap:Body>
              <RecuperaTC_MesResponse xmlns="http://servicios.bcn.gob.ni/">
                <RecuperaTC_MesResult><Detalle_TC xmlns="">#{tcs}</Detalle_TC></RecuperaTC_MesResult>
              </RecuperaTC_MesResponse>
            </soap:Body>
          </soap:Envelope>
        XML
      end

      it "fetches daily rates across a month boundary" do
        dataset = adapter.fetch(after: Date.new(2023, 12, 29), upto: Date.new(2024, 1, 2))

        _(dataset.map { |r| r[:date] }).must_equal((Date.new(2023, 12, 29)..Date.new(2024, 1, 2)).to_a)
        _(dataset.map { |r| [r[:base], r[:quote]] }.uniq).must_equal([["USD", "NIO"]])
        _(dataset.find { |r| r[:date] == Date.new(2024, 1, 1) }[:rate]).must_equal(36.6243)
      end

      it "parses dates and values" do
        records = adapter.parse(response(["2026-03-18", "36.6243"], ["2026-03-19", "36.6243"]))

        _(records).must_equal([
          { date: Date.new(2026, 3, 18), base: "USD", quote: "NIO", rate: 36.6243 },
          { date: Date.new(2026, 3, 19), base: "USD", quote: "NIO", rate: 36.6243 },
        ])
      end

      it "skips empty and zero values" do
        records = adapter.parse(response(["2026-03-18", "36.6243"], ["2026-03-19", ""], ["2026-03-20", "0"]))

        _(records.map { |r| r[:date] }).must_equal([Date.new(2026, 3, 18)])
      end
    end
  end
end
