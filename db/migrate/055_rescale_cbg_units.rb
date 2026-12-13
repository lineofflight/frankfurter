# frozen_string_literal: true

require "bucket"
require "currency_summary"
require "rate_precision"
require "rate_rollup"
require "rate_spike"

# CBG's valuation table quotes the Japanese yen, Danish krone, Norwegian krone and Swedish krona per 100 units and the
# CFA franc per 5000. Its JSON feed omits the units, and the adapter stored the figures as per 1, so USD/JPY came out
# near 1.6 and USD/XOF near 0.12. The same feed casts figures with a thousands separator to their leading digit, so the
# krone's 1,050.55 arrived as 1 on 461 days. The adapter now divides by the unit and skips the truncated figures; this
# repairs what is stored, since insert-only backfill never rewrites a row.
#
# Both the units and the truncation were confirmed against other providers on the same dates: the implied USD cross sits
# at about 100 times (JPY since 2007, the krones since 2019) and 5000 times (XOF since 2005) their rates, and the
# source's own PDF labels the units. A whole number under 100 in a series quoted in the hundreds is a figure the source
# never published, so the row goes; a mistyped figure with decimals (NOK 0.05 on 2025-10-15) stays.
#
# The dataset's rollups are rebuilt, its coverage recomputed and the touched dates rescreened for spikes. The blend
# tables are left as they are: run `rake blend:rebuild` after deploy, which rebuilds in place and keeps them serving.
Sequel.migration do
  units = { "JPY" => 100, "DKK" => 100, "NOK" => 100, "SEK" => 100, "XOF" => 5000 }
  truncated = ["DKK", "NOK", "SEK"]

  up do
    rates = from(:rates).where(dataset_key: "CBG")

    transaction do
      touched = rates.where(base: units.keys)
      next if touched.empty?

      dates = touched.distinct.select_map(:date)
      rates.where(base: truncated).where(Sequel[:mid] < 100).where(mid: Sequel.cast(:mid, Integer)).delete
      units.each do |code, unit|
        rates.where(base: code).update(mid: RatePrecision.sql(Sequel[:mid] / unit.to_f))
      end

      { weekly_rates: Bucket.week, monthly_rates: Bucket.month }.each do |table, bucket|
        from(table).where(dataset_key: "CBG").delete
        from(table).insert(RateRollup::COLUMNS, RateRollup.source(rates, bucket))
      end
      CurrencySummary.refresh(self, units.keys, dataset: "CBG")
      RateSpike.refresh("CBG", dates)
    end
  end

  down do
    # Irreversible: the adapter now emits per-unit values and skips the truncated figures.
  end
end
