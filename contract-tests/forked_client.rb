require 'json'

#
# Runs a client entity in a forked child process, as a web server such as Puma does with its workers.
#
# The parent process keeps the original client and its threads, as the Puma master does. The child
# calls postfork on its copy of the client. Then it runs the commands that the parent sends to it.
# The parent and the child exchange one JSON line for each command over two pipes.
#
class ForkedClient
  #
  # @param entity [ClientEntity] the client entity of the parent process
  # @param run_command [Proc] runs a command on an entity, and returns the status, the body and an
  #   entity that replaces it or nil
  #
  def initialize(entity, run_command)
    @entity = entity
    @lock = Mutex.new
    command_reader, @command_writer = IO.pipe
    @response_reader, response_writer = IO.pipe

    @pid = Process.fork do
      @command_writer.close
      @response_reader.close
      run_child(command_reader, response_writer, run_command)
    end

    command_reader.close
    response_writer.close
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
      @command_writer.puts(params.to_json)
      line = @response_reader.gets
      raise "The forked client process exited" if line.nil?

      response = JSON.parse(line, symbolize_names: true)
      [response[:status], response[:body]]
    end
  end

  #
  # Closes the pipe to the child process, which then closes its client and exits. Then closes the
  # client of the parent process.
  #
  def close
    @lock.synchronize do
      @command_writer.close
      Process.wait(@pid)
      @response_reader.close
    end
  ensure
    @entity.close
  end

  private def run_child(commands, responses, run_command)
    entity = @entity
    entity.postfork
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
