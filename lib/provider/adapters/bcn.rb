# frozen_string_literal: true

require "ox"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Banco Central de Nicaragua. Publishes the official exchange rate of the córdoba against the US dollar through a
    # SOAP web service. RecuperaTC_Mes returns every day of a month, dated ahead through month end, since 2012.
    class BCN < Adapter
      ENDPOINT = "https://servicios.bcn.gob.ni/Tc_Servicio/ServicioTC.asmx"
      SOAP_ACTION = '"http://servicios.bcn.gob.ni/RecuperaTC_Mes"'

      class << self
        def backfill_range = 30
      end

      def fetch(after: nil, upto: nil)
        upto ||= Date.today
        month = Date.new(after.year, after.month, 1)
        dataset = []

        while month <= upto
          sleep(0.2) unless dataset.empty?
          dataset.concat(parse(fetch_month(month)).select { |r| r[:date].between?(after, upto) })
          month = month.next_month
        end

        dataset
      end

      def parse(xml)
        Ox.load(xml).locate("*/Tc").filter_map do |tc|
          date = tc.locate("Fecha").first&.text
          value = tc.locate("Valor").first&.text
          next unless date && value

          rate = Float(value)
          next if rate.zero?

          { date: Date.parse(date), base: "USD", quote: "NIO", rate: }
        end
      end

      private

      def fetch_month(month)
        http
          .headers("Content-Type" => "text/xml; charset=utf-8", "SOAPAction" => SOAP_ACTION)
          .post(ENDPOINT, body: envelope(month))
          .to_s
      end

      def envelope(month)
        <<~XML
          <?xml version="1.0" encoding="utf-8"?>
          <soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/" xmlns:tns="http://servicios.bcn.gob.ni/">
            <soap:Body>
              <tns:RecuperaTC_Mes>
                <tns:Ano>#{month.year}</tns:Ano>
                <tns:Mes>#{month.month}</tns:Mes>
              </tns:RecuperaTC_Mes>
            </soap:Body>
          </soap:Envelope>
        XML
      end
    end
  end
end
