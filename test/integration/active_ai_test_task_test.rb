require "test_helper"
require "open3"
require "tmpdir"

# `rake ai:test`: runs the generated, offline tests in test/ai through `bin/rails test`. A stub bin/rails stands in for the app,
# so these tests only check what the task asks of Rails and how it reports the result.
class ActiveAITestTaskTest < ActiveSupport::TestCase
  TASK = File.expand_path("../../lib/tasks/ai_test.rake", __dir__)

  def in_app(with_tests: true, rails_exits: 0)
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "bin"))
      File.write(File.join(dir, "bin/rails"), "#!/bin/sh\necho \"STUB rails $@\"\nexit #{rails_exits}\n")
      File.chmod(0o755, File.join(dir, "bin/rails"))
      FileUtils.mkdir_p(File.join(dir, "test/ai/agents")) if with_tests
      yield dir
    end
  end

  def run_task(dir)
    Open3.capture2e(RbConfig.ruby, "-e", %(require "rake"; load #{TASK.inspect}; Rake::Task["ai:test"].invoke), chdir: dir)
  end

  test "runs only test/ai through bin/rails test" do
    in_app do |dir|
      output, status = run_task(dir)

      assert status.success?, output
      assert_match "STUB rails test test/ai", output
      refute_match "test/evals", output
    end
  end

  test "a failing suite fails the task" do
    in_app(rails_exits: 1) do |dir|
      output, status = run_task(dir)

      refute status.success?, "a red suite must be a red task:\n#{output}"
    end
  end

  test "with no test/ai it says how to get one and does not call rails" do
    in_app(with_tests: false) do |dir|
      output, status = run_task(dir)

      assert status.success?, output
      assert_match "No AI tests yet", output
      assert_match "rails generate active_ai:agent", output
      refute_match "STUB rails", output
    end
  end
end
