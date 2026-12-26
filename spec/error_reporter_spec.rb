# frozen_string_literal: true

require_relative "helper"
require "error_reporter"

describe ErrorReporter do
  let(:error) { RuntimeError.new("boom").tap { |e| e.set_backtrace((1..25).map { |n| "frame#{n}.rb:#{n}" }) } }
  let(:logged) { [] }

  before { @subscribers = [] }
  after { @subscribers.each { |subscriber| ErrorReporter.unsubscribe(subscriber) } }

  def subscribe(&)
    ErrorReporter.subscribe(&).tap { |subscriber| @subscribers << subscriber }
  end

  def report(...)
    Log.stub(:error, ->(message) { logged << message }) { ErrorReporter.report(...) }
  end

  it "logs the class, message, context and first 20 backtrace frames" do
    report(error, source: "test")

    _(logged.size).must_equal(1)
    lines = logged.first.lines.map(&:strip)

    _(lines.first).must_equal(%(RuntimeError: boom {source: "test"}))
    _(lines.drop(1)).must_equal(error.backtrace.first(20))
  end

  it "logs an error without context or backtrace" do
    report(RuntimeError.new("boom"))

    _(logged).must_equal(["RuntimeError: boom"])
  end

  it "passes the error and context to every subscriber" do
    calls = []
    2.times { |n| subscribe { |*args| calls << [n, *args] } }
    report(error, source: "test")

    _(calls).must_equal([[0, error, { source: "test" }], [1, error, { source: "test" }]])
  end

  it "returns the block from subscribe and stops calling it once unsubscribed" do
    calls = 0
    block = proc { calls += 1 }

    _(subscribe(&block)).must_be_same_as(block)
    ErrorReporter.unsubscribe(block)
    report(error)

    _(calls).must_equal(0)
  end

  it "logs a failing subscriber and still calls the rest" do
    calls = 0
    subscribe { raise ArgumentError, "broken" }
    subscribe { calls += 1 }
    report(error)

    _(calls).must_equal(1)
    _(logged.size).must_equal(2)
    _(logged.last).must_include("ArgumentError: broken")
  end
end
