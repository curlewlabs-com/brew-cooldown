# frozen_string_literal: true

require "digest"
require "fileutils"
require "tmpdir"
require_relative "errors"

module BrewCooldown
  module Executor
    # How a recipe's bytes become the Ruby source, and the file path, the
    # adapter evaluates.
    module RecipeSource
      # Ruby evaluates a string in that string's own encoding unless the recipe
      # declares another. A recipe read out of a bottle or a downloaded archive
      # arrives binary, while Homebrew reads a recipe file as UTF-8 without
      # validating it (Formulary.formula_contents) and the post-install worker
      # receives it as UTF-8 from JSON. Relabeling the same way keeps the bytes
      # the recipe digest covers, so every evaluation of one recipe reads the
      # same source; a non-ASCII byte left in a binary string also stops
      # JSON.generate writing the worker's map.
      def self.from_bytes(bytes)
        bytes.b.force_encoding(Encoding::UTF_8)
      end

      # A history walk already holds each recipe's bytes from the contents
      # API read that checks them against the commit's Git blob. Fetching them
      # again from raw.githubusercontent.com doubled the walk's requests,
      # unauthenticated, and a long cask walk drew HTTP 429 there. The bytes
      # are evaluated without that fetch, and Homebrew's download cache is left
      # to the downloads it makes itself.
      #
      # A cask is evaluated from a file, as Homebrew loads one, in this
      # process's own directory; once loaded, Homebrew keeps its source in
      # memory, so the file serves this run only. A file is reused only while
      # it still holds the digest's bytes, and a new one appears only whole, so
      # a write that failed part way cannot be evaluated by a later recipe.
      def self.private_file(digest, name, bytes)
        raise Refused, "#{name}: recipe bytes differ from the recorded source checksum" unless
          Digest::SHA256.hexdigest(bytes) == digest

        path = directory/checked(digest)/"#{name}.rb"
        return path if path.file? && Digest::SHA256.file(path).hexdigest == digest

        path.dirname.mkpath
        partial = path.dirname/".#{name}.rb.#{Process.pid}.#{Thread.current.object_id}"
        partial.binwrite(bytes)
        partial.rename(path)
        path
      end

      # A recipe evaluated straight from its bytes still needs a path, for
      # Homebrew's diagnostics; this one names no file and creates nothing.
      # Keyed by digest, it differs for every recipe on any Homebrew release,
      # and lying outside every tap it meets the same trust rule
      # (Homebrew::Trust.require_trusted_formula!) as a download cache path.
      def self.unwritten_path(digest, name)
        Pathname("/brew-cooldown/unwritten-recipes")/checked(digest)/"#{name}.rb"
      end

      def self.checked(digest)
        raise Refused, "invalid recipe source checksum" unless digest.match?(/\A[0-9a-f]{64}\z/)

        digest
      end
      private_class_method :checked

      DIRECTORY_LOCK = Mutex.new
      private_constant :DIRECTORY_LOCK

      # Forked workers leave with exit!, which skips at_exit, and the owner
      # check keeps any other child from removing the directory under the
      # process that made it.
      def self.directory
        DIRECTORY_LOCK.synchronize do
          @directory ||= begin
            owner = Process.pid
            path = Pathname(Dir.mktmpdir("brew-cooldown-recipes-"))
            at_exit { FileUtils.rm_rf(path) if Process.pid == owner }
            path
          end
        end
      end
    end
  end
end
