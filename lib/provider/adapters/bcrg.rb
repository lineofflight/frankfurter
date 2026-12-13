# frozen_string_literal: true

require "oj"
require "pdf-reader"
require "stringio"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Banque Centrale de la République de Guinée. Publishes a daily reference rate bulletin (cours de référence) for 13
    # currencies against the Guinean franc, as a one-page PDF attached to a post in the site's WordPress
    # cours_des_devises feed. The archive starts on 2025-02-07.
    #
    # Post titles and PDF file names both carry typos (a wrong year, a day's bulletin re-posted under the next day's
    # title), and posts can trail their fixing by three weeks when BCRG uploads a backlog. So the adapter windows the
    # feed on post date, takes each PDF link from its post rather than building one, and dates the rows from the
    # bulletin's own header. A re-posted bulletin yields the same rows, which the insert skips.
    #
    # In 2025 bulletins the rate sits slightly below its row's baseline, and pdf-reader's text layout sometimes puts it
    # on a line of its own, above or below the code. So rows pair each code with the nearest rate by position.
    #
    # Rates are GNF per one foreign unit, pivot in quote. 2026 bulletins print plain decimals (8882.4489), 2025 ones
    # French numbers (8 601,9960). DTS is the SDR, emitted as XDR. Early 2025 bulletins also list UCA, the West African
    # Unit of Account, which isn't an ISO currency and is skipped.
    class BCRG < Adapter
      FEED_URL = "https://www.bcrg-guinee.org/wp-json/wp/v2/cours_des_devises"
      PER_PAGE = 100
      # dFlip viewer options inside the post body, JSON with escaped slashes.
      PDF_SOURCE = /"source":"(https:[^"]+?\.pdf)"/
      HEADER_DATE = %r{\bAU\s+(\d{1,2})/(\d{1,2})/(\d{4})}
      CODE = /\A[A-Z]{3}\z/
      RATE = /\A(?:\d{1,3}(?: \d{3})+|\d+)(?:[.,]\d+)?\z/
      # Rows are 20 points or more apart; a rate sits up to about 5 points below its code.
      ROW_TOLERANCE = 10
      ALIASES = { "DTS" => "XDR" }.freeze
      SKIPPED = ["UCA"].freeze

      class << self
        def backfill_range = 30
      end

      def fetch(after: nil, upto: nil)
        urls = posts(after, upto).filter_map { |post| post.dig("content", "rendered")[PDF_SOURCE, 1]&.delete("\\") }

        urls.uniq.each_with_index.flat_map do |url, index|
          sleep(0.5) if index.positive?
          bulletin(url)
        end
      end

      def parse(pdf)
        PDF::Reader.new(StringIO.new(pdf)).pages.flat_map do |page|
          text = page.text
          # The 22 Apr 2025 bulletin is a phone scan with no text layer.
          next [] if text.strip.empty?

          day, month, year = text.match(HEADER_DATE)&.captures || raise("BCRG: no date in bulletin header")
          date = Date.new(Integer(year, 10), Integer(month, 10), Integer(day, 10))

          rows(page.runs(merge: true)).filter_map do |code, number|
            next if SKIPPED.include?(code)

            rate = Float(number.delete(" ").tr(",", "."))
            next unless rate.positive?

            { date:, base: ALIASES.fetch(code, code), quote: "GNF", rate: }
          end
        end
      end

      private

      # Posts published in the window, by WordPress post date. after is inclusive here: a bulletin posted later on the
      # day the last sync ran must still be picked up.
      def posts(after, upto)
        params = { per_page: PER_PAGE, _fields: "content" }
        params[:after] = "#{after}T00:00:00" if after
        params[:before] = "#{upto + 1}T00:00:00" if upto

        page = 1
        posts = []
        loop do
          response = http.get(FEED_URL, params: params.merge(page:))
          posts.concat(Oj.load(response.to_s, mode: :strict))
          break if page >= response.headers["X-WP-TotalPages"].to_i

          page += 1
        end
        posts
      end

      # A few posts link a file that was never uploaded (19 May, 4 and 5 Aug 2025). Those days have no bulletin; a 404
      # there must not stall the backfill.
      def bulletin(url)
        parse(http.get(url).to_s)
      rescue HTTP::StatusError => e
        raise unless e.response.code == 404

        []
      end

      def rows(runs)
        codes, rates = runs.map { |run| [run.text.strip, run.y] }.partition { |text, _| text.match?(CODE) }
        rates.select! { |text, _| text.match?(RATE) }

        codes.filter_map do |code, y|
          rate, rate_y = rates.min_by { |_, ry| (ry - y).abs }
          [code, rate] if rate && (rate_y - y).abs <= ROW_TOLERANCE
        end
      end
    end
  end
end
