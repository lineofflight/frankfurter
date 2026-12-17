# frozen_string_literal: true

require_relative "helper"
require "cache"

describe Cache do
  # Request history outlives each test, so an identical purge from an earlier test would count toward assert_requested.
  before { WebMock.reset_executed_requests! }

  it "does nothing when not configured" do
    cache = Cache.new(zone_id: nil, api_token: nil, env: "production")

    _(cache.purge).must_be_nil
  end

  it "does nothing outside production, even with credentials" do
    cache = Cache.new(zone_id: "z", api_token: "t", env: "development")

    _(cache.purge).must_be_nil
  end

  it "raises when the purge endpoint rejects the request, so it stays pending for retry" do
    WebMock.stub_request(:post, "https://api.cloudflare.com/client/v4/zones/z/purge_cache")
      .to_return(status: 503)

    _ { Cache.new(zone_id: "z", api_token: "t", env: "production").purge }.must_raise(Net::HTTPFatalError)
  end

  it "succeeds quietly on a 2xx purge response" do
    WebMock.stub_request(:post, "https://api.cloudflare.com/client/v4/zones/z/purge_cache")
      .to_return(status: 200, body: '{"success":true}')

    Cache.new(zone_id: "z", api_token: "t", env: "production").purge
  end

  it "purges everything without tags" do
    request = WebMock.stub_request(:post, "https://api.cloudflare.com/client/v4/zones/z/purge_cache")
      .with(body: '{"purge_everything":true}')

    Cache.new(zone_id: "z", api_token: "t", env: "production").purge

    WebMock.assert_requested(request)
  end

  it "purges by tag" do
    request = WebMock.stub_request(:post, "https://api.cloudflare.com/client/v4/zones/z/purge_cache")
      .with(body: '{"tags":["v1","v2"]}')

    Cache.new(zone_id: "z", api_token: "t", env: "production").purge(tags: ["v1", "v2"])

    WebMock.assert_requested(request)
  end

  describe "debounced purging" do
    def reset_debounce!
      Cache.instance_variable_set(:@pending, [])
      Cache.instance_variable_set(:@last_purge_at, nil)
    end

    # Rewinds the window start so it reads as expired, without stubbing the clock.
    def expire_window!
      Cache.instance_variable_set(:@last_purge_at, Cache.send(:monotonic) - Cache::DEBOUNCE_SECONDS)
    end

    let(:purges) { [] }
    let(:recorder) { ->(tags:) { purges << tags } }

    before { reset_debounce! }
    after { reset_debounce! }

    it "purges the tags immediately on the first call of a quiet window" do
      Cache.stub(:purge, recorder) { Cache.purge_debounced("v2") }

      _(purges).must_equal([["v2"]])
    end

    it "coalesces calls inside the window and flushes the union of their tags once it expires" do
      Cache.stub(:purge, recorder) do
        Cache.purge_debounced("v2")
        Cache.purge_debounced("v2")
        Cache.purge_debounced("v1", "v2")

        _(purges).must_equal([["v2"]])

        Cache.purge_pending

        _(purges.size).must_equal(1)

        expire_window!
        Cache.purge_pending

        _(purges).must_equal([["v2"], ["v1", "v2"]])

        Cache.purge_pending

        _(purges.size).must_equal(2)
      end
    end

    it "purges immediately again once the window has expired" do
      Cache.stub(:purge, recorder) do
        Cache.purge_debounced("v2")
        expire_window!
        Cache.purge_debounced("v2")
      end

      _(purges).must_equal([["v2"], ["v2"]])
    end

    it "folds tags still pending into the next leading purge" do
      Cache.stub(:purge, recorder) do
        Cache.purge_debounced("v2")
        Cache.purge_debounced("v1", "v2")
        expire_window!
        Cache.purge_debounced("v2")
      end

      _(purges).must_equal([["v2"], ["v1", "v2"]])
    end

    it "flushes pending tags regardless of the window when asked" do
      Cache.stub(:purge, recorder) do
        Cache.purge_debounced("v2")
        Cache.purge_debounced("v1", "v2")
        Cache.purge_pending(ignore_window: true)
      end

      _(purges).must_equal([["v2"], ["v1", "v2"]])
    end

    it "does not flush when nothing is pending" do
      Cache.stub(:purge, recorder) do
        Cache.purge_debounced("v2")
        Cache.purge_pending(ignore_window: true)
      end

      _(purges.size).must_equal(1)
    end

    it "coalesces callers that arrive while a purge is in flight" do
      reentrant = lambda do |tags:|
        purges << tags
        Cache.purge_debounced("v1") if purges.size == 1
      end

      Cache.stub(:purge, reentrant) { Cache.purge_debounced("v2") }

      _(purges).must_equal([["v2"]])
      _(Cache.instance_variable_get(:@pending)).must_equal(["v1"])
    end

    it "returns a failed flush's tags to pending, so a later flush retries them" do
      failing = lambda do |tags:|
        purges << tags
        raise Net::OpenTimeout if purges.size == 2
      end

      Cache.stub(:purge, failing) do
        Cache.purge_debounced("v2")
        Cache.purge_debounced("v1")
        expire_window!

        _ { Cache.purge_pending }.must_raise(Net::OpenTimeout)

        # The failed attempt opened a new window, so the retry waits for it to expire.
        Cache.purge_debounced("v2")
        Cache.purge_pending

        _(purges.size).must_equal(2)

        expire_window!
        Cache.purge_pending
      end

      _(purges).must_equal([["v2"], ["v1"], ["v1", "v2"]])
    end

    it "returns a failed leading purge's tags to pending as well" do
      failing = lambda do |tags:|
        purges << tags
        raise Net::OpenTimeout if purges.size == 1
      end

      Cache.stub(:purge, failing) do
        _ { Cache.purge_debounced("v1", "v2") }.must_raise(Net::OpenTimeout)

        expire_window!
        Cache.purge_pending
      end

      _(purges).must_equal([["v1", "v2"], ["v1", "v2"]])
    end
  end
end
