# frozen_string_literal: true

require "rack/cors"
require "roda"

require "cache_headers"
require "error_reporter"
require "noindex"
require "request_timeout"
require "versions/v1"
require "versions/v2"
require "web_bot_auth"

class App < Roda
  use Versions::V1::Deprecation
  use RequestTimeout
  use CacheHeaders
  use Noindex
  use Rack::Cors do
    allow do
      origins "*"
      resource "*", headers: :any, methods: [:get, :options]
    end
  end

  opts[:root] = File.expand_path(__dir__)
  plugin :static,
         {
           "/favicon.ico" => "favicon.ico",
           "/robots.txt" => "robots.txt",
           "/v1/openapi.json" => "v1/openapi.json",
           "/v2/openapi.json" => "v2/openapi.json",
         },
         header_rules: [
           [:all, { "cache-control" => "public, max-age=86400" }],
         ]
  plugin :json
  plugin :caching
  plugin :not_found do
    { status: 404, message: "not found" }
  end
  plugin :halt
  plugin :error_handler do |error|
    ErrorReporter.report(error, source: "app", method: request.request_method, path: request.fullpath)
    request.halt(500, { status: 500, message: error.message })
  end

  route do |r|
    r.root do
      response.cache_control(public: true, max_age: 86400)

      {
        name: "Frankfurter",
        versions: {
          v1: { base: "/v1", openapi: "/v1/openapi.json", status: "frozen" },
          v2: { base: "/v2", openapi: "/v2/openapi.json", status: "current" },
        },
        docs: "https://frankfurter.dev",
        source: "https://github.com/lineofflight/frankfurter",
      }
    end

    r.get(".well-known/http-message-signatures-directory") do
      next unless WebBotAuth.configured? && r.host.casecmp?(WebBotAuth.authority)

      body = WebBotAuth.directory
      response.cache_control(public: true, max_age: 86400)
      response["content-type"] = WebBotAuth::MEDIA_TYPE
      WebBotAuth.directory_headers(body).each { |name, value| response[name] = value }
      body
    end

    r.on("v1") do
      r.run(Versions::V1)
    end

    r.on("v2") do
      r.run(Versions::V2)
    end
  end
end
