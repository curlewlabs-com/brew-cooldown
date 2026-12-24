# frozen_string_literal: true

require "json"
require "tmpdir"
require_relative "../../lib/brew_cooldown/homebrew/cask_history"
require_relative "../../lib/brew_cooldown/homebrew/tap_history"

# A qualification walk over Codex's cask history fetched each recipe twice,
# once through the contents API and again from raw.githubusercontent.com, and
# drew HTTP 429 on the second. These checks load historical recipes from the
# bytes the history read already verified, with every Homebrew download
# request refused, and check that nothing is written into Homebrew's download
# cache, whose locking and cleanup this tool would otherwise have to imitate.

def refused(fragment)
  yield
rescue BrewCooldown::Executor::Refused => e
  raise unless e.message.include?(fragment)
else
  raise "Expected refusal containing #{fragment}"
end

Dir.mktmpdir("cooldown-history-recipe-bytes-") do |directory|
  # Homebrew's cache is a constant read when each download strategy is built;
  # this process's copy points at a scratch directory so it can be watched.
  cache = Pathname(directory)/"cache"
  Object.send(:remove_const, :HOMEBREW_CACHE)
  Object.const_set(:HOMEBREW_CACHE, cache)

  # Homebrew's download-strategy API differs between releases (cache_prefix
  # first appears in 7.0.21), and plan, explain and recover run on Homebrew
  # releases other than the qualified one. Loading from verified bytes builds
  # no download strategy at all, so it depends on no release's version of it.
  strategies = []
  AbstractDownloadStrategy.prepend(Module.new do
    define_method(:initialize) do |url, *rest, **options|
      strategies << url
      super(url, *rest, **options)
    end
  end)
  requested = []
  CurlDownloadStrategy.prepend(Module.new do
    define_method(:fetch) do |*|
      requested << url
      raise "Download requested: #{url}"
    end
    define_method(:resolve_url_basename_time_file_size) do |url, **|
      requested << url
      raise "URL resolution requested: #{url}"
    end
  end)

  # A trusted tap walk reads its recipes the same way, from refresh's current
  # recipe through each historical one, and allocates no file or directory.
  tap_fixture = JSON.parse(File.read(File.join(__dir__, "../fixtures/tap_history.json")))
  tart = tap_fixture.dig("packages", "tart")
  package = BrewCooldown::PackageId.new(kind: :formula, tap: "openai/tools", name: "tart")
  tap_history = BrewCooldown::HomebrewAdapter::TapHistory.new(
    package:, log: ->(**_event) {}, now: Time.iso8601("2026-10-08T06:30:00Z"), request: lambda do |url|
      uri = URI(url)
      case uri.path
      when %r{/contents/} then tart.fetch("contents").fetch(URI.decode_www_form(uri.query).to_h.fetch("ref"))
      when %r{/git/trees/} then tap_fixture.fetch("tree")
      when %r{/commits/} then { "sha" => tap_fixture.fetch("head") }
      when %r{/commits\z} then tart.fetch("commits")
      else tap_fixture.fetch("repository")
      end
    end
  ).refresh
  historical = tap_history.candidate(tap_history.entries.to_a.last).formula
  formulae = [tap_history.current.formula, historical]
  unless formulae.map { |formula| [formula.full_name, formula.pkg_version.to_s] } ==
         [["openai/tools/tart", "2.40.1"], ["openai/tools/tart", "2.33.0"]]
    raise "Trusted recipes did not evaluate to their own versions"
  end
  raise "Trusted recipe loading made a request: #{requested}" unless requested.empty?
  raise "A trusted recipe was written to a file" if formulae.any? { |formula| formula.path.exist? }
  unless BrewCooldown::Executor::RecipeSource.instance_variable_get(:@directory).nil?
    raise "Trusted recipe loading allocated a private directory"
  end

  fixture = JSON.parse(File.read(File.join(__dir__, "../fixtures/cask_history.json")))
  current = BrewCooldown::HomebrewAdapter::CurrentCask.validate(fixture.fetch("current"), name: "codex")
  history = BrewCooldown::HomebrewAdapter::CaskHistory.new(current:, log: ->(**_event) {}, request: lambda do |url|
    uri = URI(url)
    next fixture.fetch("commits") if uri.path.end_with?("/commits")

    fixture.fetch("contents").fetch(URI.decode_www_form(uri.query).to_h.fetch("ref"))
  end)
  entry = history.entries.find { |row| row.commit == "00799c30022f4a3b89f837f8137387a298717a9f" }
  record = history.source_record(entry)

  # A write that failed part way leaves a truncated file where the next recipe
  # with the same digest would look; it must be replaced, never evaluated.
  truncated = BrewCooldown::Executor::RecipeSource.directory/record.fetch("source_sha256")/"codex.rb"
  truncated.dirname.mkpath
  truncated.write("cask \"codex\" do\n")
  cask = history.candidate(entry).cask
  raise "Historical cask did not load from the verified bytes" unless cask.version.to_s == "0.144.6"
  raise "Recipe loading made a request: #{requested}" unless requested.empty?
  unless Digest::SHA256.file(cask.sourcefile_path).hexdigest == record.fetch("source_sha256")
    raise "Evaluated cask file differs from the verified recipe"
  end

  # Homebrew keeps a loaded cask's source in memory, and installation saves
  # that copy; the private file only has to serve the evaluation.
  raise "Loaded cask lost its source" unless Digest::SHA256.hexdigest(cask.source) == record.fetch("source_sha256")

  # Bytes that do not match the recorded checksum never reach a file or the
  # evaluator, whichever caller supplied them.
  refused("differ from the recorded source checksum") do
    BrewCooldown::Executor::CaskCandidate.new(record.merge("commit" => "0" * 40)).load_recipe("changed recipe\n")
  end

  raise "Recipe loading wrote into Homebrew's download cache" unless Dir.glob("#{cache}/**/*").empty?
  raise "Loading verified bytes built a download strategy: #{strategies}" unless strategies.empty?
end

# The private directory belongs to the process that made it: removed when that
# process exits, and left alone when a forked child that inherited it exits.
inherited = BrewCooldown::Executor::RecipeSource.directory
reader, writer = IO.pipe
child = fork do
  reader.close
  raise "Forked child did not inherit the directory" unless BrewCooldown::Executor::RecipeSource.directory == inherited

  BrewCooldown::Executor::RecipeSource.instance_variable_set(:@directory, nil)
  writer.puts(BrewCooldown::Executor::RecipeSource.directory)
  writer.close
end
writer.close
own = reader.read.strip
Process.wait(child)
raise "Recipe directory child failed" unless $CHILD_STATUS.success?
raise "A forked child's exit removed its parent's recipe directory" unless inherited.directory?
raise "A process's recipe directory outlived it" if own.empty? || File.exist?(own)

puts "PASS: historical recipes load from verified history bytes, without a request or a Homebrew cache write"
