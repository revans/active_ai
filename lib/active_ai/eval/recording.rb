require "digest"
require "json"

module ActiveAI
  # What an eval run left behind, read back so its answers can be scored again without calling the model (REPLAY=1).
  # The file is append-only JSONL, one line per eval per variant; for a replay the newest line wins.
  class Eval::Recording
    # Replay is only honest while the request is the one that was recorded. This is the digest of the first request an agent would
    # send (model, system prompt, messages, tools, options), or nil for an agent that does not build one (a test double).
    # It cannot see a tool whose behavior changed: a replay scores the recorded answers, it does not re-run tools.
    def self.fingerprint(agent)
      return unless agent.respond_to?(:build_params, true)

      Digest::SHA256.hexdigest(ActiveSupport::JSON.encode(agent.send(:build_params)))
    end

    def initialize(path) = @path = path.to_s

    def find(eval:, variant: nil)
      return unless File.exist?(@path)

      File.readlines(@path).reverse_each do |line|
        recorded = begin
          JSON.parse(line)
        rescue JSON::ParserError
          next
        end
        return recorded if recorded["eval"] == eval && recorded["variant"] == variant
      end
      nil
    end
  end
end
