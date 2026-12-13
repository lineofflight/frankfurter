# frozen_string_literal: true

require_relative "helper"
require "open3"
require "tmpdir"

describe "CBG units migration" do
  def run_script(script)
    Dir.mktmpdir do |dir|
      output, status = Open3.capture2e(
        { "DATABASE_URL" => "sqlite://#{dir}/migration.sqlite3", "APP_ENV" => "test" },
        RbConfig.ruby, "-Ilib", "-r./boot", "-e", script,
      )

      _(status.success?).must_equal(true, output)
    end
  end

  it "rescales the five series, drops the truncated krone figures and rebuilds what derives from them" do
    run_script(<<~'RUBY')
      require "bucket"
      require "db"
      Sequel.extension(:migration)
      Sequel::Migrator.run(DB, "db/migrate", target: 54)
      DB[:rates].multi_insert([
        { dataset_key: "CBG", date: "2026-05-21", base: "USD", quote: "GMD", mid: 72.39 },
        { dataset_key: "CBG", date: "2026-05-21", base: "JPY", quote: "GMD", mid: 45.47 },
        { dataset_key: "CBG", date: "2026-05-21", base: "XOF", quote: "GMD", mid: 646.22 },
        { dataset_key: "CBG", date: "2026-05-20", base: "DKK", quote: "GMD", mid: 999.9 },
        { dataset_key: "CBG", date: "2026-05-21", base: "DKK", quote: "GMD", mid: 1 },
        { dataset_key: "CBG", date: "2026-05-22", base: "DKK", quote: "GMD", mid: 1 },
        { dataset_key: "CBG", date: "2026-05-21", base: "NOK", quote: "GMD", mid: 0.05 },
        { dataset_key: "ECB", date: "2026-05-21", base: "EUR", quote: "JPY", mid: 163.2 },
      ])
      { weekly_rates: Bucket.week, monthly_rates: Bucket.month }.each do |table, bucket|
        DB[table].insert(
          [:bucket_date, :dataset_key, :base, :quote, :rate],
          DB[:rates].select(bucket, :dataset_key, :base, :quote, Sequel.function(:avg, :rate))
            .group(bucket, :dataset_key, :base, :quote),
        )
      end
      DB[:currency_coverages].multi_insert([
        { dataset_key: "CBG", iso_code: "DKK", start_date: "2026-05-20", end_date: "2026-05-22" },
        { dataset_key: "CBG", iso_code: "JPY", start_date: "2026-05-21", end_date: "2026-05-21" },
      ])
      # The lone real krone figure among the truncated ones looked like a spike.
      DB[:rate_spikes].insert(dataset_key: "CBG", date: "2026-05-20", base: "DKK", quote: "GMD")
      DB[:blended_rates].insert(date: "2026-05-21", quote: "JPY", rate: 160.0)

      Sequel::Migrator.run(DB, "db/migrate")

      stored = DB[:rates].order(:dataset_key, :base, :date).select_map([:dataset_key, :date, :base, :mid])
        .map { |key, date, base, mid| [key, date.to_s, base, mid] }
      expected = [
        ["CBG", "2026-05-20", "DKK", 9.999],
        ["CBG", "2026-05-21", "JPY", 0.4547],
        ["CBG", "2026-05-21", "NOK", 0.0005],
        ["CBG", "2026-05-21", "USD", 72.39],
        ["CBG", "2026-05-21", "XOF", 0.129244],
        ["ECB", "2026-05-21", "EUR", 163.2],
      ]
      abort "wrong repaired rows: #{stored.inspect}" unless stored == expected

      weekly = DB[:weekly_rates].where(dataset_key: "CBG").order(:base).select_map([:base, :rate])
      expected = [["DKK", 9.999], ["JPY", 0.4547], ["NOK", 0.0005], ["USD", 72.39], ["XOF", 0.129244]]
      abort "stale weekly rollups: #{weekly.inspect}" unless weekly == expected
      monthly = DB[:monthly_rates].where(dataset_key: "CBG", base: "XOF").select_map(:rate)
      abort "stale monthly rollup: #{monthly.inspect}" unless monthly == [0.129244]
      abort "touched ECB rollups" unless DB[:weekly_rates].where(dataset_key: "ECB").select_map(:rate) == [163.2]

      coverage = DB[:currency_coverages].where(dataset_key: "CBG").order(:iso_code)
        .select_map([:iso_code, :start_date, :end_date]).map { |code, *dates| [code, *dates.map(&:to_s)] }
      expected = [
        ["DKK", "2026-05-20", "2026-05-20"],
        ["JPY", "2026-05-21", "2026-05-21"],
        ["NOK", "2026-05-21", "2026-05-21"],
        ["XOF", "2026-05-21", "2026-05-21"],
      ]
      abort "wrong coverage: #{coverage.inspect}" unless coverage == expected
      abort "kept a stale spike flag" unless DB[:rate_spikes].where(dataset_key: "CBG").empty?
      abort "touched the blends" unless DB[:blended_rates].select_map(:rate) == [160.0]
      DB.disconnect
    RUBY
  end

  it "leaves databases without CBG rows alone" do
    run_script(<<~RUBY)
      require "db"
      Sequel.extension(:migration)
      Sequel::Migrator.run(DB, "db/migrate", target: 54)
      DB[:rates].insert(dataset_key: "ECB", date: "2026-05-21", base: "EUR", quote: "JPY", mid: 163.2)
      before = DB[:rates].all

      Sequel::Migrator.run(DB, "db/migrate")

      abort "migration incomplete" unless DB[:schema_info].get(:version) >= 55
      abort "changed unaffected rows" unless DB[:rates].all == before
      DB.disconnect
    RUBY
  end
end
