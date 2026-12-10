require "webrick"
require "webrick/httpproxy"
require "webrick/https"
require "stringio"
require "zlib"

class StubHTTPServer
  attr_reader :requests, :port

  def initialize(enable_compression: false)
    @enable_compression = enable_compression
    base_opts = {
      BindAddress: '127.0.0.1',
      Port: 0,  # Let OS assign an available port
      AccessLog: [],
      Logger: NullLogger.new,
      RequestCallback: method(:record_request),
    }
    @server = create_server(base_opts)
    @requests = []
    @requests_queue = Queue.new
  end

  def create_server(base_opts)
    server = WEBrick::HTTPServer.new(base_opts)
    # Get the actual port assigned by the OS
    @port = server.config[:Port]
    server
  end

  def start
    Thread.new { @server.start }
  end

  def stop
    @server.shutdown
  end

  def base_uri
    URI("http://127.0.0.1:#{@port}")
  end

  def setup_response(uri_path, &action)
    @server.mount_proc(uri_path, action)
  end

  def setup_status_response(uri_path, status, headers={})
    setup_response(uri_path) do |req, res|
      res.status = status
      headers.each { |n, v| res[n] = v }
    end
  end

  def setup_ok_response(uri_path, body, content_type=nil, headers={})
    setup_response(uri_path) do |req, res|
      res.status = 200
      res.content_type = content_type unless content_type.nil?
      res.body = body
      headers.each { |n, v| res[n] = v }
    end
  end

  def record_request(req, res)
    @requests.push(req)
    @requests_queue << [req, req.body]
  end

  def await_request_with_body
    r = @requests_queue.pop
    request = r[0]
    body = r[1]

    return [request, body.to_s] unless @enable_compression

    gz = Zlib::GzipReader.new(StringIO.new(body.to_s))

    [request, gz.read]
  end
end

class NullLogger
  def method_missing(*)
    self
  end
end

def with_server(enable_compression: false)
  server = StubHTTPServer.new(enable_compression: enable_compression)
  begin
    server.start
    yield server
  ensure
    server.stop
  end
end

# A socket factory that maps host names to addresses, so tests can use fake host
# names. It connects to the port the HTTP client passes in.
class SocketFactoryFromHash
  def initialize(addresses = {})
    @addresses = addresses
  end

  def open(host, port)
    TCPSocket.new @addresses.fetch(host), port
  end
end

# A socket factory whose connect attempts never complete. The HTTP client's
# connect timeout interrupts each attempt, and the factory records how long the
# attempt blocked.
class HangingSocketFactory
  def initialize
    @lock = Mutex.new
    @interrupted = ConditionVariable.new
    @blocked_durations = []
  end

  def open(_host, _port)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    begin
      sleep
    ensure
      blocked = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      @lock.synchronize do
        @blocked_durations << blocked
        @interrupted.broadcast
      end
    end
  end

  # Waits for the first connect attempt to end. Returns how long that attempt
  # blocked, or nil if no attempt ends within the timeout.
  def first_blocked_duration(timeout)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    @lock.synchronize do
      while @blocked_durations.empty?
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return nil if remaining <= 0
        @interrupted.wait(@lock, remaining)
      end
      @blocked_durations.first
    end
  end
end

# A server that writes raw HTTP responses, in order, one for each request.
# It keeps each connection open after a response, so that the client can reuse it.
# A response that is shorter than its Content-Length makes the client wait for the rest of the body.
class RawHTTPServer
  def initialize(responses)
    @responses = responses
    @lock = Mutex.new
    @request_count = 0
    @connection_count = 0
    @sockets = []
    @server = TCPServer.new("127.0.0.1", 0)
    @thread = Thread.new { accept_connections }
  end

  def base_uri
    "http://127.0.0.1:#{@server.addr[1]}"
  end

  def request_count
    @lock.synchronize { @request_count }
  end

  def connection_count
    @lock.synchronize { @connection_count }
  end

  def stop
    @thread.kill
    sockets = @lock.synchronize { @sockets.dup }
    sockets.each do |socket|
      socket.close
    rescue IOError
      # The socket is already closed.
    end
    @server.close
  end

  private

  def accept_connections
    loop do
      socket = @server.accept
      @lock.synchronize do
        @sockets << socket
        @connection_count += 1
      end
      Thread.new { serve(socket) }
    end
  end

  def serve(socket)
    loop do
      line = socket.gets
      line = socket.gets until line.nil? || line == "\r\n"
      return if line.nil?

      response = @lock.synchronize do
        @request_count += 1
        @responses[@request_count - 1]
      end
      socket.write(response)
    end
  rescue IOError, SystemCallError
    # The client closed the connection.
  end
end

def with_raw_server(responses)
  server = RawHTTPServer.new(responses)
  begin
    yield server
  ensure
    server.stop
  end
end
