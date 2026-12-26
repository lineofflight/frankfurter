# frozen_string_literal: true

require_relative "log"

# Logs unexpected errors and hands them to any subscribers, so a deployment can forward them elsewhere.
module ErrorReporter
  BACKTRACE_LIMIT = 20

  @subscribers = []

  class << self
    def subscribe(&block)
      @subscribers << block
      block
    end

    def unsubscribe(subscriber)
      @subscribers.delete(subscriber)
    end

    def report(error, **context)
      Log.error(format(error, context))
      @subscribers.each do |subscriber|
        subscriber.call(error, context)
      rescue StandardError => e
        Log.error("error subscriber failed: #{format(e)}")
      end
    end

    private

    def format(error, context = {})
      summary = "#{error.class}: #{error.message}"
      summary += " #{context}" if context.any?
      [summary, *error.backtrace&.first(BACKTRACE_LIMIT)].join("\n  ")
    end
  end
end
