require "test_helper"
require "active_ai/eval"

# Real Founder Row prompts, read from that repo (not copied) so the eval tests what ships. The HTML header is stripped as Founder Row does.
module EvalPrompts
  ROOT = File.expand_path("~/Work/mrgrampz-marketplace/founder-row/founder_row/app/ai/prompts")

  def self.read(name) = File.read(File.join(ROOT, "#{name}.md")).sub(/\A<!--.*?-->\s*/m, "")
end
