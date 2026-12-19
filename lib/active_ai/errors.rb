module ActiveAI
  class Error < StandardError; end

  # The model's output stopped at the token limit while it was writing a tool call, so the call is incomplete (its arguments cut off) and was not run.
  # Without this the cut-off call reached the tool as empty arguments and the model was told "invalid arguments", over and over.
  class OutputTruncatedError < Error; end

  # Raised when a provider gem raises — wraps provider-specific errors so callers
  # don't need to rescue Anthropic::Error, OpenAI::Error, etc. separately.
  #
  # For an HTTP error the provider's own explanation is kept, never reduced to "status 400":
  #
  #   error.message           # => "OpenAI: HTTP 400 (invalid_request_error/unsupported_parameter) [param: max_tokens]: Unsupported ..."
  #   error.status            # => 400   (nil when no HTTP response came back: timeout, refused connection)
  #   error.provider_message  # => "Unsupported parameter: ..." (the provider's text alone, key-redacted and truncated)
  #   error.type / code / param
  #
  # The original exception is still available as `cause`.
  class ProviderError < Error
    # Whether the request left this machine, for a failure that ended a call:
    #   :not_sent          nothing was written (refused connection, DNS, TLS handshake, waiting for a pooled connection)
    #   :sent_no_response  the request may have been written and no HTTP status came back (read timeout, reset, a stream cut off)
    #   :responded         an HTTP status came back
    # Anything the provider code cannot place is :sent_no_response, never :not_sent: a wrong :not_sent is a double charge.
    PHASES = %i[not_sent sent_no_response responded].freeze

    attr_reader :status, :provider_message, :type, :code, :param, :phase, :retry_after, :provider_request_id,
                :usage, :idempotency

    def initialize(msg = nil, cause: nil, status: nil, provider_message: nil, type: nil, code: nil, param: nil,
                   phase: nil, retry_after: nil, provider_request_id: nil, usage: nil, idempotency: nil,
                   timeout: false, redacted: false, cause_withheld: false, source: nil)
      super(msg)
      raise ArgumentError, "phase must be one of #{PHASES.inspect}, got #{phase.inspect}" if phase && !PHASES.include?(phase)

      @cause = cause
      @status = status
      @provider_message = provider_message
      @type = type
      @code = code
      @param = param
      @phase = phase || (status ? :responded : nil)
      @retry_after = retry_after
      @provider_request_id = provider_request_id
      @usage = usage
      @idempotency = idempotency
      @timeout = timeout
      @redacted = redacted
      @cause_withheld = cause_withheld || redacted
      @source = source
      @extra_requests = 0
    end

    # The class name of the SDK exception this was made from, e.g. "Anthropic::Errors::RateLimitError", kept even when the exception itself is not.
    attr_reader :source

    # Requests ActiveAI sent for this call beyond the one asked for (OpenAI's re-send to read a cut-off error body). The SDK's own
    # retries are not counted: max_retries: 0 is how to rule them out.
    attr_accessor :extra_requests

    # True when the original exception is not attached as `cause`: with redaction on, or with a key given for the call. The
    # original's message and body carry whatever the provider said, which can quote the prompt or echo the key.
    def cause_withheld? = @cause_withheld

    # The exception this one was raised from, unless it was withheld (see cause_withheld?).
    def cause = @cause.nil? ? super : @cause

    def network? = status.nil?
    def rate_limited? = status == 429
    def authentication_failed? = [ 401, 403 ].include?(status)

    # The failure was a timeout (the provider took too long, or the wait for a connection did).
    def timeout? = @timeout

    # The provider's own text (and the original exception) were withheld because content redaction was on.
    def redacted? = @redacted

    # Tokens the provider reported for this failed call, as a Hash like Response#usage, or nil when it reported none.
    # nil means unknown. It does not mean zero: a stream that broke after the provider began work may have been billed.
    def usage_known? = !usage.nil?

    # Safe to send the same request again. A throttled call and a provider-side failure are; a call that never left this
    # machine is. A request that may have been written and got no answer is not, because it may already be billed,
    # unless the caller supplied an idempotency key the provider honors (idempotency == :sent). An error built by hand
    # with no phase keeps the old rule: no status means worth another try.
    def retryable?
      return true if rate_limited? || status.to_i >= 500
      return false if status

      case phase
      when :not_sent then true
      when :sent_no_response then idempotency == :sent
      else network?
      end
    end
  end

  # The call ran past the deadline it was given (ActiveAI.generate deadline:, or Agent#with_call_options). Raised before a
  # request is sent when no time is left (phase :not_sent), and when a request timed out because the deadline cut it short.
  class DeadlineExceeded < ProviderError
    attr_reader :deadline

    def initialize(msg = nil, deadline: nil, **fields)
      super(msg || "ActiveAI: the call passed its #{deadline}s deadline", timeout: true, **fields)
      @deadline = deadline
    end
  end

  class ConfigurationError < Error; end

  # Raised by Agent#complete_structured when the model's answer is not the JSON it was asked for.
  # The raw text is kept so the caller can log or show it.
  class StructuredOutputError < Error
    attr_reader :raw

    def initialize(msg = nil, raw: nil)
      super(msg)
      @raw = raw
    end
  end
  class MissingPromptError < Error; end

  # Raised when the agentic tool loop exceeds MAX_TOOL_ITERATIONS.
  # This prevents an infinite loop when a model keeps requesting tool calls
  # without ever producing a final text response.
  # Increase ActiveAI::Agent::Base::MAX_TOOL_ITERATIONS if an agent legitimately needs more turns.
  class ToolLoopError < Error; end

  module Tools
    # Raised when a built-in tool is used but its required configuration is absent.
    # Callers provide the full message: raise ActiveAI::Tools::NotConfiguredError, "WebSearch requires..."
    class NotConfiguredError < Error; end
  end
end
