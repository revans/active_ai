namespace :ai do
  desc "Run ActiveAI evals (test/evals/**/*_eval.rb). Plans only unless RUN=1: real calls cost money. " \
       "REPLAY=1 scores the last recorded answers again with no model call. Options: FILES=glob,glob  ONLY=text (class or eval name)  EVAL_PROVIDER=openai  EVAL_MODEL=...  " \
       "Compare: PROVIDERS=anthropic:claude-haiku-5-5,openai  VERSIONS=v1,v2"
  task eval: :environment do
    require "active_ai/eval"
    # An eval file that requires the app's test_helper calls Minitest.autorun, which would run every eval a second time at exit
    # (a second bill) or print skips after a plan. This task is the one place that runs them, so autorun does nothing here.
    Minitest.define_singleton_method(:autorun) { }
    test_dir = Rails.root.join("test").to_s
    $LOAD_PATH.unshift(test_dir) unless $LOAD_PATH.include?(test_dir)

    patterns = ENV.fetch("FILES", Rails.root.join("test/evals/**/*_eval.rb").to_s).split(",").map(&:strip)
    files = patterns.flat_map { |pattern| Dir[pattern] }.map { |file| File.expand_path(file) }.uniq.sort
    abort "No evals found for #{patterns.join(', ')}. Write them in test/evals/*_eval.rb or point FILES= at them." if files.empty?
    files.each { |file| require file }

    ActiveAI::Eval.variants = ActiveAI::Eval::Variant.parse(providers: ENV["PROVIDERS"], versions: ENV["VERSIONS"])
    ActiveAI::Eval.reset_scorecard
    ActiveAI::Eval.reset_observed
    ActiveAI::Eval.reset_spent
    ActiveAI::Eval.reset_measured
    plan = ActiveAI::Eval::Plan.new(ActiveAI::Eval.defined_classes, only: ENV["ONLY"], variants: ActiveAI::Eval.variants)
    puts plan
    abort "\nNo evals matched#{" ONLY=#{plan.only}" if plan.only}." if plan.empty?
    abort "\nNot comparing:\n  #{plan.missing_versions.join("\n  ")}" if plan.missing_versions.any?

    unless ActiveAI::Eval.runnable?
      puts "\nNothing was sent. Re-run with RUN=1 to make these calls, or REPLAY=1 to score the last recording."
      next
    end

    abort "\nNot running: no API key for #{plan.missing_keys.join(', ')}. Add active_ai.<provider>_api_key with `bin/rails credentials:edit`, " \
          "or limit PROVIDERS / EVAL_PROVIDER." unless plan.key_found?

    puts
    passed = Minitest.run([ "-v", *(plan.name_filter ? [ "-n", plan.name_filter ] : []) ])
    puts "\n#{ActiveAI::Eval.scorecard}" unless ActiveAI::Eval.scorecard.empty?
    puts "\n#{ActiveAI::Eval.spent.to_s(prices: ActiveAI::Eval.prices, replay: ActiveAI::Eval.replay?)}" unless ActiveAI::Eval.spent.empty?
    puts "\nEach run is recorded in #{ActiveAI::Eval.record_path}" unless ActiveAI::Eval.replay?
    rates = ActiveAI::Eval::Passrates::Review.new(ActiveAI::Eval.measured, ActiveAI::Eval.passrates, record: ENV["BASELINE"] == "1", note: ENV["NOTE"],
                                                  comparing: ActiveAI::Eval.variants.present?, replaying: ActiveAI::Eval.replay?)
    puts "\n#{rates}" unless rates.empty?
    fields = ActiveAI::Eval::Fields::Review.new(ActiveAI::Eval.observed, ActiveAI::Eval.baseline, record: ENV["BASELINE"] == "1", note: ENV["NOTE"])
    puts "\n#{fields}" unless fields.empty?
    exit(1) unless passed && !fields.failed? && !rates.failed?
  end
end
