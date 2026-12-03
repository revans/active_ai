require "json"
require "fileutils"
require "set"

module ActiveAI
  # Notices when a provider starts sending fields it has not sent before (a model update, a new API feature), so you can decide
  # whether your app needs them. It reads the raw replies kept by `ActiveAI.capture_raw` (evals turn that on) and compares the
  # shape of what came back, never the values, with a baseline file you commit.
  module Eval::Fields
    # Every key path in a reply, sorted, each once. Arrays add `[]`; a stream's top-level list of chunks is just its chunks.
    # Shape only: `{"usage" => {"input_tokens" => 3}}` is `["usage.input_tokens"]`. A hash keyed by data (ids, names) would give
    # one path per key, so this is for replies whose keys are fixed.
    def self.paths(reply) = collect(reply, "", Set.new).to_a.sort

    def self.collect(reply, prefix, out)
      case reply
      when Hash
        out << prefix unless prefix.empty? || reply.any?
        reply.each { |key, value| collect(value, prefix.empty? ? key.to_s : "#{prefix}.#{key}", out) }
      when Array
        reply.each { |item| collect(item, prefix.empty? ? prefix : "#{prefix}[]", out) }
        out << "#{prefix}[]" unless prefix.empty? || reply.any?
      else
        out << prefix unless prefix.empty?
      end
      out
    end
    private_class_method :collect

    # What a run saw: the paths of every raw reply, per provider and model (the model that served the call).
    class Observed
      def initialize = @seen = Hash.new { |hash, key| hash[key] = Set.new }

      def add(response)
        return if response.raw.blank?

        key = [ response.provider.to_s, (response.model || response.requested_model).to_s ]
        response.raw.compact.each { |reply| @seen[key].merge(Eval::Fields.paths(reply)) }
      end

      def empty? = @seen.empty?
      def each(&block) = @seen.map { |(provider, model), paths| [ provider, model, paths.to_a.sort ] }.each(&block)
    end

    # test/ai/baselines/shapes.jsonl: append-only, one line each time a model showed fields the provider had not shown before.
    # Read it with `git log -p` to see when each field first appeared.
    class Baseline
      def initialize(dir) = @path = File.join(dir.to_s, "shapes.jsonl")
      attr_reader :path

      def lines
        return [] unless File.exist?(path)

        File.readlines(path).filter_map { |line| JSON.parse(line) rescue nil }
      end

      def known(provider) = lines.select { |line| line["provider"] == provider }.flat_map { |line| line["paths"] }.to_set
      def known_for(provider, model) = lines.select { |line| line["provider"] == provider && line["model"] == model }.flat_map { |line| line["paths"] }.to_set
      def provider?(provider) = lines.any? { |line| line["provider"] == provider }

      def record(provider:, model:, paths:, added:, note: nil)
        FileUtils.mkdir_p(File.dirname(path))
        File.open(path, "a") { |file| file.puts JSON.generate(at: Time.now.utc.iso8601, provider: provider, model: model, paths: paths, added: added, note: note.presence) }
      end
    end

    Finding = Data.define(:provider, :model, :paths, :added, :first)

    # The check: what is new against the baseline, and (when asked) writing it down. `failed?` is true when a provider that
    # has a baseline sent fields it never has: that is the thing to look at. With no baseline there is nothing to compare, so
    # it only says so.
    class Review
      attr_reader :findings, :recorded

      def initialize(observed, baseline, record: false, note: nil)
        @baseline = baseline
        @recorded = record
        @findings = observed.each.map do |provider, model, paths|
          first = !baseline.provider?(provider)
          Finding.new(provider: provider, model: model, paths: paths, added: paths - baseline.known(provider).to_a, first: first)
        end
        @findings.each { |f| baseline.record(provider: f.provider, model: f.model, paths: f.paths, added: f.added, note: note) if record && write?(f) }
      end

      def empty? = @findings.empty?
      def failed? = !recorded && @findings.any? { |f| !f.first && f.added.any? }

      def to_s
        lines = [ "Fields the provider sent (shape only, from the raw replies)" ]
        @findings.each do |f|
          lines << "  #{f.provider} #{f.model}: #{f.paths.size} fields" + (f.first ? ", no baseline yet" : (f.added.any? ? ", #{f.added.size} NEW" : ", nothing new"))
          f.added.each { |path| lines << "    + #{path}" } unless f.first
        end
        lines << (recorded ? "  Recorded in #{@baseline.path}." : "  Review the new fields: does your app need them? Then run again with BASELINE=1 (NOTE=\"why\") to record them in #{@baseline.path}.") if @findings.any? { |f| f.first || f.added.any? }
        lines.join("\n")
      end

      private

      # A line is written when it says something: a model the baseline has not seen, or fields it has not seen.
      def write?(finding) = finding.added.any? || @baseline.known_for(finding.provider, finding.model).empty?
    end
  end
end
