# frozen_string_literal: true

require "tmpdir"
require_relative "../../lib/brew_cooldown/config"
require_relative "../../lib/brew_cooldown/homebrew/discovery"

include BrewCooldown # rubocop:disable Style/MixinUsage

NOW = Time.iso8601("2026-07-31T22:30:00-07:00")
PACKAGE = PackageId.new(kind: :cask, tap: "homebrew/cask", name: "codex")
RIPGREP = PackageId.new(kind: :formula, tap: "homebrew/core", name: "ripgrep")
FIXTURE = JSON.parse(File.read(File.join(__dir__, "../fixtures/cask_history.json")))

HomebrewAdapter::CurrentCask.define_singleton_method(:fetch) do |name, log:|
  log.call(operation: "read_current_cask", package: name)
  validate(FIXTURE.fetch("current"), name:)
end

def installed(package, version, retained: nil)
  build = Build.new(version:, revision: 0, rebuild: 0, scheme: 0)
  baseline = Installed.new(package:, build:, pinned: false)
  HomebrewAdapter::InstalledRecord.new(installed: baseline, dependencies: [], compatibility_version: nil,
                                       retained:, receipt: "receipt", identity: Digest::SHA256.hexdigest(package.name))
end

def discover(records, directory, now: NOW)
  inventory = HomebrewAdapter::InventoryResult.new(records:, errors: [], fingerprint: {})
  HomebrewAdapter::Discovery.new(inventory:, config: Config.new({}, directory: Pathname(directory)),
                                 advisories: HomebrewAdapter::Advisories.new(records: {}, validated_at: NOW),
                                 observations: Observations.new(directory, prefix: directory, clock: -> { now }),
                                 now:, log: ->(**_event) {}).collect([PACKAGE])
end

commits = FIXTURE.fetch("commits")
contents = FIXTURE.fetch("contents")
GitHub::API.define_singleton_method(:open_rest) do |url|
  uri = URI(url)
  case uri.path
  when "/repos/Homebrew/homebrew-cask/commits" then commits
  when "/repos/Homebrew/homebrew-cask/contents/Casks/c/codex.rb"
    contents.fetch(URI.decode_www_form(uri.query).to_h.fetch("ref"))
  else raise "Unexpected history request: #{url}"
  end
end

downloaded = []
Cask::Download.prepend(Module.new do
  define_method(:fetch) do
    downloaded << cask.version.to_s
    Pathname("/unused-cask-payload")
  end
end)

Dir.mktmpdir("cooldown-cask-deferral-") do |directory|
  # The newer recorded Codex recipe is still cooling. Even an available
  # download for it should not be fetched or offered in place of the older one.
  current = FIXTURE.fetch("current")
  history = HomebrewAdapter::CaskHistory.new(current:, log: ->(**_event) {})
  retained = Struct.new(:cask).new(history.candidate(history.entries.to_a.last).cask)
  records = { PACKAGE => installed(PACKAGE, "0.144.4", retained:), RIPGREP => installed(RIPGREP, "15.1.0") }
  result = discover(records, directory)
  raise "Discovery failed: #{result.errors}" unless result.errors.empty?
  raise "Unexpected payloads fetched: #{downloaded}" unless downloaded == ["0.144.5"]

  held = result.decisions.find { |entry| entry.dig(:build, :version) == "0.144.6" }
  decision = held.fetch(:decision)
  unless decision.values_at(:status, :age_source, :eligible_at) ==
         [:cooldown, :homebrew_source_commit, Time.iso8601("2026-08-01T15:51:23Z")]
    raise "Held cask lost its official cooldown clock: #{decision}"
  end
  raise "Held advisory coverage was assessed" unless held.fetch(:security) == { coverage: :not_assessed }
  raise "Held cask has prepared payload" if result.prepared.key?(held.fetch(:identity))
  raise "Held cask was offered to the solver" if result.domains.fetch(PACKAGE).any? do |option|
    option.release.identity == held.fetch(:identity)
  end

  planner = Planner.new(compare_builds: HomebrewAdapter::BuildOrder, compatible: HomebrewAdapter::Compatibility)
  selected = planner.plan(domains: result.domains, roots: [PACKAGE]).fetch(0).selected.fetch(PACKAGE)
  raise "Older eligible cask was lost" unless selected.release.build.version == "0.144.5" && selected.release.verified

  # A newly required cask has no installed version and still has to cool.
  downloaded.clear
  result = discover(records.reject { |package| package == PACKAGE }, directory)
  unless result.errors.empty? && downloaded == ["0.144.5"]
    raise "Newly required cask did not defer: #{result.errors}, payloads: #{downloaded}"
  end
  raise "New dependency lost its default cooldown" unless result.decisions.first.dig(:decision, :delay_kind) == :default

  # A recipe with no publication date still needs the payload to establish
  # its first verified observation and start the clock.
  downloaded.clear
  dated_commit = commits.first
  commits.replace([dated_commit.merge("commit" => { "committer" => {} })])
  result = discover(records, directory)
  clock = result.decisions.fetch(0).fetch(:decision).values_at(:status, :age_source, :eligible_at)
  unless downloaded == ["0.144.6"] && clock == [:cooldown, :first_observation, Time.iso8601("2026-08-15T05:30:00Z")]
    raise "Undated cask did not start its observation clock"
  end

  later_time = Time.iso8601("2026-08-01T10:30:00Z")
  later = discover(records, directory, now: later_time)
  unless later.decisions.fetch(0).dig(:decision, :eligible_at) == clock.last
    raise "A later discovery restarted the undated cask's clock"
  end

  # Malformed recipe metadata fails assessment even while the payload waits.
  downloaded.clear
  commits.replace([dated_commit])
  commit = commits.first.fetch("sha")
  source = contents.fetch(commit)
  recipe = source.fetch("content").unpack1("m")
  { recipe.sub(/^  url .*\n/, "") => "download URL",
    recipe.sub(/^  url .+/, '\0, using: :unknown') => "Unknown download strategy",
    recipe.gsub(/[0-9a-f]{64}/, "broken") => "checksum",
    recipe.sub('formula: "ripgrep"', 'formula: "bad name"') => "Invalid package identity" }.each do |bytes, error|
    contents[commit] = source.merge("content" => [bytes].pack("m0"),
                                    "sha" => Digest::SHA1.hexdigest("blob #{bytes.bytesize}\0" + bytes))
    result = discover(records, directory, now: later_time)
    unless downloaded.empty? && result.decisions.empty? && result.errors.one? &&
           result.errors.first.fetch(:error).include?(error)
      raise "Expected recipe refusal for #{error}: #{result.errors}"
    end
  end
end

puts "PASS: cooling cask payloads deferred until the release can be considered for selection"
