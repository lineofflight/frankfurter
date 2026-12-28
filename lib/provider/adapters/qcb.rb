# frozen_string_literal: true

require "json"

require "provider/adapters/adapter"

class Provider
  module Adapters
    # Qatar Central Bank. Publishes QAR per unit of AUD, CAD, CHF, EUR, GBP and HKD from 2024-01-23: patchily until July
    # 2025, every calendar day since, with Sunday repeating Saturday. Foreign is the base and QAR the quote.
    #
    # The site's ticker reads an anonymous SharePoint list that gains a batch of rows with each import. The list is past
    # SharePoint's 5,000-item threshold, so filtering on the unindexed RATE_DATETIME fails. Rows are dated in the order
    # they were added, though, so a fetch pages back from the newest ID until it passes the start of its window.
    #
    # RATE_DATETIME is Doha wall-clock time despite its Z suffix (evening imports are stamped ahead of the UTC time they
    # were created), so its date is taken as written.
    #
    # Most batches are imported once, some twice, and on 2025-03-06 and 2025-10-09 a second batch restated the first.
    # The newest import wins, as it does on QCB's site.
    #
    # Each batch also repeats a few frozen rows: USD at the 3.64 parity (flagged FIX_FLAG "Y"), JPY from 2021 and CNH
    # from 2022. These are skipped.
    #
    # Licence: the disclaimer (see terms_url) allows personal use with credit to QCB and asks for written permission for
    # public or commercial use. Ships under the #611 rule with attribution and a courtesy notice.
    class QCB < Adapter
      URL = "https://www.qcb.gov.qa/_api/web/lists/getbytitle('ExchangeRates')/items"
      FIELDS = "CURR_CODE,RATE_DATETIME,RATE_AMOUT,FIX_FLAG" # RATE_AMOUT is QCB's spelling
      PAGE_SIZE = 500
      # Frozen rows are dated earlier than this.
      ARCHIVE_START = Date.new(2024, 1, 23)

      class << self
        def revises? = true
      end

      # Reads after as inclusive, so a restatement of the newest stored day is noticed.
      def fetch(after: nil, upto: nil)
        records = []
        url = "#{URL}?$select=#{FIELDS}&$orderby=ID%20desc&$top=#{PAGE_SIZE}"

        while url
          page = JSON.parse(http.headers("Accept" => "application/json;odata=nometadata").get(url).to_s)
          batch = parse(page)
          records.concat(batch)
          break if after && batch.any? { |r| r[:date] < after }

          url = page["odata.nextLink"]
        end

        records
          .uniq { |r| [r[:date], r[:base]] }
          .reject { |r| (after && r[:date] < after) || (upto && r[:date] > upto) }
      end

      def parse(page)
        page.fetch("value").filter_map do |row|
          date = Date.iso8601(row.fetch("RATE_DATETIME")[0, 10])
          rate = row.fetch("RATE_AMOUT")
          next if row["FIX_FLAG"] == "Y" || date < ARCHIVE_START || rate.nil?

          { date:, base: row.fetch("CURR_CODE"), quote: "QAR", rate: }
        end
      end
    end
  end
end
