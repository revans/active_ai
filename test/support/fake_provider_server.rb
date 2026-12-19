require "socket"
require "json"

# A real HTTP server on 127.0.0.1 that plays a provider, so a test exercises the real SDK, the real socket and the real
# failure modes (a refused connection, a read that never answers, a connection reset in the middle of a stream) instead of
# a stub that returns what the test hopes for. Nothing here leaves the machine.
#
#   server = FakeProviderServer.new(
#     FakeProviderServer.json(500, error: "boom"),     # first request
#     FakeProviderServer.json(200, ok: true)           # second, and every one after it
#   )
#   server.url             # => "http://127.0.0.1:54321"
#   server.requests        # => [Request(method:, path:, headers:, body:)] in arrival order
#   server.close
#
# Each script step is a lambda taking the Request and returning an action, or an action itself:
#   FakeProviderServer.json(status, body, headers = {})   a complete JSON answer
#   FakeProviderServer.sse(*events, then: :close)         a text/event-stream answer; then: :close, :reset (RST) or :hang
#   FakeProviderServer.hang                               read the request and never answer
#   FakeProviderServer.reset                              read the request and reset the connection
#   FakeProviderServer.garbage                            answer plain text the moment a client connects (a TLS client fails its handshake)
class FakeProviderServer
  Request = Struct.new(:method, :path, :headers, :body, keyword_init: true) do
    def json = JSON.parse(body)
  end

  attr_reader :requests

  def self.json(status, body = {}, headers = {}) = { kind: :json, status: status, body: body, headers: headers }
  def self.sse(*events, then: :close) = { kind: :sse, events: events, then: binding.local_variable_get(:then) }
  def self.hang = { kind: :hang }
  def self.reset = { kind: :reset }
  # Answer with plain-text garbage the moment a client connects, before it has said anything: what a TLS client sees from a plain-HTTP server.
  def self.garbage = { kind: :garbage }

  # A port nothing listens on, for a refused connection.
  def self.closed_port
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    server.close
    port
  end

  def initialize(*script)
    @script   = script.empty? ? [ self.class.json(200) ] : script
    @requests = []
    @lock     = Mutex.new
    @sockets  = []
    @server   = TCPServer.new("127.0.0.1", 0)
    @thread   = Thread.new { accept_loop }
  end

  def port = @server.addr[1]
  def url = "http://127.0.0.1:#{port}"

  def close
    @thread.kill
    @server.close unless @server.closed?
    @lock.synchronize { @sockets.each { |socket| socket.close unless socket.closed? } }
  end

  private

  def accept_loop
    loop do
      socket = @server.accept
      @lock.synchronize { @sockets << socket }
      Thread.new(socket) { |connection| serve(connection) }
    end
  rescue IOError, Errno::EBADF
    nil
  end

  def serve(socket)
    if @script.first.is_a?(Hash) && @script.first[:kind] == :garbage
      @lock.synchronize { @requests << Request.new(method: "CONNECT", path: "", headers: {}, body: "") }
      socket.write("HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\nnot tls\r\n")
      return
    end
    request = read_request(socket)
    return unless request

    index  = @lock.synchronize { @requests << request; @requests.size - 1 }
    step   = @script[[ index, @script.size - 1 ].min]
    action = step.respond_to?(:call) ? step.call(request) : step
    respond(socket, action)
  rescue IOError, SystemCallError
    nil
  ensure
    socket.close unless socket.closed?
  end

  def read_request(socket)
    line = socket.gets or return nil
    method, path, = line.split(" ")
    headers = {}
    while (header = socket.gets) && header != "\r\n"
      name, value = header.split(":", 2)
      headers[name.downcase] = value.to_s.strip
    end
    body = headers["content-length"] ? socket.read(headers["content-length"].to_i).to_s : read_chunked(socket)
    Request.new(method: method, path: path, headers: headers, body: body)
  end

  def read_chunked(socket)
    body = +""
    while (size_line = socket.gets)
      size = size_line.strip.to_i(16)
      break if size.zero?

      body << socket.read(size)
      socket.read(2)
    end
    body
  end

  def respond(socket, action)
    case action[:kind]
    when :json
      payload = action[:body].is_a?(String) ? action[:body] : JSON.generate(action[:body])
      head = { "Content-Type" => "application/json", "Content-Length" => payload.bytesize, "Connection" => "close" }.merge(action[:headers])
      socket.write("HTTP/1.1 #{action[:status]} OK\r\n#{head.map { |k, v| "#{k}: #{v}" }.join("\r\n")}\r\n\r\n#{payload}")
    when :sse
      socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
      action[:events].each { |event| socket.write(event); socket.flush; sleep 0.01 }
      finish(socket, action[:then])
    when :hang
      sleep
    when :trickle
      # A stream that keeps sending a chunk every 100 ms and never finishes: each chunk is in time, the whole is not.
      socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
      loop { socket.write(": still here\n\n"); socket.flush; sleep 0.1 }
    when :reset
      reset_connection(socket)
    end
  end

  def finish(socket, how)
    case how
    when :reset then reset_connection(socket)
    when :hang then sleep
    end
  end

  # A TCP reset: the client sees ECONNRESET, not a clean end of stream.
  def reset_connection(socket)
    socket.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [ 1, 0 ].pack("ii"))
    socket.close
  end
end

# The wire formats the three providers speak, as server-sent events, for the fake server to play.
module FakeProviderStreams
  module_function

  def anthropic(text: "ok", input: 12, output: 4, model: "claude-haiku-5-5")
    events = anthropic_events(text: text, input: input, output: output, model: model)
    events.join
  end

  def anthropic_events(text: "ok", input: 12, output: 4, model: "claude-haiku-5-5")
    [
      sse("message_start", type: "message_start", message: { id: "msg_test", type: "message", role: "assistant", model: model, content: [], stop_reason: nil, usage: { input_tokens: input, output_tokens: 1 } }),
      sse("content_block_start", type: "content_block_start", index: 0, content_block: { type: "text", text: "" }),
      sse("content_block_delta", type: "content_block_delta", index: 0, delta: { type: "text_delta", text: text }),
      sse("content_block_stop", type: "content_block_stop", index: 0),
      sse("message_delta", type: "message_delta", delta: { stop_reason: "end_turn", stop_sequence: nil }, usage: { output_tokens: output }),
      sse("message_stop", type: "message_stop")
    ]
  end

  # The events up to and including the first text, for a stream that is cut off before it finishes.
  def anthropic_partial(text: "ok", input: 12, model: "claude-haiku-5-5")
    anthropic_events(text: text, input: input, model: model).first(3)
  end

  def openai_responses(text: "ok", input: 18, output: 4, model: "gpt-5.5")
    item = { type: "message", role: "assistant", content: [ { type: "output_text", text: text } ] }
    response = { id: "resp_test", model: model, status: "completed", output: [ item ], usage: { input_tokens: input, output_tokens: output } }
    [
      data(type: "response.output_text.delta", delta: text),
      data(type: "response.output_item.done", output_index: 0, item: item),
      data(type: "response.completed", response: response)
    ]
  end

  def chat_completions(text: "ok", input: 18, output: 4, model: "grok-3")
    [
      data(id: "chat_test", model: model, choices: [ { index: 0, delta: { content: text }, finish_reason: nil } ]),
      data(id: "chat_test", model: model, choices: [ { index: 0, delta: {}, finish_reason: "stop" } ]),
      data(id: "chat_test", model: model, choices: [], usage: { prompt_tokens: input, completion_tokens: output }),
      "data: [DONE]\n\n"
    ]
  end

  def sse(name, payload) = "event: #{name}\ndata: #{JSON.generate(payload)}\n\n"
  def data(payload) = "data: #{JSON.generate(payload)}\n\n"
end
