# frozen_string_literal: true

require "csv"
require "currency"
require "currency_coverage"
require "currency_exclusion"
require "error_reporter"
require "heavy_slots"
require "plain_decimal"
require "provider"
require "request_timeout"
require "roda"
require "versions/v2/rate_query"

module Versions
  class V2 < Roda
    ROOT_PAYLOAD = {
      version: "v2",
      status: "current",
      openapi: "/v2/openapi.json",
      docs: "https://frankfurter.dev",
    }.freeze

    DEFAULT_CACHE_CONTROL = "public, max-age=86400, stale-while-revalidate=86400, stale-if-error=86400"

    plugin :json,
           content_type: "application/json; charset=utf-8",
           serializer: ->(o) { PlainDecimal.dump(o) }

    plugin :type_routing,
           types: { csv: "text/csv" }

    plugin :streaming
    plugin :caching
    plugin :indifferent_params
    plugin :halt
    plugin :status_handler
    status_handler(404) { { status: 404, message: "not found" } }

    plugin :error_handler do |error|
      status = case error
               when RateQuery::ValidationError, Rack::BadRequest then 422
               when RequestTimeout::Error then 503
               when HeavySlots::Busy
                 response["retry-after"] = HeavySlots::RETRY_AFTER_SECONDS.to_s
                 503
               else
                 ErrorReporter.report(error, source: "v2", method: request.request_method, path: request.fullpath)
                 500
               end
      request.halt(status, { status:, message: error.message })
    end

    route do |r|
      response["cache-control"] = DEFAULT_CACHE_CONTROL

      r.is { ROOT_PAYLOAD }
      r.root { ROOT_PAYLOAD }

      r.is("coverage") do
        r.get do
          unknown = r.params.keys - RateCoverage::PARAMS
          raise RateQuery::ValidationError, "unknown parameter: #{unknown.join(", ")}" if unknown.any?

          response.cache_control(public: true, max_age: 3600)
          RateQuery.new(r.params).coverage
        end
      end

      r.is("rates") do
        r.get { rates_response(r.params) }
      end

      r.is("rate", String, String) do |base_currency, quote_currency|
        r.get { rate_response(r.params, base_currency, quote_currency) }
      end

      r.on("providers") do
        r.is do
          r.get do
            response.cache_control(public: true, max_age: 3600)
            providers
          end
        end

        # /providers/<key>/rates and /providers/<key>/rate/<base>/<quote> alias /rates?providers=<key> byte for byte
        # (#643): one code path, so single-provider behaviour cannot drift between the two URLs. The rate routes take a
        # dataset key as providers= does (NBP.B); details stay per provider.
        r.on(String) do |key|
          key = utf8(key)
          r.halt(404) unless key.valid_encoding? && !key.include?("\0")
          key = key.upcase
          provider = Provider[key]
          r.halt(404) unless provider || Dataset[key]
          if r.params.key?("providers")
            raise RateQuery::ValidationError, "providers is implied by the route; drop the parameter"
          end

          params = r.params.merge("providers" => key)

          r.is do
            r.get do
              r.halt(404) unless provider
              response.cache_control(public: true, max_age: 3600)
              provider_entry(provider) || r.halt(404)
            end
          end

          r.is("rates") do
            r.get { rates_response(params) }
          end

          r.is("rate", String, String) do |base_currency, quote_currency|
            r.get { rate_response(params, base_currency, quote_currency) }
          end

          r.halt(406) if csv_extension?
        end
      end

      # Only the extension: reading Accept here would let one client's 406 be cached for every JSON client on the URL.
      r.halt(406) if csv_extension?

      r.is("currency", String) do |code|
        r.get do
          code = utf8(code)
          r.halt(404) unless code.valid_encoding? && !code.include?("\0")
          response.cache_control(public: true, max_age: 3600)
          found = Currency.find(code)
          found ? found.to_h_with_providers : request.halt(404)
        end
      end

      r.is("currencies") do
        r.get do
          response.cache_control(public: true, max_age: 3600)
          currencies(r.params)
        end
      end
    end

    private

    def rates_response(params)
      query = RateQuery.new(params)
      query.validate_base_quoted!
      response["cache-control"] = cache_control_for(query)
      # Resolve the type before setting Vary: type_routing appends its own Accept when the header picks the type.
      format = if request.requested_type == :csv then "csv"
               elsif ndjson?(request) then "ndjson"
               end
      response["Vary"] = "Accept" unless csv_extension?
      request.etag([query.cache_key, format].compact.join("-"))

      request.csv do
        # Browsers ignore <a download> on cross-origin links, so the header is what makes a linked CSV download.
        response["Content-Disposition"] = %(attachment; filename="#{query.csv_filename}")
        if query.range?
          first, rest = eager_split(query)
          response["Content-Type"] = "text/csv"
          headers = csv_headers(query)
          stream_query(query) do |out|
            out << CSV.generate_line(headers)
            if first
              out << CSV.generate_line(headers.map { |k| csv_value(first[k]) })
              rest.each do |record|
                out << CSV.generate_line(headers.map { |k| csv_value(record[k]) })
              end
            end
          end
        else
          to_csv(query.to_a, query)
        end
      end

      if format == "ndjson"
        first, rest = eager_split(query)
        response["Content-Type"] = "application/x-ndjson"
        stream_query(query) do |out|
          if first
            out << PlainDecimal.dump(first)
            out << "\n"
            rest.each do |record|
              out << PlainDecimal.dump(record)
              out << "\n"
            end
          end
        end
      elsif query.range?
        first, rest = eager_split(query)
        response["Content-Type"] = "application/json; charset=utf-8"
        stream_query(query) do |out|
          out << "["
          if first
            out << PlainDecimal.dump(first)
            rest.each do |record|
              out << ","
              out << PlainDecimal.dump(record)
            end
          end
          out << "]"
        end
      else
        query.to_a
      end
    end

    # Puma leaves the path binary, where valid_encoding? always passes and high bytes break the SQL encode.
    def utf8(segment)
      segment.dup.force_encoding(Encoding::UTF_8)
    end

    def rate_response(params, base_currency, quote_currency)
      base_currency = utf8(base_currency)
      quote_currency = utf8(quote_currency)
      RateQuery.validate_param!("base", base_currency)
      RateQuery.validate_param!("quotes", quote_currency)
      params = params.merge("base" => base_currency.upcase, "quotes" => quote_currency.upcase)
      query = RateQuery.new(params)
      query.validate_base_quoted!
      response["cache-control"] = cache_control_for(query)
      query.to_a.first || request.halt(404)
    end

    # Date-relative queries anchor on Date.today, so their responses go stale at UTC midnight even when no new data
    # arrives (and no purge fires) — e.g. forward-dated provider rates entering scope (#541). Cap max-age at the
    # rollover and drop stale-while-revalidate so the first request after midnight revalidates instead of being served
    # yesterday's snapshot.
    def cache_control_for(query)
      return DEFAULT_CACHE_CONTROL unless query.date_relative?

      "public, max-age=#{seconds_to_utc_midnight}, stale-if-error=86400"
    end

    def seconds_to_utc_midnight
      now = Time.now.utc
      (Time.utc(now.year, now.month, now.day) + 86400 - now).ceil
    end

    # Pull the first record before streaming so deterministic data errors raise in the route block (caught by
    # error_handler) instead of mid-stream after response headers — including Cache-Control — have been flushed.
    #
    # `rest` continues draining the same fiber-backed enumerator via #next; iterating the enumerator with
    # #each instead would restart it from the beginning and re-emit the
    # already-consumed first record.
    def eager_split(query)
      enum = query.each
      first = enum.next
      rest = Enumerator.new do |y|
        loop { y << enum.next }
      end
      [first, rest]
    rescue StopIteration
      [nil, [].each]
    end

    # A heavy range holds a compute slot for as long as its enumerator runs. The fiber behind eager_split never runs its
    # ensure once abandoned, so a client that disconnects mid-stream would strand the slot; Roda closes the stream body
    # on every exit (drained, raised, or closed by the server), and the callback returns the slot there (#650).
    def stream_query(query, &)
      stream(callback: -> { query.release_slot }, &)
    end

    def csv_extension?
      request.path.end_with?(".csv")
    end

    def ndjson?(request)
      accept = request.env["HTTP_ACCEPT"] || ""
      accept.include?("application/x-ndjson")
    end

    def to_csv(records, query = nil)
      CSV.generate do |csv|
        return csv.string if records.empty?

        headers = query ? csv_headers(query) : records.first.keys
        csv << headers
        records.each { |r| csv << headers.map { |k| csv_value(r[k]) } }
      end
    end

    def csv_headers(query)
      base = [:date, :base, :quote, :rate]
      query.expand_providers? ? base + [:providers] : base
    end

    def csv_value(value)
      return PlainDecimal.format(value) if value.is_a?(Float)
      return value unless value.is_a?(Array)

      value.map do |p|
        rate = PlainDecimal.format(p[:rate])
        p[:excluded] ? "#{p[:key]}:#{rate}*" : "#{p[:key]}:#{rate}"
      end.join("|")
    end

    def currencies(params)
      if params.key?("scope") && params["scope"] != "all"
        raise RateQuery::ValidationError, "invalid scope"
      end

      RateQuery.validate_param!("providers", params["providers"])

      provider_keys = params["providers"]&.upcase&.split(",")
      records = if provider_keys
                  Currency.with_providers(provider_keys).all
                elsif params["scope"] == "all"
                  Currency.all
                else
                  Currency.active
                end

      records.map(&:to_h)
    end

    def providers
      coverages = coverage_groups(CurrencyCoverage)
      exclusions = coverage_groups(CurrencyExclusion)
      Provider.all.sort_by(&:key).filter_map { |provider| provider_entry(provider, coverages:, exclusions:) }
    end

    # Rows as hashes grouped by dataset key, with dates as ISO strings. Parsing thousands of dates only to print them
    # again took most of the query's time.
    def coverage_groups(rows)
      dates = [:start_date, :end_date].map { |column| Sequel.function(:date, column).as(column) }
      rows.naked.select(:dataset_key, :iso_code, *dates).to_hash_groups(:dataset_key)
    end

    # Coverage rows come from coverage_groups. The top level combines the default datasets a bare provider key selects,
    # with metadata from the first of them; `datasets` lists every dataset on its own.
    def provider_entry(provider, coverages: nil, exclusions: nil)
      all = provider.datasets
      keys = all.map(&:key)
      coverages ||= coverage_groups(CurrencyCoverage.where(dataset_key: keys))
      exclusions ||= coverage_groups(CurrencyExclusion.where(dataset_key: keys))
      rows = ->(groups, datasets) { groups.values_at(*datasets.map(&:key)).compact.flatten }
      defaults = all.select(&:is_default)
      return if rows[coverages, defaults].empty? && rows[exclusions, defaults].empty?

      primary = defaults.first
      combined = coverage_fields(provider, primary, rows[coverages, defaults], rows[exclusions, defaults])
      {
        key: provider.key,
        name: provider.name,
        country_code: provider.country_code,
        rate_type: primary.rate_type,
        pivot_currency: primary.pivot_currency,
        data_url: primary.data_url,
        terms_url: provider.terms_url,
        **combined,
        datasets: all.map do |dataset|
          # A lone default dataset has the provider's own fields.
          fields = combined if defaults == [dataset]
          fields ||= coverage_fields(provider, dataset, rows[coverages, [dataset]], rows[exclusions, [dataset]])
          {
            key: dataset.key,
            default: dataset.is_default,
            rate_type: dataset.rate_type,
            pivot_currency: dataset.pivot_currency,
            data_url: dataset.data_url,
            **fields,
          }
        end,
      }
    end

    # Dates, cadence, health and currencies from coverage rows, judged on the given dataset's schedule.
    def coverage_fields(provider, schedule, coverages, exclusions)
      dated = coverages + exclusions
      end_date = dated.map { |row| row[:end_date] }.max
      {
        start_date: dated.map { |row| row[:start_date] }.min,
        end_date:,
        publish_cadence: schedule.publish_cadence,
        frequency: schedule.frequency,
        publishes_missed: schedule.publishes_missed(last_date: end_date),
        currencies: coverages.map { |row| row[:iso_code] }.uniq.sort,
        unknown_currencies: provider.unknown_currencies(exclusions.map { |row| row[:iso_code] }),
      }
    end
  end
end
