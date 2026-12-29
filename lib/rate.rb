# frozen_string_literal: true

require "bucket"
require "db"
require "rate_scopes"

class Rate < Sequel::Model(:rates)
  include RateScopes

  class << self
    def date_column = :date

    def first_blendable_date
      cached_blend_date(:first) { |scope| scope.min(:date) }
    end

    # Bind the window to reuse the compiled eligibility check across dates. Drain the one-row result with :all since a
    # prepared :single_value leaves SQLite's read snapshot open, hiding later commits by the scheduler.
    def last_blendable_date(window)
      cached_blend_date(:last, window) do |scope|
        scope.where(date: :$from..:$to).order(Sequel.desc(:date)).select(:date).limit(1).naked
          .prepare(:all, :last_blendable_date).call(from: window.begin, to: window.end).dig(0, :date)
      end
    end

    private

    # Both ends of the date index can have thousands of non-blending rows. Remember just the first date and the last
    # requested window per connection. SQLite's data_version tracks commits on other connections, total_changes our own
    # writes. Never cache uncommitted results, which a rollback could leave behind with the same counters.
    def cached_blend_date(key, window = nil)
      db.synchronize do |connection|
        scope = blendable
        return yield(scope) if connection.transaction_active?

        version = [connection.data_version, connection.total_changes]
        cache = connection.instance_variable_get(:@blend_dates) || connection.instance_variable_set(:@blend_dates, {})
        cached_scope, previous, range, date = cache[key]
        return date if scope.equal?(cached_scope) && version == previous && window == range

        date = yield(scope)
        cache[key] = [scope, version, window, date]
        date
      end
    end
  end

  dataset_module do
    def downsample(precision)
      sampler = Bucket.expression(precision)

      select(:base, :dataset_key, :quote)
        .select_append { avg(rate).as(rate) }
        .select_append(sampler.as(:date))
        .group(:base, :dataset_key, :quote, sampler)
        .order(:date)
    end
  end
end
