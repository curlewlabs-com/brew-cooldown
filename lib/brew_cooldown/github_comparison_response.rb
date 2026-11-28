# frozen_string_literal: true

require "json"
require "net/http"
require "stringio"

module BrewCooldown
  # Reads the ancestry response from GitHub CLI, including its rate-limit
  # guidance. The scheduler owns when to retry.
  class GitHubComparisonResponse
    # GitHub asks clients to wait at least a minute without retry headers.
    # https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api#exceeding-the-rate-limit
    DEFAULT_RETRY_SECONDS = 60
    RATE_LIMIT_DOC = %r{
      \Ahttps://(?:docs|developer)\.github\.com/[^\#]*\#
      (?:abuse-rate-limits|about-secondary-rate-limits|exceeding-the-rate-limit)\z
    }x

    def initialize(output)
      header, @body = output.b.split(/\r?\n\r?\n/, 2)
      @response = read_headers(header) if @body
    end

    def code
      @response&.code
    end

    def relation
      @body.to_s.strip
    end

    def retry_timing
      return {} unless %w[403 429].include?(code)

      delay = seconds(@response["retry-after"])
      exhausted = @response["x-ratelimit-remaining"] == "0"
      reset = seconds(@response["x-ratelimit-reset"]) if exhausted
      return { retry_after_seconds: delay, retry_at: reset }.compact if delay || reset

      return { retry_after_seconds: DEFAULT_RETRY_SECONDS } if code == "429" || exhausted || throttle_message?

      {}
    end

    private

    def read_headers(header)
      input = Net::BufferedIO.new(StringIO.new("#{header}\n\n"))
      Net::HTTPResponse.read_new(input)
    rescue EOFError, Net::HTTPBadResponse
      nil
    end

    def seconds(value)
      Integer(value, 10) if value&.match?(/\A\d+\z/)
    end

    def throttle_message?
      body = @body.dup.force_encoding(Encoding::UTF_8)
      return false unless body.valid_encoding?

      data = JSON.parse(body)
      return false unless data.is_a?(Hash)

      url = data["documentation_url"]
      return true if url.is_a?(String) && url.match?(RATE_LIMIT_DOC)

      message = data["message"]
      message.is_a?(String) && message.match?(/\b(?:API rate limit exceeded|exceeded a secondary rate limit)\b/i)
    rescue JSON::ParserError
      false
    end
  end
end
