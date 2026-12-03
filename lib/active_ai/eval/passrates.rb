require "json"
require "fileutils"

module ActiveAI
  # Pass rates over time. Each `BASELINE=1` run appends what every eval scored to test/ai/baselines/passrates.jsonl (commit it:
  # `git log -p` is the history), and every run is compared with the line before. A model answers differently each time, so a
  # change only counts as one when it is bigger than chance: with 5 runs a drop from 5/5 to 3/5 is usually noise, and this says so.
  module Eval::Passrates
    ALPHA = 0.05

    # Two-sided Fisher's exact test: how likely a gap at least this big is if both sets of runs came from the same pass rate.
    # Exact (no normal approximation), so it holds at 3 to 10 runs. a of n1 passed before, b of n2 passed now. Returns a Rational.
    def self.fisher(a, n1, b, n2)
      total = n1 + n2
      passed = a + b
      choose = ->(n, k) { k.between?(0, n) ? (1..k).reduce(1) { |product, i| product * (n - k + i) / i } : 0 }
      denominator = choose.(total, n2)
      chance = ->(x) { Rational(choose.(passed, x) * choose.(total - passed, n2 - x), denominator) }
      observed = chance.(b)
      (0..n2).map { |x| chance.(x) }.select { |p| p <= observed }.sum
    end

    # The highest number of passes out of n2 that would still register as a drop from a of n1, or nil when no result at n2 runs could.
    def self.highest_visible_drop(a, n1, n2)
      (0...n2).select { |b| b.fdiv(n2) < a.fdiv(n1) && fisher(a, n1, b, n2) < ALPHA }.max
    end

    # One eval under one variant and model, scored this run.
    Measure = Data.define(:eval, :variant, :model, :passed, :answered, :no_answer, :requests) do
      def key = [ eval, variant, model ]
      def rate = answered.zero? ? nil : passed.fdiv(answered)
    end

    class Measured
      def initialize = @measures = []
      def add(measure) = (@measures << measure)
      def empty? = @measures.empty?
      def each(&block) = @measures.each(&block)
    end

    class Baseline
      def initialize(dir) = @path = File.join(dir.to_s, "passrates.jsonl")
      attr_reader :path

      def lines
        return [] unless File.exist?(path)

        File.readlines(path).filter_map { |line| JSON.parse(line) rescue nil }
      end

      def history(measure) = lines.select { |line| [ line["eval"], line["variant"], line["model"] ] == measure.key }

      def record(measure, note: nil)
        FileUtils.mkdir_p(File.dirname(path))
        File.open(path, "a") do |file|
          file.puts JSON.generate(at: Time.now.utc.iso8601, eval: measure.eval, variant: measure.variant, model: measure.model, passed: measure.passed,
                                  answered: measure.answered, no_answer: measure.no_answer, requests: measure.requests, note: note.presence)
        end
      end
    end

    Verdict = Data.define(:measure, :before, :p, :kind) # kind: :first, :same, :regression, :improvement, :noise, :none

    # Compares this run with the newest earlier line for each eval, and (when asked) appends this run. `failed?` is a drop
    # bigger than chance; a comparison (variants) only reports.
    class Review
      attr_reader :verdicts

      def initialize(measured, baseline, record: false, note: nil, comparing: false, replaying: false)
        @baseline = baseline
        @replaying = replaying
        @record = record && !replaying # a replay re-scores old answers: it is not a new measurement, so it is never written down
        @comparing = comparing
        @verdicts = []
        measured.each do |measure|
          earlier = baseline.history(measure)
          @verdicts << judge(measure, earlier.last, earlier)
          baseline.record(measure, note: note) if @record && measure.answered.positive?
        end
      end

      def empty? = @verdicts.empty?
      def failed? = !@record && !@comparing && @verdicts.any? { |verdict| verdict.kind == :regression }

      def to_s
        lines = [ "Pass rates against the last baseline (Fisher's exact test, #{(ALPHA * 100).round}% level)" ]
        @verdicts.each { |verdict| lines.concat(describe(verdict)) }
        lines << "  \"Within noise\" means these runs cannot tell the two apart, not that nothing changed. More runs see smaller changes."
        if @verdicts.any? { |v| v.measure.answered.positive? }
          lines << if @replaying then "  A replay is not a new measurement, so it is never recorded. Record with RUN=1 BASELINE=1."
          elsif @record then "  Recorded in #{@baseline.path}."
          else "  Run again with BASELINE=1 (NOTE=\"why\") to record these pass rates in #{@baseline.path}."
          end
        end
        lines.join("\n")
      end

      private

      def judge(measure, last, earlier)
        return Verdict.new(measure: measure, before: nil, p: nil, kind: :none) if measure.answered.zero?
        return Verdict.new(measure: measure, before: nil, p: nil, kind: :first) unless last

        p = Eval::Passrates.fisher(last["passed"], last["answered"], measure.passed, measure.answered)
        kind = if p >= ALPHA then :noise
        elsif measure.rate < last["passed"].fdiv(last["answered"]) then :regression
        else :improvement
        end
        Verdict.new(measure: measure, before: [ last, earlier ], p: p.to_f, kind: kind)
      end

      def label(measure) = "#{measure.eval}#{" [#{measure.variant}]" if measure.variant}"
      def share(passed, answered) = "#{passed}/#{answered} (#{(passed.fdiv(answered) * 100).round}%)"

      def describe(verdict)
        measure = verdict.measure
        return [ "  #{label(measure)}: no answered runs, nothing to compare" ] if verdict.kind == :none
        return [ "  #{label(measure)}: #{share(measure.passed, measure.answered)}, no earlier baseline" ] if verdict.kind == :first

        last, earlier = verdict.before
        same = if last["requests"].blank? || measure.requests.empty? then "request not fingerprinted"
        elsif last["requests"].sort == measure.requests.sort then "same request"
        else "the request changed since then"
        end
        head = "  #{label(measure)}: #{share(measure.passed, measure.answered)} now, #{share(last['passed'], last['answered'])} on #{last['at'].to_s[0, 10]}"
        word = { noise: "within noise at #{measure.answered} runs", regression: "REGRESSION", improvement: "improvement" }.fetch(verdict.kind)
        out = [ "#{head}: #{word} (p=#{format('%.3f', verdict.p)}; #{same})" ]
        if verdict.kind == :noise
          visible = Eval::Passrates.highest_visible_drop(last["passed"], last["answered"], measure.answered)
          out << (visible ? "    a drop would register at #{visible}/#{measure.answered} or lower" : "    no result at #{measure.answered} runs could register a drop from #{share(last['passed'], last['answered'])}")
        end
        trail = earlier[0...-1].last(3).map { |line| "#{line['passed']}/#{line['answered']}" }
        out << "    earlier: #{trail.join(', ')}" if trail.any?
        out
      end
    end
  end
end
