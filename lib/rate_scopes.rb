# frozen_string_literal: true

require "bucket"
require "currency_patches"
require "defunct_currency"
require "money/currency"

# Shared dataset scopes for rate tables (rates, weekly_rates, monthly_rates). Parameterized by date column name and
# table name.
module RateScopes
  class << self
    def included(mod)
      mod.dataset_module(ScopeMethods)
    end

    def named_currencies(dataset)
      codes = Money::Currency.table.keys.map { |code| code.to_s.upcase }
      dataset.where(base: codes, quote: codes)
    end

    def current_currencies(dataset, date_column = :date, precision: nil)
      dataset.exclude(expired_currency_condition(date_column, precision:))
    end

    def expired_currency_condition(date_column = :date, precision: nil)
      conditions = DefunctCurrency.all.map do |entry|
        expired = if precision
                    Sequel[date_column] > Bucket.expression(precision, (entry.terminal_date - 1).to_s)
                  else
                    Sequel[date_column] >= entry.terminal_date.to_s
                  end
        Sequel.&(expired, Sequel.|({ base: entry.iso_code }, { quote: entry.iso_code }))
      end
      conditions.empty? ? false : Sequel.|(*conditions)
    end

    # Matches a daily observation RateSpike screens out of blends. The flags' columns are renamed so the condition names
    # no table and holds when a caller re-aliases rates, as RateCoverage does. Nil until migration 045 creates the
    # table, since older migrations blend through these scopes too.
    def spiked(db)
      return unless db.tables.include?(:rate_spikes)

      columns = [:dataset_key, :date, :base, :quote]
      flags = db[:rate_spikes].select(*columns.map { |column| Sequel.as(column, :"spike_#{column}") })
      db.from(flags).where(columns.to_h { |column| [:"spike_#{column}", column] }).exists
    end

    # Recompute a pair's average from its eligible daily observations only when an expired or spiked one contaminates
    # it. Keep stored precision for every unaffected pair, including boundary buckets whose daily history is incomplete
    # or absent. A rollup averages its whole pool (RateRollup), so its observations and spikes come from every dataset
    # in that pool, not only the one it is stored under.
    def eligible_rollups(dataset, precision)
      require "dataset"
      table = dataset.model.table_name
      db = dataset.db
      bucket = Bucket.expression(precision)
      same_pair = Sequel.&(
        Dataset.pooled(:dataset_key, Sequel[table][:dataset_key]),
        { base: Sequel[table][:base], quote: Sequel[table][:quote] },
      )
      observations = db[:rates].where(same_pair).where(Bucket.span(precision, Sequel[table][:bucket_date]))
        .where(bucket => Sequel[table][:bucket_date])
      expired = expired_currency_condition
      eligible = observations.exclude(expired)
      contaminations = []

      boundaries = DefunctCurrency.all.map do |entry|
        last_bucket = Bucket.expression(precision, (entry.terminal_date - 1).to_s)
        Sequel.&(
          { bucket_date: last_bucket },
          { last_bucket => Bucket.expression(precision, entry.terminal_date.to_s) },
          Sequel.|({ base: entry.iso_code }, { quote: entry.iso_code }),
        )
      end
      contaminations << Sequel.&(Sequel.|(*boundaries), observations.where(expired).exists) unless boundaries.empty?

      if (spiked = spiked(db))
        contaminations << db[:rate_spikes].where(same_pair).where(bucket => Sequel[table][:bucket_date]).exists
        eligible = eligible.exclude(spiked)
      end
      return dataset if contaminations.empty?

      contaminated = Sequel.|(*contaminations)
      value = Sequel.case({ contaminated => eligible.select(Sequel.function(:avg, :rate)) }, :rate).as(:rate)
      dataset.where(Sequel.|(Sequel.~(contaminated), eligible.exists))
        .select(:bucket_date, :dataset_key, :base, :quote, value).from_self(alias: table)
    end
  end

  module ScopeMethods
    def ecb
      where(dataset_key: "ECB")
    end

    def blendable
      require "dataset"
      return build_blendable unless model.table_name == :rates && equal?(model.dataset)

      # Sequel owns this cache per dataset. Keep just the current scope, never its results. SQLite changes the schema
      # version when migrations add or remove rate_spikes, and Money can register codes in place.
      schema = db.fetch("PRAGMA schema_version").single_value
      inputs = [Dataset.cache, DefunctCurrency.all, Money::Currency.table.keys, schema]
      previous, scope = cache_get(:blendable)
      return scope if previous == inputs

      scope = build_blendable
      # Chaining a date filter would otherwise render the entire eligibility predicate again on every request.
      scope = scope.unfiltered.where(Sequel.lit(scope.literal(scope.opts[:where])))
      cache_set(:blendable, [inputs, scope])
      scope
    end

    # Adds each row's Dataset#label as `provider`, the key blends group contributors by and responses report.
    def labelled
      require "dataset"
      select_all(model.table_name).select_append(Dataset.label_expression.as(:provider))
    end

    def between(interval)
      col = model.date_column
      return where(false) if interval.begin > Date.today

      nearest = Sequel.function(
        :coalesce,
        select(col).where(Sequel[col] <= interval.begin).order(Sequel.desc(col)).limit(1),
        interval.begin,
      )
      where(Sequel[col] >= nearest)
        .where(Sequel[col] <= interval.end)
        .order(col, :quote)
    end

    def only(*currencies)
      pivot_currency = Sequel[:datasets][:pivot_currency]
      join(:datasets, key: :dataset_key)
        .where(Sequel.|({ base: pivot_currency, quote: currencies }, { quote: pivot_currency, base: currencies }))
        .select_all(model.table_name)
    end

    private

    def build_blendable
      scope = RateScopes.named_currencies(self)
      keys = Dataset.non_blending_keys
      scope = scope.exclude(dataset_key: keys) unless keys.empty?
      precision = { weekly_rates: :week, monthly_rates: :month }[model.table_name]
      scope = RateScopes.current_currencies(scope, model.date_column, precision:)
      return RateScopes.eligible_rollups(scope, precision).labelled if precision

      spiked = RateScopes.spiked(db)
      (spiked ? scope.exclude(spiked) : scope).labelled
    end
  end
end
