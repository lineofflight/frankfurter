# frozen_string_literal: true

require "digest"
require "rate_coverage"

require "roda"
require "blended_rate"
require "blended_weekly_rate"
require "blended_monthly_rate"
require "heavy_slots"
require "rate"
require "request_timeout"
require "weekly_rate"
require "monthly_rate"
require "roundable"
require "blender"
require "carry_forward"
require "dataset"
require "money/currency"
require "peg"
require "peg_anchor"

module Versions
  class V2 < Roda
    class RateQuery
      include Roundable
      include RateCoverage

      class ValidationError < StandardError; end

      ALLOWED_EXPANSIONS = ["providers"].freeze
      ALLOWED_PARAMS = ["base", "quotes", "providers", "date", "from", "to", "group", "expand"].freeze
      CHUNK_MONTHS = { "week" => 21, "month" => 84 }.freeze
      DEFAULT_CHUNK_MONTHS = 3
      LATEST_FUTURE_DAYS = 1
      # Residual cap for daily-range shapes the materialized blend cannot serve (providers= reads raw rows,
      # expand=providers needs contributor metadata, and plain ranges fall back to live compute until the table is
      # ready): those recompute the blend per date, and past 5 years unfiltered the compute outlives the request timeout
      # and Cloudflare's origin ceiling.
      MAX_DAILY_RANGE_YEARS = 5
      MAX_DAILY_RANGE_QUOTES = 5
      MAX_DAILY_RANGE_PROVIDERS = 5
      PIVOT = "USD"
      HEAVY_SLOTS = HeavySlots.new

      class << self
        # One counter per process so every request a Puma worker serves draws on the same cap; tests swap in a smaller
        # one.
        def heavy_slots = HEAVY_SLOTS

        # Arrays, hashes, broken UTF-8 and null bytes would otherwise blow up further down as a 500. A param without a
        # value (?base) counts as absent.
        def validate_param!(key, value)
          return if value.nil? || (value.is_a?(String) && value.valid_encoding? && !value.include?("\0"))

          raise ValidationError, "invalid parameter: #{key}"
        end
      end

      # Parity harness only: forces the live compute path so the materialized table can be compared against it byte for
      # byte.
      attr_writer :force_live
      attr_reader :rollup_coverage

      def initialize(params, timeout = RequestTimeout::DEFAULT_SECONDS)
        @rollup_coverage = { materialized: 0, fallback: 0, empty: 0 }
        @params = params
        @timeout = timeout
        @deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        validate!
      end

      def to_a
        @to_a ||= [].tap { |a| each { |r| a << r } }
      end

      def each(&block)
        return to_enum(:each) unless block

        if date_scope.is_a?(Range)
          if rollup?
            each_rollup_range(&block)
          elsif blended_table?
            each_blended_range(&block)
          else
            each_daily_range(&block)
          end
        else
          each_snapshot(date_scope, stored: blended_table?, &block)
        end
      end

      def range?
        date_scope.is_a?(Range)
      end

      # True when the date scope anchors on the service clock (latest or open-ended range), so the response changes at
      # UTC midnight even if no new data arrives.
      def date_relative?
        !date && !(start_date && end_date)
      end

      def cache_key
        parts = [max_date, expand]
        # Salt weekly range ETags after moving Bucket.week to ISO Mondays so pre-change If-None-Match validators miss.
        parts << "iso-week" if rollup? && group == "week"
        Digest::MD5.hexdigest(parts.join("|"))
      end

      def expand_providers?
        expand&.include?("providers") || false
      end

      # Names CSV downloads after the query so repeat exports don't pile up as rates (1).csv. Stripped to a safe set
      # because providers= is not checked against known keys and lands in a response header.
      def csv_filename
        parts = []
        parts << labels.first if single_provider?
        parts << (quotes&.uniq&.size == 1 ? "#{base}-#{quotes.first}" : "#{base}-rates")
        parts << (range? ? "#{date_scope.begin}_#{date_scope.end}" : date&.to_s || "latest")
        parts << "#{group}ly" if rollup?
        "#{parts.join("_")}.csv".delete("^A-Za-z0-9._-")
      end

      # Returns the heavy slot this query holds, if any. Idempotent on purpose: each_daily_range's ensure returns it
      # after a drained or failed enumeration, and the route's stream callback returns it when a client disconnects
      # mid-stream and strands the enumerator fiber, whose ensure never runs.
      def release_slot
        slots = @heavy_slot
        @heavy_slot = nil
        slots&.release
      end

      # Provider queries rebase through the selection's own rates, so a base none of it quotes can only come back empty.
      # The rate routes say so instead and name the base it can reach; coverage keeps answering with no dates. Unknown
      # keys select nothing, as they always have.
      def validate_base_quoted!
        datasets = dataset_keys&.filter_map { |key| Dataset[key] }
        return if datasets.nil? || datasets.empty?

        rates = Rate.where(dataset_key: datasets.map(&:key))
        return if rates.where(quote: base).any? || rates.where(base:).any?

        selection = providers.size == 1 ? "#{providers.first} doesn't" : "none of #{providers.join(",")}"
        pivots = datasets.filter_map(&:pivot_currency).uniq.map { |pivot| "base=#{pivot}" }
        message = "#{selection} quote #{base}"
        message += "; try #{pivots.join(" or ")}" if pivots.any?
        raise ValidationError, message
      end

      private

      def acquire_slot!
        slots = self.class.heavy_slots
        unless slots.try_acquire
          raise HeavySlots::Busy,
                "too many range computes in progress; retry after #{HeavySlots::RETRY_AFTER_SECONDS}s"
        end

        @heavy_slot = slots
      end

      def max_date
        # A disconnected publication can leave only carried-forward rows, so even a ready blend can omit its date.
        window = date_scope
        window = (window - lookback)..window unless window.is_a?(Range)
        return raw_dataset.where(date: window).max(:date) if providers

        Rate.last_blendable_date(window)
      end

      def each_rollup_range(&)
        each_chunk(date_scope) do |chunk_range|
          unless @force_live || providers || expand_providers?
            stored = blended_rollup_model.read(chunk_range, quotes: stored_quotes)
            if stored
              @rollup_coverage[stored.empty? ? :empty : :materialized] += 1
              stored.group_by { |row| row[:date] }.each_value do |rows|
                blended = base == PIVOT ? rows : derive(rows, target: base)
                emit_records(blended, rows, &)
              end
              next
            end
          end

          @rollup_coverage[:fallback] += 1
          ds = range_dataset
          date_col = ds.model.date_column

          rows = ds.between(chunk_range).all
          normalize_dates!(rows, date_col) if date_col != :date
          rows.group_by { |r| r[:date] }.sort_by(&:first).each do |_, group_rows|
            emit_blended(group_rows, &)
          end
        end
      end

      # Plain shapes of every kind are served from the materialized blend: providers= needs raw rows and
      # expand=providers needs contributor metadata the table does not store, so both stay live. Falls back to the live
      # path until the table covers full history, so a deploy before blend:rebuild (or an incremental refresh landing
      # first) stays correct.
      def blended_table?
        !@force_live && !providers && !expand_providers? && BlendedRate.ready?
      end

      # A carried quote can first become visible when the base arrives days later. Keep the whole snapshot for that
      # case, but deduplicate before deriving, rounding or sorting. Only dates in the lookback can recur next chunk.
      def each_blended_range(&)
        seen = Hash.new { |hash, date| hash[date] = Set.new }
        each_chunk(date_scope) do |chunk_range|
          lookback_start = chunk_range.begin - CarryForward::LOOKBACK_DAYS
          seen.delete_if { |date, _| date < lookback_start }
          rows = daily_rows(lookback_start..chunk_range.end, stored: true)
          CarryForward.each_blended_snapshot(rows, from: chunk_range.begin) do |snapshot|
            emit_stored_range(snapshot, seen, &)
          end
        end

        # A rebuild that started mid-request deleted the table under our chunked reads. Failing the response keeps the
        # truncation out of caches; a retry lands on the capped live fallback.
        raise "materialized blend rebuilt mid-request" unless BlendedRate.ready?
      end

      def emit_stored_range(snapshot, seen)
        target = base
        selected = quotes
        bridge = snapshot[target] unless target == PIVOT
        return unless target == PIVOT || bridge

        batches = Hash.new { |hash, date| hash[date] = {} }
        newest = nil
        snapshot.each_value do |row|
          date = row[:date]
          inverse = row.equal?(bridge)
          # As in derive, an explicit pivot quote precedes the synthetic inverse on the same date.
          next if inverse && snapshot.dig(PIVOT, :date) == date

          quote = inverse ? PIVOT : row[:quote]
          next if selected && !selected.include?(quote)

          newest = date if !newest || date > newest
          next unless seen[date].add?(quote)

          rate = inverse ? 1.0 : row[:rate]
          rate /= bridge[:rate] if bridge
          batches[date][quote] = round(rate)
        end

        # Even a duplicate anchors the identity. Only fall back to hidden quotes when the filter hides every row.
        explicit_identity = target == PIVOT && snapshot.key?(PIVOT)
        if !explicit_identity && (!selected || selected.include?(target))
          newest ||= snapshot.values.map { |row| row[:date] }.max
          batches[newest][target] = 1.0 if seen[newest].add?(target)
        end

        batches.sort.each do |date, rates|
          text = date.to_s
          rates.keys.sort.each do |quote|
            yield({ date: text, base: target, quote:, rate: rates[quote] })
          end
        end
      end

      # Latest and single-date mirror each_blended_range with a single anchor: the newest stored row per quote within
      # the carry-forward lookback is the canonical anchor-date value, so a dated row means the same thing here as in a
      # range instead of re-decaying against the asking day (#573). Derive, the quotes filter, the identity row, and
      # rounding still happen in emit.
      def each_snapshot(date, stored:, &)
        window = (date - lookback)..date
        rows = daily_rows(window, stored:)
        snapshot = CarryForward.apply(rows, date:, lookback:)
        if stored
          blended = base == PIVOT ? snapshot : derive(snapshot, target: base)
          emit_records(blended, snapshot, &)
        else
          emit_blended(snapshot, &)
        end

        # See each_blended_range: a rebuild that started mid-request wiped the table under our read.
        raise "materialized blend rebuilt mid-request" if stored && !BlendedRate.ready?
      end

      # SQLite stores ISO dates. Read them as text to avoid having Sequel parse the same date for every quote and
      # provider. The cache lives only for this snapshot or range chunk.
      def daily_rows(window, stored:)
        if stored
          source = BlendedRate.dataset
          source = source.where(quote: stored_quotes) if stored_quotes
          columns = []
        else
          source = raw_dataset
          columns = [:base, Dataset.label_expression.as(:provider)]
        end

        dates = {}
        date = Sequel.cast(:date, String).as(:date)
        source.where(date: window).select(date, :quote, :rate, *columns).naked.all do |row|
          row[:base] = PIVOT if stored
          text = row[:date]
          row[:date] = dates[text] ||= Sequel.string_to_date(text)
        end
      end

      # The stored quotes a filtered request can show: the ones it names and the base derive divides them by. A stored
      # row is one quote's finished blend, so leaving the others unread changes no value and saves loading every
      # currency to drop most of them in emit_records; the raw fetch is different, see apply_filters. Rows reach the
      # response on the same anchors either way, since a quote and the base only change on their own dates. Nil reads
      # everything: no filter, or one that names the base, whose identity row can take its date from a row the filter
      # hides.
      def stored_quotes
        return if quotes.nil? || quotes.include?(base)

        quotes | [base]
      end

      # When the range start is silent, anchor CF on it as well so the response surfaces the most recent prior data —
      # same blend ?date=chunk_range.begin would produce (mirrors Rate.between's snap-back, #71). Dedupe on (quote,
      # observation_date) so a pair whose contributor set hasn't changed doesn't reappear.
      #
      # This is the heavy path: the shapes validate_range_cost! bounds (providers=, expand=providers, and the not-ready
      # fallback) recompute the blend per date, so it draws on the process-wide slot cap and releases the slot however
      # the enumeration ends (#650). Table-served ranges, rollups, latest and single dates never come through here.
      def each_daily_range
        acquire_slot!
        seen = Set.new
        each_chunk(date_scope) do |chunk_range|
          lookback_start = chunk_range.begin - lookback
          rows = daily_rows(lookback_start..chunk_range.end, stored: false)
          all_dates = rows.map { |r| r[:date] }.uniq
          anchors = all_dates.select { |d| chunk_range.cover?(d) }.sort
          anchors.unshift(chunk_range.begin) unless all_dates.include?(chunk_range.begin)
          CarryForward.each_snapshot(rows, dates: anchors, lookback:) do |_anchor, contributors|
            next if contributors.empty?

            emit_blended(contributors) do |record|
              yield record if seen.add?([record[:quote], record[:date]])
            end
          end
        end
      ensure
        release_slot
      end

      def rollup?
        range? && ["week", "month"].include?(group)
      end

      def blended_rollup_model
        group == "week" ? BlendedWeeklyRate : BlendedMonthlyRate
      end

      def rollup_model
        case group
        when "week" then WeeklyRate
        when "month" then MonthlyRate
        end
      end

      # quotes= is a post-blend row filter (applied in emit_records), never a filter on the raw fetch: narrowing that
      # changed blended values whenever a contributor row failed the seeded-pivot test (LB's post-euro rows, BCBO's
      # USD-quoted metals), so a filtered request disagreed with an unfiltered one about the same pair. The blend is
      # computed from the full row set everywhere (#570). Stored blends are already computed, so reads of those do
      # narrow (stored_quotes).
      def apply_filters(dataset)
        return dataset.blendable unless providers

        selected = dataset.where(dataset_key: dataset_keys).labelled
        single_provider? ? selected : RateScopes.named_currencies(selected)
      end

      # Carry-forward window: the named datasets' own, else the blend's (#646).
      def lookback
        return CarryForward::LOOKBACK_DAYS unless providers

        dataset_keys.filter_map { |k| Dataset[k]&.lookback_days }.max || CarryForward::LOOKBACK_DAYS
      end

      def raw_dataset
        apply_filters(Rate.dataset)
      end

      def range_dataset
        return apply_filters(Rate.dataset) unless rollup?
        return apply_filters(rollup_model.dataset) unless partial_pool?

        # A stored rollup averages its whole pool (RateRollup), so a dataset selected without the rest of its pool has
        # no rollup of its own. Average its daily rows per bucket instead, in the rollup table's shape.
        bucket = Bucket.expression(group)
        daily = Rate.dataset.where(dataset_key: dataset_keys)
          .select(bucket.as(:bucket_date), :dataset_key, :base, :quote, Sequel.function(:avg, :rate).as(:rate))
          .group(bucket, :dataset_key, :base, :quote)
        apply_filters(rollup_model.dataset.from(daily.as(rollup_model.table_name)))
      end

      def base
        @params[:base]&.upcase || "EUR"
      end

      def base_peg
        return @base_peg if defined?(@base_peg)

        @base_peg = Peg.find(base)
      end

      def quotes
        @params[:quotes]&.upcase&.split(",")
      end

      def providers
        @params[:providers]&.upcase&.split(",")
      end

      # The datasets providers= selects: a provider key stands for its default datasets.
      def dataset_keys
        return @dataset_keys if defined?(@dataset_keys)

        @dataset_keys = providers && Dataset.resolve(providers)
      end

      # The keys the selected rows report. One label is one provider's own view, however many datasets it spans.
      def labels
        return @labels if defined?(@labels)

        @labels = dataset_keys&.map { |key| Dataset.label(key) }&.uniq
      end

      def single_provider?
        labels&.size == 1
      end

      # Whether providers= names a dataset without the rest of its pool (NBP.A without NBP.B).
      def partial_pool?
        return false unless providers

        dataset_keys.any? { |key| !(Dataset.pool(key) - dataset_keys).empty? }
      end

      def group
        @params[:group]&.downcase
      end

      def expand
        @params[:expand]&.downcase&.split(",")
      end

      def date
        parse_date(@params[:date])
      end

      def start_date
        parse_date(@params[:from])
      end

      def end_date
        parse_date(@params[:to])
      end

      def parse_date(value)
        return unless value
        return unless /\A\d{4}-\d{2}-\d{2}\z/.match?(value)

        Date.iso8601(value)
      rescue Date::Error
        nil
      end

      def validate!
        validate_params!
        validate_dates!
        validate_conflicting_params!
        validate_group!
        validate_expand!
        validate_currencies!
        validate_range_cost!
      end

      def validate_params!
        unknown = @params.keys.map(&:to_s) - ALLOWED_PARAMS
        if unknown.any?
          message = "unknown parameter: #{unknown.join(", ")}"
          message += ". For CSV, add .csv to the path (/v2/rates.csv)" if unknown.include?("format")
          raise ValidationError, message
        end

        @params.each { |key, value| self.class.validate_param!(key, value) }
      end

      def validate_dates!
        raise ValidationError, "invalid date" if [:date, :from, :to].any? do |key|
          @params[key] && !parse_date(@params[key])
        end
      end

      def validate_conflicting_params!
        raise ValidationError, "conflicting params" if date && (start_date || end_date)
      end

      def validate_group!
        raise ValidationError, "invalid group" if group && !["week", "month"].include?(group)
      end

      def validate_expand!
        return unless expand

        unknown = expand - ALLOWED_EXPANSIONS
        raise ValidationError, "invalid expand: #{unknown.join(",")}" if unknown.any?
      end

      def validate_currencies!
        invalid = []
        invalid << base if @params[:base] && !available_currency?(base)
        invalid.concat(quotes.reject { |q| available_currency?(q) }) if quotes
        raise ValidationError, "invalid currency: #{invalid.join(",")}" if invalid.any?
      end

      def available_currency?(code)
        return true if Money::Currency.find(code)
        return false unless single_provider?

        Rate.where(dataset_key: dataset_keys).where(Sequel.|({ base: code }, { quote: code })).any?
      end

      def validate_range_cost!
        return unless range? && !rollup?
        return if !providers && !expand_providers? && BlendedRate.ready?

        # One provider is a fetch plus a one-contributor blend per date, not a cross-provider recompute: measured in
        # prod at 7s for five years of the largest provider (BDI, 173 quotes), so full history stays inside the request
        # deadline (#644).
        return if single_provider?

        # A SHORT provider list bounds the fetch, so a small quotes list on top stays cheap; naming every provider
        # reproduces the unbounded workload, hence the provider-count bound. Nothing else bounds work anymore: quotes=
        # filters rows only, after blending, so neither a provider-unbounded expand=providers range nor a plain range on
        # the not-ready live fallback gets a quotes exemption.
        if providers && quotes &&
           labels.size <= MAX_DAILY_RANGE_PROVIDERS &&
           quotes.uniq.size <= MAX_DAILY_RANGE_QUOTES
          return
        end
        # Cost follows computable days, so a `to` in the future counts only up to today.
        return if [date_scope.end, Date.today].min <= (date_scope.begin >> (MAX_DAILY_RANGE_YEARS * 12))

        raise ValidationError, "date range exceeds #{MAX_DAILY_RANGE_YEARS} years at daily granularity; " \
                               "filter with quotes= (#{MAX_DAILY_RANGE_QUOTES} currencies or fewer), " \
                               "aggregate with group=week or group=month, or split the range into shorter requests"
      end

      def date_scope
        if date
          date
        elsif start_date
          start_date..(end_date || Date.today)
        else
          Date.today + LATEST_FUTURE_DAYS
        end
      end

      # Every batch blends via the pivot frame: emit_blended used to pick a frame per batch (fast path when every
      # contributor row already carried the requested base), and a different frame is not just different floats, since
      # consensus and weighting see differently shaped numbers. Ranges canonicalized on the pivot with the
      # materialization (#570); latest and single-date followed when they moved to the table (#573), so the live
      # fallback matches it here.
      def emit_blended(rows, &)
        emit_records(pivot_path_blend(rows), rows, &)
      end

      def emit_records(blended, rows, &)
        return if blended.empty?

        # Echo a single provider's own published digits, but only for native daily rows. Rollup buckets are
        # time-averages, so their extra precision is synthetic and stays rounded.
        passthrough_active = providers && providers.size == 1 && !rollup?
        lookup = rows.to_h { |row| [[row[:base], row[:quote]], row[:rate]] } if passthrough_active
        selected = quotes
        expanded = expand_providers?

        records = blended.filter_map do |r|
          next if selected && !selected.include?(r[:quote])

          stored_rate = lookup && lookup[[r[:base], r[:quote]]]
          rate = stored_rate || round(r[:rate])

          record = { date: r[:date].to_s, base: r[:base], quote: r[:quote], rate: }
          if expanded && r[:providers]
            record[:providers] = r[:providers].map do |p|
              p_rate = if passthrough_active && p[:key] == labels.first && stored_rate
                         stored_rate
                       else
                         round(p[:rate])
                       end
              entry = { key: p[:key], date: p[:date].to_s, rate: p_rate }
              entry[:excluded] = true if p[:excluded]
              entry
            end
          end
          record
        end

        # Synthesize the base's identity rate (#538), subject to the quotes filter like any other row. Anchored to the
        # newest visible record so its date never leaks a hidden pivot row the quotes filter dropped; when the filter
        # leaves no other rows, fall back to the blend's reference date.
        if (!selected || selected.include?(base)) && records.none? { |r| r[:quote] == base }
          ref = records.map { |r| r[:date] }.max || blended.map { |r| r[:date] }.max.to_s
          records << { date: ref, base: base, quote: base, rate: 1.0 }
        end

        # Range responses stream chunks in date order, so sort within each chunk by date then quote. The
        # latest/single-date snapshot is one batch where carry-forward mixes observation dates, so sort by quote alone
        # to keep it alphabetical (#360 regressed this by always sorting on date first).
        if range?
          records.sort_by! { |r| [r[:date], r[:quote]] }
        else
          records.sort_by! { |r| r[:quote] }
        end
        records.each(&)
      end

      def provider_peg_base?
        providers && labels.size > 1 && base_peg
      end

      def pivot_path_blend(rows)
        # One provider is that provider's own view, pegged base or not: its cross is the answer the caller asked for.
        return single_provider_blend(rows) if single_provider?
        # Restricting the source set to several providers bypasses the peg layer entirely, so a pegged request base has
        # no anchor to rebase through; mirror the fast path's refusal instead of answering from whatever the named
        # providers happen to publish.
        return [] if provider_peg_base?

        blended = Blender.new(rows, base: PIVOT).blend
        blended = PegAnchor.apply(blended, base: PIVOT) unless providers
        return [] if blended.empty?
        return blended if base == PIVOT

        derive(blended, target: base)
      end

      # One provider has nothing to blend against, so its rows skip the pivot frame: the request base is reached by one
      # hop through the provider's own base rather than a round trip through USD. That keeps rows the provider never
      # bridged to USD, and derives each pair from two rows instead of four (#645). The contributor entry mirrors the
      # row so expand=providers keeps its shape.
      def single_provider_blend(rows)
        # Rollup chunks arrive as model instances; the daily paths as naked hashes. BaseConversion wants hashes.
        rows = rows.map { |r| r.is_a?(Sequel::Model) ? r.values : r }
        converted = BaseConversion.new(rows, base:).convert
        # A provider mid-transition between pivot currencies (LB around Lithuania's euro adoption) reaches one quote
        # through two bridges dated differently: the carried-forward old-base row and the new-base row. One record per
        # pair, and the newer observation wins, as everywhere else carry-forward applies.
        converted.group_by { |r| r[:quote] }.map { |_, group| group.max_by { |r| r[:date] } }.map do |r|
          r.except(:provider).merge(providers: [{ key: r[:provider], date: r[:date], rate: r[:rate] }])
        end
      end

      def normalize_dates!(rows, date_col)
        rows.each { |r| r.values[:date] = r.values.delete(date_col) }
      end

      # Enforces the request deadline where the compute actually happens: Puma pulls streamed chunks into its own buffer
      # as fast as the app yields, so the middleware's between-chunk check cannot bound a doomed or abandoned range
      # compute. Checking here stops it at the deadline server-side (#569).
      def each_chunk(range)
        months = CHUNK_MONTHS.fetch(group, DEFAULT_CHUNK_MONTHS)
        cursor = range.begin
        while cursor <= range.end
          check_deadline!
          chunk_end = [(cursor >> months) - 1, range.end].min
          yield cursor..chunk_end
          cursor = chunk_end + 1
        end
      end

      def check_deadline!
        return if Process.clock_gettime(Process::CLOCK_MONOTONIC) < @deadline

        raise RequestTimeout::Error, "request exceeded #{@timeout}s timeout"
      end

      # Given rows blended in PIVOT (one per :quote), return rows rebased to `target` by division. Appends a `target ->
      # PIVOT` row. Rows whose quote is `target` are dropped (no base->base row). Returns [] if `target` is not present
      # in the input (no path to derive).
      def derive(rows, target:)
        return [] if rows.empty?

        pivot_to_target = rows.find { |r| r[:quote] == target }
        return [] unless pivot_to_target

        target_rate = pivot_to_target[:rate]
        derived = rows.filter_map do |r|
          next if r[:quote] == target

          rebase_row(r, base: target) { |x| x / target_rate }
        end

        derived << rebase_row(pivot_to_target, base: target, quote: pivot_to_target[:base]) { |x| 1.0 / x }
        derived
      end

      # Apply the same transform to a row's :rate and to each provider's :rate (when present). Other row fields can be
      # overridden via keyword args (e.g. base:, quote:). Used to rebase blended rows together with the per-provider
      # rates that produced them, so the providers list stays consistent with the row's base.
      def rebase_row(row, **overrides)
        new_row = row.merge(**overrides, rate: yield(row[:rate]))
        if row[:providers]
          new_row[:providers] = row[:providers].map { |p| p.merge(rate: yield(p[:rate])) }
        end
        new_row
      end
    end
  end
end
