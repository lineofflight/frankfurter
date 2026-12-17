# frozen_string_literal: true

# Rack middleware that sets the edge caching headers every response shares, whichever route, error handler or static
# file produced it.
#
# Cache-Tag names the API version, so an import purges only the versions its data reaches (Cache.purge_debounced).
# Cloudflare strips it before responding.
#
# Errors never keep the success path's day-long max-age. Client errors cache for an hour: most are clients repeating the
# same bad URL, and a tag purge clears 404s for dates published since. Server errors and 429 stay no-store, so a
# transient failure is never pinned at the edge (#347, #348).
class CacheHeaders
  CLIENT_ERROR = "public, max-age=3600"
  VERSION = %r{\A/(v1|v2)(?:/|\z)}

  def initialize(app)
    @app = app
  end

  def call(env)
    tag = env["PATH_INFO"][VERSION, 1] # read before the call: Rack::Static rewrites PATH_INFO in place
    status, headers, body = @app.call(env)
    headers = headers.merge("cache-control" => error_cache_control(status)) if status >= 400
    headers = headers.merge("cache-tag" => tag) if tag
    [status, headers, body]
  end

  private

  def error_cache_control(status)
    status < 500 && status != 429 ? CLIENT_ERROR : "no-store"
  end
end
