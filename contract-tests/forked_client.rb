require 'json'

#
# Runs a client entity in a forked child process, as a web server such as Puma does with its workers.
#
# The parent process keeps the original client and its threads, as the Puma master does. The child
# calls postfork on its copy of the client. Then it runs the commands that the parent sends to it.
# The parent and the child exchange one JSON line for each command over two pipes.
#
class ForkedClient
  # The longest time that the parent waits for one response from the child, in seconds.
  RESPONSE_TIMEOUT = 20

  # The longest time that close waits for the child to exit, in seconds.
  EXIT_TIMEOUT = 10

  #
  # @param entity [ClientEntity] the client entity of the parent process
  # @param run_command [Proc] runs a command on an entity, and returns the status, the body and an
  #   entity that replaces it or nil
  # @raise [RuntimeError] if postfork fails in the child, or the child does not answer in time
  #
  def initialize(entity, run_command)
    @entity = entity
    @lock = Mutex.new
    command_reader, @command_writer = IO.pipe
    @response_reader, response_writer = IO.pipe

    @pid = Process.fork do
      close_inherited_io(keep: [command_reader, response_writer])
      run_child(command_reader, response_writer, run_command)
    end

    command_reader.close
    response_writer.close

    # The child sends one line after postfork: ok, or the error.
    response = read_response
    return if response[:ok]

    stop_child
    raise "postfork failed in the forked client process: #{response[:error]}"
  end

  def log
    @entity.log
  end

  #
  # Sends a command to the child process and waits for its response.
  #
  # @return [Array] the status and the body
  #
  def forward(params)
    @lock.synchronize do
      raise "The forked client process exited" if @pid.nil?

      @command_writer.puts(params.to_json)
      response = read_response
      [response[:status], response[:body]]
    end
  end

  #
  # Closes the pipe to the child process, which then closes its client and exits. Then closes the
  # client of the parent process.
  #
  def close
    @lock.synchronize do
      stop_child
    end
  ensure
    @entity.close
  end

  #
  # Reads one response line from the child. If the child does not answer in time, the method stops
  # the child, because a late response does not match the next command.
  #
  private def read_response
    ready = IO.select([@response_reader], nil, nil, RESPONSE_TIMEOUT)
    if ready.nil?
      stop_child(kill: true)
      raise "The forked client process did not answer in #{RESPONSE_TIMEOUT} seconds"
    end

    line = @response_reader.gets
    if line.nil?
      stop_child
      raise "The forked client process exited"
    end

    JSON.parse(line, symbolize_names: true)
  end

  #
  # Tells the child to exit and waits for it. If the child does not exit in time, the method kills it.
  #
  # @param kill [Boolean] true to kill the child at once, for a child that no longer answers
  #
  private def stop_child(kill: false)
    return if @pid.nil?

    @command_writer.close unless @command_writer.closed?
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + (kill ? 0 : EXIT_TIMEOUT)
    until Process.wait(@pid, Process::WNOHANG)
      if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        Process.kill(:KILL, @pid)
        Process.wait(@pid)
        break
      end
      sleep 0.05
    end
    @pid = nil
    @response_reader.close unless @response_reader.closed?
  end

  #
  # Closes the copies of the IO objects that the child got from the parent, except stdio and the
  # pipes of the child. The pipes of other forked clients are in the parent. If the child keeps a
  # copy of a command pipe, the child of that client does not get the end of the pipe. The sockets
  # of the web server are also in the parent. If the child keeps a copy, a connection of the test
  # harness stays open after the server closes it.
  #
  private def close_inherited_io(keep:)
    kept = [STDIN, STDOUT, STDERR] + keep
    kept_fds = kept.map(&:fileno)
    ObjectSpace.each_object(IO) do |io|
      next if io.closed? || kept.any? { |k| k.equal?(io) }

      begin
        io.close unless kept_fds.include?(io.fileno)
      rescue StandardError
        # The child does not use this IO, so a failure to close it does not matter.
      end
    end
  end

  private def run_child(commands, responses, run_command)
    entity = @entity
    begin
      entity.postfork
    rescue => e
      responses.puts({ ok: false, error: "#{e.class}: #{e.message}" }.to_json)
      exit!(1)
    end
    responses.puts({ ok: true }.to_json)

    while (line = commands.gets)
      params = JSON.parse(line, symbolize_names: true)
      begin
        status, body, replacement = run_command.call(entity, params)
        entity = replacement if replacement
      rescue => e
        status = 500
        body = e.message
      end
      responses.puts({ status: status, body: body }.to_json)
    end
    entity.close
  ensure
    # exit! does not run the at_exit handlers of the parent process. Sinatra starts its web server
    # in one of them.
    exit!(0)
  end
end
