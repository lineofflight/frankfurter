# frozen_string_literal: true

require_relative "../helper"
require "rack/test"
require "versions/v1"

describe Versions::V1 do
  include Rack::Test::Methods

  let(:app) { Versions::V1.freeze }
  let(:json) { Oj.load(last_response.body) }
  let(:headers) { last_response.headers }
  let(:historical_date) { Fixtures.business_day(30).to_s }
  let(:range_start) { (Fixtures.latest_date - 365).to_s }
  let(:range_end) { Fixtures.latest_date.to_s }

  it "returns latest quotes" do
    get "/latest"

    _(last_response).must_be(:ok?)
  end

  it "sets base currency" do
    get "/latest"
    res = Oj.load(last_response.body)
    get "/latest?from=USD"

    _(json).wont_equal(res)
  end

  it "sets base amount" do
    get "/latest?amount=10"

    _(json["rates"]["USD"]).must_be(:>, 10)
  end

  it "filters symbols" do
    get "/latest?to=USD"

    _(json["rates"].keys).must_equal(["USD"])
  end

  it "returns historical quotes" do
    get "/#{historical_date}"

    _(json["rates"]).wont_be(:empty?)
    _(json["date"]).must_equal(historical_date)
  end

  it "works around holidays" do
    sunday = Fixtures.recent_sunday.to_s
    get "/#{sunday}"

    _(json["rates"]).wont_be(:empty?)
  end

  it "returns latest quotes when querying future date" do
    tomorrow = (Date.today + 1).to_s
    get "/#{tomorrow}"

    _(last_response).must_be(:ok?)
  end

  it "returns an ETag" do
    ["/latest", "/#{historical_date}"].each do |path|
      get path

      _(headers["ETag"]).wont_be_nil
    end
  end

  it "returns a cache control header" do
    ["/latest", "/#{historical_date}"].each do |path|
      get path

      _(headers["Cache-Control"]).wont_be_nil
    end
  end

  it "converts an amount" do
    get "/latest?from=GBP&to=USD&amount=100"

    _(json["rates"]["USD"]).must_be(:>, 100)
  end

  it "returns rates for a given period" do
    get "/#{range_start}..#{range_end}"

    _(json["start_date"]).wont_be(:empty?)
    _(json["end_date"]).wont_be(:empty?)
    _(json["rates"]).wont_be(:empty?)
  end

  it "returns rates when given period does not include end date" do
    get "/#{range_start}.."

    _(json["start_date"]).wont_be(:empty?)
    _(json["end_date"]).wont_be(:empty?)
    _(json["rates"]).wont_be(:empty?)
  end

  it "ignores a date param on a period" do
    get "/#{range_start}..#{range_end}"
    expected = Oj.load(last_response.body)

    [historical_date, "not-a-date"].each do |date|
      reports = capture_reports { get "/#{range_start}..#{range_end}?date=#{date}" }

      _(last_response).must_be(:ok?)
      _(json).must_equal(expected)
      _(reports).must_be_empty
    end
  end

  it "ignores period params on a single date" do
    reports = capture_reports { get "/latest?start_date=not-a-date&end_date[]=bad" }

    _(last_response).must_be(:ok?)
    _(json["rates"]).wont_be(:empty?)
    _(reports).must_be_empty
  end

  it "returns currencies" do
    get "/currencies"

    _(json["USD"]).must_equal("United States Dollar")
  end

  it "returns empty currencies when no data" do
    Rate.dataset.delete
    get "/currencies"

    _(last_response).must_be(:ok?)
    _(json).must_be(:empty?)
  end

  it "sets charset to utf-8" do
    get "/currencies"

    _(last_response.headers["content-type"]).must_be(:end_with?, "charset=utf-8")
  end

  it "returns 422 for bad input without reporting it" do
    ["/latest?amount=invalid", "/2024-13-45", "/latest?a=1&a[b]=2"].each do |path|
      reports = capture_reports { get path }

      _(last_response.status).must_equal(422)
      _(reports).must_be_empty
    end
  end

  it "returns 422 for array and hash params without reporting them" do
    ["/latest?from[]=USD", "/latest?base[a]=b", "/latest?to[]=USD", "/latest?amount[]=1"].each do |path|
      reports = capture_reports { get path }

      _(last_response.status).must_equal(422)
      _(json).must_equal({ "message" => "invalid parameter" })
      _(reports).must_be_empty
    end
  end

  it "returns 422 for NUL bytes and broken UTF-8 without reporting them" do
    ["/latest?from=USD%00&to=BRL", "/latest?from=%ff", "/latest?to=%00", "/latest?amount=1%00"].each do |path|
      reports = capture_reports { get path }

      _(last_response.status).must_equal(422)
      _(json).must_equal({ "message" => "invalid parameter" })
      _(reports).must_be_empty
    end
  end

  it "ignores params without a value" do
    get "/latest?from&amount"

    _(last_response).must_be(:ok?)
  end

  it "reports unexpected errors and returns 500" do
    reports = capture_reports do
      Versions::V1::Query.stub(:build, ->(*) { raise "boom" }) { get "/latest?from=USD" }
    end

    _(last_response.status).must_equal(500)
    _(json).must_equal({ "message" => "boom" })
    _(reports.size).must_equal(1)
    error, context = reports.first

    _(error.message).must_equal("boom")
    _(context).must_equal({ source: "v1", method: "GET", path: "/latest?from=USD" })
  end
end
