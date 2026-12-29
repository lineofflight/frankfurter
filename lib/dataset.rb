# frozen_string_literal: true

require "db"
require "fugit"
require "holidays"
require "rate"

# A named rate series an institution publishes, with its own frequency, schedule and metadata. Rates, rollups, spikes,
# coverage and exclusions belong to a dataset, keyed like its provider when the provider publishes one series (`ECB`)
# and suffixed when it publishes several (`NBP.A`, `NBP.B`).
#
# A provider's default datasets are what its bare key selects. Rows from a default dataset report the provider key and
# rows from any other dataset report the dataset key, so a reported key always selects the row it labels.
class Dataset < Sequel::Model(:datasets)
  plugin :static_cache

  many_to_one :provider, key: :provider_key

  # Carry-forward window per observation frequency and publish cadence (#646). A daily value goes stale in two weeks; a
  # fortnightly, monthly or quarterly value stands for its whole period plus the lag before the next one lands.
  LOOKBACK_DAYS = { "daily" => 14, "weekly" => 14, "fortnightly" => 28, "monthly" => 45, "quarterly" => 120 }.freeze

  # Countries whose sources don't follow the national calendar in the holidays gem, checked against the dates they
  # published. Nil where a source publishes on holidays or the gem has the wrong ones.
  HOLIDAY_REGIONS = {
    "BY" => nil,
    "CH" => nil,
    "CR" => nil,
    "EU" => :ecbtarget,
    "GB" => :gb_eng,
    "IL" => nil,
    "IS" => :ecbtarget, # The gem's :is counts folk days such as Bolludagur
    "IT" => :ecbtarget,
    "KZ" => nil,
    "LT" => :ecbtarget,
    "UA" => nil,
    "US" => :federalreserve,
  }.freeze

  @crons = {}
  @crons_lock = Mutex.new

  class << self
    # The parsed schedule. Parsing costs a millisecond and a provider listing needs every dataset's, so each schedule is
    # parsed once per process. A parsed cron keeps no state between calls, which freezing it enforces, so threads can
    # share it.
    def cron(schedule)
      @crons_lock.synchronize { @crons[schedule] ||= Fugit::Cron.parse(schedule).freeze }
    end

    # Keys of datasets whose values stand for longer than a day. Their rows never enter the blend or the currency
    # catalogue: a value that stands for a month or a quarter is observed once and served for the whole period, so on
    # most days it is weeks stale, and the recency decay, which counts from the row date, cannot see that.
    def non_blending_keys
      all.reject(&:blends?).map(&:key)
    end

    # Dataset keys for the provider or dataset keys a caller names. A provider key selects its default datasets. Unknown
    # keys pass through, so they select nothing, as they always have.
    def resolve(keys)
      require "provider"

      keys.flat_map do |key|
        provider = Provider[key]
        provider ? provider.default_datasets.map(&:key) : [key]
      end.uniq
    end

    def label(key)
      self[key]&.label || key
    end

    # Keys whose rows roll up together with the given dataset's (RateRollup): a provider's default datasets pool, and
    # any other dataset, or an unknown key, stands alone.
    def pool(key)
      keys = all.select { |dataset| dataset.label == label(key) }.map(&:key)
      keys.empty? ? [key] : keys
    end

    # SQL matching rows of `column` that pool with the dataset in `other`: the same dataset, or any dataset of a shared
    # pool `other` belongs to. Plain key equality, which indexes serve, wherever no pool is shared.
    def pooled(column, other)
      shared = all.group_by(&:label).values.select { |pool| pool.size > 1 }.map { |pool| pool.map(&:key) }
      Sequel.|({ column => other }, *shared.map { |keys| Sequel.&({ other => keys }, { column => keys }) })
    end

    # SQL for Dataset#label over a dataset_key column.
    def label_expression(column = :dataset_key)
      relabelled = all.reject { |dataset| dataset.label == dataset.key }.to_h { |dataset| [dataset.key, dataset.label] }
      return Sequel[column] if relabelled.empty?

      Sequel.case(relabelled, Sequel[column], Sequel[column])
    end
  end

  def label
    is_default ? provider_key : key
  end

  def frequency
    super || "daily"
  end

  # Whether the dataset's rows enter the blend. Seeds may say so; otherwise only daily observations blend.
  def blends?
    blends.nil? ? frequency == "daily" : blends
  end

  # The wider of the frequency and cadence windows. A provider that releases a month of daily fixings in arrears has
  # nothing newer than the last batch for weeks at a time, and the daily window alone would leave its latest query empty
  # for most of every month.
  def lookback_days
    [frequency, publish_cadence].compact.map { |period| LOOKBACK_DAYS.fetch(period) }.max
  end

  def end_date
    require "currency_coverage"
    require "currency_exclusion"

    [CurrencyCoverage, CurrencyExclusion].filter_map { |model| model.where(dataset_key: key).max(:end_date) }.max&.to_s
  end

  def last_synced
    # There seems to be no Sequel-level way to make the aggregate auto-cast.
    date = Rate.where(dataset_key: key).max(:date)
    Date.parse(date) if date
  end

  # Scheduled publishes missed since the last observation, in the unit of the publish cadence.
  def publishes_missed(reference_date: Date.today, last_date: end_date)
    return unless publish_schedule
    return unless last_date

    cron = self.class.cron(publish_schedule)
    last_date = Date.parse(last_date.to_s)

    case publish_cadence
    when "daily"
      count_fire_days(cron, last_date, reference_date)
    when "weekly"
      count_missed_buckets(cron, last_date, reference_date, :week)
    when "monthly"
      count_missed_buckets(cron, last_date, reference_date, :month)
    when "quarterly"
      count_missed_buckets(cron, last_date, reference_date, :quarter)
    else
      raise ArgumentError, "#{key}: unknown publish_cadence #{publish_cadence.inspect}"
    end
  end

  private

  def count_fire_days(cron, last_date, reference_date)
    from = last_date + 1
    to = reference_date - 1
    return 0 if from > to

    holidays = holidays_between(cron, from, to)
    (from..to).count { |date| !holidays.include?(date) && cron_fires_on?(cron, date) }
  end

  # A source that publishes seven days a week takes no holidays off either.
  def holidays_between(cron, from, to)
    region = holiday_region if cron.weekdays
    return [] unless region

    Holidays.between(from, to, region, :observed).to_set { |holiday| holiday[:date] }
  end

  def holiday_region
    country_code = provider&.country_code
    return unless country_code

    HOLIDAY_REGIONS.fetch(country_code) do
      region = country_code.downcase.to_sym
      region if Holidays.available_regions.include?(region)
    end
  end

  # Reads the date off the cron's day fields. Every cron has an hour and minute, so a matching day always fires.
  def cron_fires_on?(cron, date)
    return cron_search_finds?(cron, date) unless plain_day_fields?(cron)
    return false if cron.months&.none?(date.month)

    # As in crontab, a schedule that restricts both monthdays and weekdays fires when either matches.
    matches = [cron.monthdays&.include?(date.day), cron.weekdays&.include?([date.wday])].compact
    matches.empty? || matches.any?
  end

  # Whether the day fields are bare numbers in UTC. Fugit also takes a timezone, days counted from the end of the month,
  # nth weekdays and alternate weeks, and an `&` that requires both monthday and weekday.
  def plain_day_fields?(cron)
    !cron.timezone &&
      !cron.original.include?("&") &&
      (cron.monthdays.nil? || cron.monthdays.all?(&:positive?)) &&
      (cron.weekdays.nil? || cron.weekdays.all?(&:one?))
  end

  def cron_search_finds?(cron, date)
    start = Time.utc(date.year, date.month, date.day) - 1
    eod = Time.utc(date.year, date.month, date.day, 23, 59, 59).to_i
    cron.next_time(start).to_i <= eod
  end

  # Plain schedules fire before the end of their matching day. Weekdays recur within seven days, and a monthday through
  # the 28th guarantees a match this month or last. Leave other calendars and exact end-of-day fires to Fugit.
  def previous_fire_date(cron, date)
    if plain_day_fields?(cron) && !cron.months && cron.seconds == [0]
      if !cron.monthdays
        return date unless cron.weekdays

        return date - cron.weekdays.map { |day| (date.wday - day.first) % 7 }.min
      elsif !cron.weekdays && cron.monthdays.first <= 28
        day = cron.monthdays.rfind { |d| d <= date.day }
        return date - (date.day - day) if day

        last = date - date.day
        day = cron.monthdays.rfind { |d| d <= last.day }
        return last - (last.day - day)
      end
    end

    fire = cron.previous_time(Time.utc(date.year, date.month, date.day, 23, 59, 59))
    Date.new(fire.year, fire.month, fire.day) if fire
  end

  def count_missed_buckets(cron, last_date, reference_date, granularity)
    prev_fire_date = previous_fire_date(cron, reference_date)
    return 0 unless prev_fire_date

    expected_data_end = bucket_start(prev_fire_date, granularity) - 1
    expected_bucket = bucket_start(expected_data_end, granularity)
    our_bucket = bucket_start(last_date, granularity)
    return 0 if our_bucket >= expected_bucket

    count_buckets_between(our_bucket, expected_bucket, granularity)
  end

  def bucket_start(date, granularity)
    case granularity
    when :week  then date - (date.cwday - 1)
    when :month then Date.new(date.year, date.month, 1)
    when :quarter then Date.new(date.year, (((date.month - 1) / 3) * 3) + 1, 1)
    end
  end

  def count_buckets_between(from_bucket, to_bucket, granularity)
    return ((to_bucket - from_bucket) / 7).to_i if granularity == :week

    months = ((to_bucket.year - from_bucket.year) * 12) + to_bucket.month - from_bucket.month
    granularity == :quarter ? months / 3 : months
  end
end
