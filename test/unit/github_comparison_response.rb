# frozen_string_literal: true

require "json"
require_relative "../../lib/brew_cooldown/github_comparison_response"

def comparison(status, *headers, body: "{}")
  # gh api --include puts the status and headers before jq output or the
  # server's JSON error body.
  output = ["HTTP/2.0 #{status}", *headers, "", body].join("\r\n")
  BrewCooldown::GitHubComparisonResponse.new(output)
end

def expect_timing(response, expected)
  actual = response.retry_timing
  raise "Expected timing #{expected.inspect}, got #{actual.inspect}" unless actual == expected
end

success = comparison("200 OK", "X-RateLimit-Remaining: 42", body: "ahead\n")
raise "Headers obscured the comparison status" unless success.relation == "ahead" && success.code == "200"

primary = comparison("403 Forbidden", "X-RateLimit-Remaining: 0", "X-RateLimit-Reset: 1800000000")
expect_timing(primary, { retry_at: 1_800_000_000 })
expect_timing(comparison("403 Forbidden", "Retry-After: 45", "X-RateLimit-Remaining: 0",
                         "X-RateLimit-Reset: 1800000000"), { retry_after_seconds: 45, retry_at: 1_800_000_000 })
secondary = comparison("403 Forbidden", body: '{"message":"You have exceeded a secondary rate limit."}')
expect_timing(secondary, { retry_after_seconds: 60 })
abuse_body = JSON.generate(message: "You have triggered an abuse detection mechanism.",
                           documentation_url: "https://developer.github.com/v3#abuse-rate-limits")
expect_timing(comparison("403 Forbidden", body: abuse_body), { retry_after_seconds: 60 })
expect_timing(comparison("429 Too Many Requests", "Retry-After: 120"), { retry_after_seconds: 120 })
denied = comparison("403 Forbidden", "X-RateLimit-Remaining: 42", "X-RateLimit-Reset: 1800000000",
                    body: '{"message":"Resource not accessible by integration."}')
expect_timing(denied, {})

puts "PASS: GitHub throttling carries retry timing while ordinary authorization failures stay terminal"
