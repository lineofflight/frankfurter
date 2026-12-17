# frozen_string_literal: true

require_relative "helper"
require "cache_headers"

describe CacheHeaders do
  def call(status, path = "/v2/rates")
    CacheHeaders.new(->(_env) { [status, {}, []] }).call("PATH_INFO" => path)[1]
  end

  it "does not cache a 429" do
    _(call(429)["cache-control"]).must_equal("no-store")
  end

  it "does not cache a 503" do
    _(call(503)["cache-control"]).must_equal("no-store")
  end

  it "leaves success responses to the routes" do
    _(call(200)).must_equal({ "cache-tag" => "v2" })
  end

  it "tags only whole version segments" do
    _(call(404, "/v10/rates")["cache-tag"]).must_be_nil
  end
end
