require "test_helper"

# What ActiveAI::Provider::Failure makes of the exceptions an SDK raises: did the request leave, was it a timeout, how long
# to wait, which request. The rule under test: unknown means sent, because a wrong :not_sent is a double charge.
class FailureTest < ActiveSupport::TestCase
  Failure = ActiveAI::Provider::Failure

  # An exception carrying another as its cause, the way an SDK raises one from a rescue.
  def with_cause(error, cause)
    raise cause
  rescue StandardError
    begin
      raise error
    rescue StandardError => raised
      raised
    end
  end

  def phase_for(*causes, status: nil)
    error = causes.reverse.reduce(nil) { |inner, cause| inner ? with_cause(cause, inner) : cause }
    Failure.facts(error, status: status, headers: {})[:phase]
  end

  # ── phase: the table ──────────────────────────────────────────────────────
  NOT_SENT = {
    "a refused connection"         => -> { Errno::ECONNREFUSED.new("connect(2)") },
    "a DNS failure"                => -> { SocketError.new("getaddrinfo: Name or service not known") },
    "an open timeout"              => -> { Net::OpenTimeout.new("execution expired") },
    "an unreachable host"          => -> { Errno::EHOSTUNREACH.new },
    "an unreachable network"       => -> { Errno::ENETUNREACH.new },
    "a TLS handshake failure"      => -> { OpenSSL::SSL::SSLError.new("SSL_connect returned=1 errno=0 state=error: certificate verify failed") },
    "a TLS version mismatch"       => -> { OpenSSL::SSL::SSLError.new("SSL_connect returned=1 errno=0: wrong version number") }
  }.freeze

  SENT = {
    "a read timeout"               => -> { Net::ReadTimeout.new("Net::ReadTimeout") },
    "a write timeout"              => -> { Net::WriteTimeout.new("Net::WriteTimeout") },
    "a reset connection"           => -> { Errno::ECONNRESET.new },
    "a broken pipe"                => -> { Errno::EPIPE.new },
    "an end of stream"             => -> { EOFError.new("end of file reached") },
    "an IO error"                  => -> { IOError.new("closed stream") },
    "a connection timed out"       => -> { Errno::ETIMEDOUT.new },
    "a TLS error mid-connection"   => -> { OpenSSL::SSL::SSLError.new("SSL_read: unexpected eof while reading") },
    "a bare Timeout::Error"        => -> { Timeout::Error.new("execution expired") },
    "something nobody has heard of" => -> { RuntimeError.new("mystery") }
  }.freeze

  NOT_SENT.each do |name, build|
    test "#{name} never left the machine: not_sent" do
      assert_equal :not_sent, phase_for(StandardError.new("wrapper"), build.call)
    end
  end

  SENT.each do |name, build|
    test "#{name} may have been written: sent_no_response" do
      assert_equal :sent_no_response, phase_for(StandardError.new("wrapper"), build.call)
    end
  end

  test "a read timeout is never not_sent, whatever else is on the chain" do
    assert_equal :sent_no_response, phase_for(StandardError.new("w"), Errno::ECONNREFUSED.new, Net::ReadTimeout.new)
    assert_equal :sent_no_response, phase_for(StandardError.new("w"), Net::ReadTimeout.new, Errno::ECONNREFUSED.new)
  end

  test "a wrapper with no cause at all cannot be placed, so it counts as sent" do
    assert_equal :sent_no_response, phase_for(StandardError.new("Connection error."))
  end

  test "Faraday keeps the original as wrapped_exception, and that is read as a cause" do
    refused = Faraday::ConnectionFailed.new(Errno::ECONNREFUSED.new("connect(2)"))
    reset   = Faraday::ConnectionFailed.new(Errno::ECONNRESET.new)
    assert_equal :not_sent, Failure.facts(refused, status: nil, headers: {})[:phase]
    assert_equal :sent_no_response, Failure.facts(reset, status: nil, headers: {})[:phase]
  end

  test "a response with a status is responded, whatever the chain says" do
    assert_equal :responded, phase_for(Errno::ECONNREFUSED.new, status: 503)
  end

  test "a cause chain that loops back on itself does not loop forever" do
    a = StandardError.new("a")
    b = StandardError.new("b")
    a.define_singleton_method(:cause) { b }
    b.define_singleton_method(:cause) { a }
    assert_equal 2, Failure.chain(a).size
  end

  # ── timeout? ──────────────────────────────────────────────────────────────
  test "timeouts are recognized across the chain, and a refused connection is not one" do
    assert Failure.facts(with_cause(StandardError.new("w"), Net::ReadTimeout.new), status: nil, headers: {})[:timeout]
    assert Failure.facts(with_cause(StandardError.new("w"), Net::OpenTimeout.new), status: nil, headers: {})[:timeout]
    assert Failure.facts(Faraday::TimeoutError.new("slow"), status: nil, headers: {})[:timeout]
    refute Failure.facts(Faraday::ConnectionFailed.new(Errno::ECONNREFUSED.new), status: nil, headers: {})[:timeout]
    refute Failure.facts(StandardError.new("x"), status: 500, headers: {})[:timeout]
  end

  # ── retry_after ───────────────────────────────────────────────────────────
  test "Retry-After in seconds is read as whole seconds" do
    assert_equal 7, Failure.retry_after("retry-after" => "7")
    assert_equal 8, Failure.retry_after("retry-after" => "7.2")
    assert_equal 0, Failure.retry_after("retry-after" => "0")
  end

  test "Retry-After as an HTTP date is the whole seconds until then" do
    soon = (Time.now + 30).httpdate
    assert_includes 29..31, Failure.retry_after("retry-after" => soon)
  end

  test "retry-after-ms is used when Retry-After is absent or unusable" do
    assert_equal 2, Failure.retry_after("retry-after-ms" => "1500")
    assert_equal 2, Failure.retry_after("retry-after" => "soon", "retry-after-ms" => "1500")
  end

  test "Retry-After wins over retry-after-ms when both are good" do
    assert_equal 7, Failure.retry_after("retry-after" => "7", "retry-after-ms" => "1500")
  end

  test "no header, a malformed one, a negative one and a past date are nil" do
    [ {}, { "retry-after" => "" }, { "retry-after" => "soon" }, { "retry-after" => "-5" }, { "retry-after" => "7 seconds" },
      { "retry-after" => (Time.now - 3600).httpdate }, { "retry-after" => "1e3" }, { "retry-after" => "NaN" } ].each do |headers|
      assert_nil Failure.retry_after(headers), headers.inspect
    end
  end

  test "more than a day is nil, because a ledger honors only a wait it can believe" do
    assert_equal 86_400, Failure.retry_after("retry-after" => "86400")
    assert_nil Failure.retry_after("retry-after" => "86401")
    assert_nil Failure.retry_after("retry-after" => "99999999999999999999")
  end

  test "headers are read from either SDK's error, with any capitalization" do
    anthropic_like = Struct.new(:headers).new({ "Retry-After" => "4", "Request-Id" => "req_1" })
    assert_equal({ "retry-after" => "4", "request-id" => "req_1" }, Failure.headers_of(anthropic_like))
    faraday = Faraday::TooManyRequestsError.new("slow", { status: 429, headers: { "Retry-After" => "9", "X-Request-Id" => "req_2" } })
    assert_equal "9", Failure.headers_of(faraday)["retry-after"]
    assert_equal "req_2", Failure.request_id(Failure.headers_of(faraday))
  end

  test "an error with no headers, or headers that are not a Hash, gives an empty Hash" do
    assert_equal({}, Failure.headers_of(StandardError.new("x")))
    assert_equal({}, Failure.headers_of(Struct.new(:headers).new("not a hash")))
    assert_equal({}, Failure.headers_of(Struct.new(:headers).new(nil)))
  end

  test "an array-valued header is read by its first value" do
    assert_equal 3, Failure.retry_after(Failure.headers_of(Struct.new(:headers).new({ "retry-after" => [ "3", "9" ] })))
  end

  # ── request id ────────────────────────────────────────────────────────────
  test "the request id comes from request-id (Anthropic) or x-request-id (OpenAI, xAI), and is capped" do
    assert_equal "req_a", Failure.request_id("request-id" => "req_a")
    assert_equal "req_b", Failure.request_id("x-request-id" => "req_b")
    assert_nil Failure.request_id({})
    assert_equal 200, Failure.request_id("request-id" => "x" * 5000).length
  end
end

class ProviderErrorTest < ActiveSupport::TestCase
  test "a status means the request was answered" do
    assert_equal :responded, ActiveAI::ProviderError.new("x", status: 500).phase
  end

  test "an error built with no phase and no status has no phase and keeps the old retry rule" do
    error = ActiveAI::ProviderError.new("x")
    assert_nil error.phase
    assert error.network?
    assert error.retryable?
  end

  test "a phase must be one of the three" do
    assert_raises(ArgumentError) { ActiveAI::ProviderError.new("x", phase: :maybe) }
  end

  test "not_sent is retryable; sent_no_response is not, unless an idempotency key the provider honors went with it" do
    assert ActiveAI::ProviderError.new("x", phase: :not_sent).retryable?
    refute ActiveAI::ProviderError.new("x", phase: :sent_no_response).retryable?
    refute ActiveAI::ProviderError.new("x", phase: :sent_no_response, idempotency: :unsupported).retryable?
    assert ActiveAI::ProviderError.new("x", phase: :sent_no_response, idempotency: :sent).retryable?
  end

  test "throttled and provider-side failures stay retryable; client errors do not" do
    assert ActiveAI::ProviderError.new("x", status: 429).retryable?
    assert ActiveAI::ProviderError.new("x", status: 503).retryable?
    refute ActiveAI::ProviderError.new("x", status: 400).retryable?
    refute ActiveAI::ProviderError.new("x", status: 401).retryable?
  end

  test "unknown usage is nil, known usage says so" do
    refute ActiveAI::ProviderError.new("x").usage_known?
    assert ActiveAI::ProviderError.new("x", usage: { input_tokens: 5 }).usage_known?
  end

  test "a deadline error is a timeout, a ProviderError, and says its deadline" do
    error = ActiveAI::DeadlineExceeded.new(deadline: 30, phase: :not_sent)
    assert_kind_of ActiveAI::ProviderError, error
    assert error.timeout?
    assert_equal 30, error.deadline
    assert_includes error.message, "30"
    assert error.retryable?
  end
end
