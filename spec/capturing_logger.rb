require "stringio"

# A logger that keeps what it logs, so a test can check it. SDK threads can log while a test
# reads the output, and JRuby strings are not safe to read while another thread appends to them,
# so writes and reads take the same lock.
class CapturingLogger
  # The device the logger writes to. It appends each message under the lock.
  class Device
    def initialize(io, lock)
      @io = io
      @lock = lock
    end

    def write(message)
      @lock.synchronize { @io.write(message) }
    end

    def close; end
  end

  def initialize
    @lock = Mutex.new
    @output = StringIO.new
    @logger = Logger.new(Device.new(@output, @lock))
  end

  # Returns a copy of the output, which stays unchanged while other threads keep logging.
  def output
    @lock.synchronize { @output.string.dup }
  end

  def method_missing(meth, *args, &block)
    @logger.send(meth, *args, &block)
  end
end
