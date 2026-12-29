# frozen_string_literal: true

require_relative "../../helper"
require "provider/adapters/douane"

class Provider < Sequel::Model(:providers)
  module Adapters
    describe DOUANE do
      before do
        VCR.insert_cassette("douane", match_requests_on: [:method, :uri])
      end

      after { VCR.eject_cassette }

      let(:adapter) { DOUANE.new }

      it "fetches monthly rates with EUR as base" do
        dataset = adapter.fetch(after: Date.new(2026, 12, 1), upto: Date.new(2027, 1, 1))

        _(dataset.map { |r| r[:date] }.uniq).must_equal([Date.new(2026, 12, 1), Date.new(2027, 1, 1)])
        _(dataset.size).must_be(:>, 30)
        _(dataset.all? { |r| r[:base] == "EUR" }).must_equal(true)
        _(dataset.find { |r| r[:quote] == "USD" && r[:date] == Date.new(2027, 1, 1) }[:rate]).must_equal(1.0678)
      end

      it "emits one row per currency and date" do
        dataset = adapter.fetch(after: Date.new(2027, 1, 1), upto: Date.new(2027, 1, 1))
        quotes = dataset.map { |r| r[:quote] }

        _(quotes.uniq.size).must_equal(quotes.size)
        _(quotes).wont_include("EUR")
      end

      it "starts at the first file when a window opens before it" do
        dataset = adapter.fetch(after: Date.new(2003, 12, 31), upto: Date.new(2004, 1, 31))

        _(dataset.map { |r| r[:date] }.uniq.sort)
          .must_equal([Date.new(2004, 1, 1), Date.new(2004, 1, 21), Date.new(2004, 1, 28)])
        _(dataset.map { |r| r[:quote] }).must_include("XPF")
      end

      it "fetches the following month's file" do
        dataset = Date.stub(:today, Date.new(2026, 12, 29)) { adapter.fetch(after: Date.new(2026, 12, 1)) }

        _(dataset.map { |r| r[:date] }.max).must_equal(Date.new(2027, 1, 1))
      end

      it "finds nothing new in a month that isn't published yet" do
        _(adapter.fetch(after: Date.new(2027, 2, 1), upto: Date.new(2027, 2, 1))).must_be_empty
      end

      describe "#parse" do
        let(:header) { "Libelle pays;Code Pays;Date Debut validite;Date Fin Validite;Cours;Code Monnaie\n" }

        def quotes(*rows)
          adapter.parse(header + rows.join("\n")).map { |r| [r[:date].to_s, r[:quote], r[:rate]] }
        end

        it "strips the binary expansion from a rate" do
          records = adapter.parse(
            "#{header}EMI.ARAB;AE;01/12/2026;31/12/2026;4.02958999999999978314235704601742327213287353515625;AED;\n",
          )

          _(records).must_equal([{ date: Date.new(2026, 12, 1), base: "EUR", quote: "AED", rate: 4.02959 }])
        end

        it "deduplicates countries sharing a currency" do
          _(quotes(
              "ANTIGUA;AG;01/12/2026;31/12/2026;2.97054;XCD;",
              "ANGUILLA;AI;01/12/2026;31/12/2026;2.97054;XCD;",
            )).must_equal([["2026-12-01", "XCD", 2.97054]])
        end

        it "skips the euro area" do
          _(quotes("AUTRICHE;AT;01/01/2004;;1;EUR;")).must_be_empty
        end

        it "keeps a mid-month correction as a second observation" do
          _(quotes(
              "AFR.SUD;ZA;01/01/2004;20/01/2004;8.1234;ZAR;",
              "AFR.SUD;ZA;21/01/2004;31/01/2004;9.0622;ZAR;",
            )).must_equal([["2004-01-01", "ZAR", 8.1234], ["2004-01-21", "ZAR", 9.0622]])
        end

        it "splits the CFA label by country and maps the CFP label" do
          _(quotes(
              "BENIN;BJ;01/01/2004;31/07/2011;655.957;CFA;",
              "GABON;GA;01/01/2004;31/07/2011;655.957;CFA;",
              "POLYNES.;PF;01/01/2004;16/06/2013;119.33174;CFP;",
            )).must_equal([
              ["2004-01-01", "XOF", 655.957],
              ["2004-01-01", "XAF", 655.957],
              ["2004-01-01", "XPF", 119.33174],
            ])
        end

        it "files third-dollar values labelled ZWD under ZWR" do
          _(quotes(
              "ZIMBABWE;ZW;01/06/2008;30/06/2008;46794;ZWD;",
              "ZIMBABWE;ZW;01/10/2008;31/10/2008;49.161;ZWD;",
            )).must_equal([["2008-06-01", "ZWD", 46_794.0], ["2008-10-01", "ZWR", 49.161]])
        end

        it "files 2021 peso values labelled CUC under CUP" do
          _(quotes(
              "CUBA;CU;01/02/2021;28/02/2021;1.2234;CUC;",
              "CUBA;CU;01/03/2021;31/03/2021;29.1278;CUC;",
              "CUBA;CU;01/11/2021;30/11/2021;28.41;CUC;",
              "CUBA;CU;01/12/2021;31/12/2021;1.132;CUC;",
            )).must_equal([
              ["2021-02-01", "CUC", 1.2234],
              ["2021-03-01", "CUP", 29.1278],
              ["2021-11-01", "CUP", 28.41],
              ["2021-12-01", "CUC", 1.132],
            ])
        end

        it "relays implausible values as published" do
          _(quotes("IRAN;IR;01/11/2026;30/11/2026;47180.7;IRR;")).must_equal([["2026-11-01", "IRR", 47_180.7]])
        end

        it "raises on the error page served without a session" do
          error = _ { adapter.parse("<!DOCTYPE html>\n<title>Erreur session</title>") }.must_raise(RuntimeError)

          _(error.message).must_include("DOUANE")
        end
      end
    end
  end
end
