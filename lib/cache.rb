# frozen_string_literal: true

require "json"
require "net/http"

# Purges the CDN cache after data imports. Currently supports Cloudflare. No-ops outside production or when credentials
# are not configured, so local maintenance tasks never purge the live CDN even when a shell exports Cloudflare
# credentials.
class Cache
  DEBOUNCE_SECONDS = Integer(ENV.fetch("CACHE_PURGE_DEBOUNCE_SECONDS", 300))

  @mutex = Mutex.new
  @pending = [] # tags awaiting a purge
  @last_purge_at = nil

  class << self
    # Without tags, purges everything, as the manual and rebuild paths do.
    def purge(tags: nil)
      new.purge(tags:)
    end

    # Leading edge of the purge debounce (#568): with ~50 providers publishing daily, a purge per provider insert dumps
    # the cache many times a day, and a deploy's startup backfill fires a burst of purges within minutes. The first
    # insert of a quiet window purges its tags immediately; later inserts add theirs to a pending purge for
    # purge_pending to flush.
    def purge_debounced(*tags)
      fire = @mutex.synchronize do
        @pending |= tags
        take_pending! unless window_open?
      end
      attempt_purge(fire) if fire
    end

    # Trailing edge: flushes the coalesced tags once the window has expired, so the last insert of a backfill wave
    # always becomes visible. Driven externally (the scheduler's tick, or the end of a rake backfill with ignore_window
    # since the wave is over and the process is about to exit); safe to call at any cadence. A failed purge returns its
    # tags to pending, so a later call retries them.
    def purge_pending(ignore_window: false)
      fire = @mutex.synchronize { take_pending! if ignore_window || !window_open? }
      attempt_purge(fire) if fire
    end

    private

    # The window opens when a purge attempt starts, not when it completes, so callers arriving while the HTTP call is in
    # flight coalesce into pending instead of firing concurrently. Nil when nothing is pending.
    def take_pending!
      return if @pending.empty?

      @last_purge_at = monotonic
      tags = @pending.sort
      @pending = []
      tags
    end

    def attempt_purge(tags)
      purge(tags:)
    rescue StandardError
      @mutex.synchronize { @pending |= tags }
      raise
    end

    def window_open?
      @last_purge_at && monotonic - @last_purge_at < DEBOUNCE_SECONDS
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end

  attr_reader :zone_id, :api_token, :env

  def initialize(zone_id: ENV["CLOUDFLARE_ZONE_ID"], api_token: ENV["CLOUDFLARE_API_TOKEN"], env: ENV["APP_ENV"])
    @zone_id = zone_id
    @api_token = api_token
    @env = env
  end

  def purge(tags: nil)
    return unless configured?

    uri = URI("https://api.cloudflare.com/client/v4/zones/#{zone_id}/purge_cache")
    req = Net::HTTP::Post.new(uri)
    req["Authorization"] = "Bearer #{api_token}"
    req["Content-Type"] = "application/json"
    req.body = JSON.generate(tags ? { tags: } : { purge_everything: true })

    res = Net::HTTP.start(uri.hostname, uri.port, use_ssl: true) { |http| http.request(req) }
    # Raise on non-2xx so a rejected purge counts as a failure and stays pending for retry.
    res.value
  end

  private

  def configured?
    env == "production" && zone_id && api_token
  end
end
