require "digest"
require "json"

module ActiveAI
  # A fingerprint of what a call asks the model, stable across processes and key order, so a ledger can check that two
  # calls sent the same thing without storing it. It covers the system prompt, skills, source files, messages, tools,
  # output limit, effort, response schema and provider options. It does not cover the key, the retry or timeout settings,
  # or which provider answered.
  module RequestDigest
    COVERS = %i[model system skills source_files messages tools max_tokens effort response_schema options cacheable].freeze

    def self.of(canonical)
      "sha256:#{Digest::SHA256.hexdigest(JSON.generate(normalize(canonical.to_h.slice(*COVERS))))}"
    end

    # Hashes with their keys sorted and as strings, objects as their JSON form: the same request gives the same bytes.
    def self.normalize(value)
      case value
      when Hash then value.map { |key, inner| [ key.to_s, normalize(inner) ] }.sort_by(&:first).to_h
      when Array then value.map { |inner| normalize(inner) }
      when Symbol then value.to_s
      when String, Numeric, true, false, nil then value
      else
        if value.respond_to?(:name) && value.respond_to?(:content) then normalize(name: value.name, content: value.content)
        elsif value.respond_to?(:to_h) && !value.is_a?(Struct) then normalize(value.to_h)
        else normalize(value.as_json)
        end
      end
    end
  end
end
