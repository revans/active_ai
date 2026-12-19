require "net/http"
require "openssl"
require "socket"
require "time"
require "timeout"

module ActiveAI
  module Provider
    # What an SDK exception tells us about a failed call, in the terms a billing ledger needs: did the request leave this
    # machine, was it a timeout, how long does the provider say to wait, which request was it.
    #
    # The SDKs raise one or two classes for "no response" (Anthropic: APIConnectionError and APITimeoutError; Faraday:
    # ConnectionFailed and TimeoutError), so the class alone cannot say whether the request was written. The original
    # exception can: both SDKs raise from a rescue, so it is on the cause chain (Faraday also keeps it as
    # wrapped_exception). This module reads that chain.
    #
    # The rule is "unknown means sent". :not_sent is claimed only for causes that cannot happen after a byte is written;
    # everything else with no HTTP status is :sent_no_response. A wrong :not_sent is a double charge, a wrong
    # :sent_no_response is only a missed retry.
    module Failure
      # Failures that can only happen before the request is written.
      NOT_SENT = [
        Net::OpenTimeout, Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::EADDRNOTAVAIL, SocketError
      ].freeze
      # A TLS error while the connection is being set up, as opposed to one on a connection already carrying the request.
      HANDSHAKE = /SSL_connect|certificate verify failed|hostname .* does not match|unable to get (local )?issuer|self[- ]signed|unsupported protocol|wrong version number|tlsv1 alert|handshake/i
      # Failures that mean the request was, or may have been, written.
      SENT = [
        Net::ReadTimeout, Net::WriteTimeout, Errno::ECONNRESET, Errno::EPIPE, Errno::ETIMEDOUT, Errno::ECONNABORTED, EOFError, IOError
      ].freeze

      MAX_RETRY_AFTER = 86_400

      module_function

      # { phase:, timeout:, retry_after:, provider_request_id: } for the exception an SDK raised.
      def facts(error, status:, headers:)
        {
          phase:               status ? :responded : phase_of(chain(error)),
          timeout:             status.nil? && timeout?(chain(error)),
          retry_after:         retry_after(headers),
          provider_request_id: request_id(headers)
        }
      end

      # The exception and everything it was raised from, innermost last. Faraday's wrapped_exception counts as a cause.
      def chain(error)
        seen = []
        queue = [ error ]
        until queue.empty?
          current = queue.shift
          next if current.nil? || seen.any? { |other| other.equal?(current) }

          seen << current
          queue << current.cause
          queue << current.wrapped_exception if current.respond_to?(:wrapped_exception)
        end
        seen
      end

      def phase_of(exceptions)
        return :sent_no_response if exceptions.any? { |e| sent?(e) }
        return :not_sent if exceptions.any? { |e| not_sent?(e) }

        :sent_no_response
      end

      def not_sent?(exception)
        return true if NOT_SENT.any? { |klass| exception.is_a?(klass) }
        return true if defined?(::ConnectionPool::TimeoutError) && exception.is_a?(::ConnectionPool::TimeoutError)

        exception.is_a?(OpenSSL::SSL::SSLError) && exception.message.match?(HANDSHAKE)
      end

      def sent?(exception)
        return true if SENT.any? { |klass| exception.is_a?(klass) }
        return true if exception.is_a?(OpenSSL::SSL::SSLError) && !exception.message.match?(HANDSHAKE)

        # A bare Timeout::Error is one we cannot place; OpenTimeout and a pool wait were placed above.
        exception.is_a?(Timeout::Error) && !not_sent?(exception)
      end

      def timeout?(exceptions)
        exceptions.any? do |e|
          e.is_a?(Timeout::Error) || e.is_a?(Errno::ETIMEDOUT) ||
            e.class.name.to_s.match?(/\A(Faraday::TimeoutError|Anthropic::Errors::APITimeoutError)\z/)
        end
      end

      # Response headers as a Hash with lower-case String keys, from whichever SDK's exception.
      def headers_of(error)
        raw = if error.respond_to?(:response) && error.response.is_a?(Hash)
          error.response[:headers]
        elsif error.respond_to?(:headers)
          error.headers
        end
        return {} unless raw.respond_to?(:each_pair)

        raw.each_pair.to_h { |name, value| [ name.to_s.downcase, value.is_a?(Array) ? value.first : value ] }
      rescue StandardError
        {}
      end

      # Whole seconds the provider asked for, from Retry-After (seconds, or an HTTP date) and failing that retry-after-ms.
      # nil when none was sent, when the value is malformed, or when it is outside 0 to one day. The provider's
      # rate-limit reset headers are not read: their formats differ by provider and by limit, so a guess would be wrong.
      def retry_after(headers)
        value = headers["retry-after"].to_s.strip
        seconds = if value.match?(/\A\d+(\.\d+)?\z/)
          value.to_f
        elsif value.present?
          (Time.httpdate(value) - Time.now rescue nil)
        end
        if seconds.nil? && (ms = headers["retry-after-ms"].to_s.strip).match?(/\A\d+(\.\d+)?\z/)
          seconds = ms.to_f / 1000
        end
        return nil if seconds.nil? || seconds.negative? || seconds > MAX_RETRY_AFTER

        seconds.ceil
      end

      # The provider's own id for the request: Anthropic's request-id, or the x-request-id OpenAI and xAI send.
      def request_id(headers)
        (headers["request-id"].presence || headers["x-request-id"].presence)&.to_s&.slice(0, 200)
      end
    end
  end
end
