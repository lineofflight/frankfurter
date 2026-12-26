# frozen_string_literal: true

require_relative "../boot"
require_relative "fixtures"
require "error_reporter"
require "web_bot_auth"

Fixtures.seed!
WebBotAuth.private_key = false

require "minitest/autorun"
require "minitest/mock"
require "minitest/around/spec"
require "minitest/focus"
require "vcr"
require "webmock"
require "parallel_tests/test/runtime_logger" if ENV.key?("TEST_ENV_NUMBER")

VCR.configure do |c|
  c.cassette_library_dir = "spec/vcr_cassettes"
  c.hook_into(:webmock)
  c.filter_sensitive_data("<TCMB_API_KEY>") { ENV["TCMB_API_KEY"] } if ENV["TCMB_API_KEY"]
  c.filter_sensitive_data("<FRED_API_KEY>") { ENV["FRED_API_KEY"] } if ENV["FRED_API_KEY"]
  c.filter_sensitive_data("<BAM_API_KEY>") { ENV["BAM_API_KEY"] } if ENV["BAM_API_KEY"]
  c.filter_sensitive_data("<BANXICO_API_KEY>") { ENV["BANXICO_API_KEY"] } if ENV["BANXICO_API_KEY"]
  c.filter_sensitive_data("<BCCH_USER>") { ENV["BCCH_USER"] } if ENV["BCCH_USER"]
  c.filter_sensitive_data("<BCCH_PASS>") { ENV["BCCH_PASS"] } if ENV["BCCH_PASS"]
  c.filter_sensitive_data("<BOT_API_KEY>") { ENV["BOT_API_KEY"] } if ENV["BOT_API_KEY"]
end

module Minitest
  class Spec
    def turn_on_web_bot_auth(key = OpenSSL::PKey.generate_key("ED25519"))
      WebBotAuth.private_key = key.private_to_pem
      key
    end

    def assert_signed(headers, components, key)
      label, params = headers.fetch("Signature-Input").split("=", 2)
      names = params[/\A\(([^)]*)\)/, 1].scan(/"[^"]+"(?:;req)?/)
      base = names.map do |name|
        "#{name}: #{components.fetch(name)}"
      end.push(%("@signature-params": #{params})).join("\n")
      signature = headers.fetch("Signature")[/\A#{label}=:([^:]+):\z/, 1]

      assert OpenSSL::PKey.read(key.public_to_pem).verify(nil, signature.unpack1("m0"), base), "signature"
    end

    # Errors reported while the block runs, as [error, context] pairs. Keeps their log lines out of the test output.
    def capture_reports(&)
      reports = []
      subscriber = ErrorReporter.subscribe { |error, context| reports << [error, context] }
      Log.stub(:error, nil, &)
      reports
    ensure
      ErrorReporter.unsubscribe(subscriber)
    end

    around do |test|
      Sequel::Model.db.transaction do
        test.call
        raise Sequel::Rollback
      end
    ensure
      WebBotAuth.private_key = false
      WebBotAuth.authority = nil
    end
  end
end
