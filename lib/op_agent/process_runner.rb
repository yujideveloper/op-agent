# frozen_string_literal: true

module OpAgent
  # Runs the official CLI without a shell and collects its output.
  #
  # Each child gets its own process group so that a timeout or an abort
  # can stop it together with anything it started. Running children are
  # tracked so that #abort_all can stop them when the agent locks or
  # shuts down.
  class ProcessRunner
    Result = Data.define(:exit_code, :termsig, :stdout, :stderr) do
      def success? = exit_code&.zero? || false
    end

    # The base of the errors a run raises.
    class Error < OpAgent::Error; end

    # Raised when a run was cancelled by #abort_all or a cancellation check.
    class Aborted < Error; end

    # Raised when the child produced more output than the limit.
    class OutputTooLarge < Error; end

    # Raised when the child did not finish within the timeout.
    class TimedOut < Error; end

    # Raised when the child could not be started.
    class SpawnError < Error; end

    CHUNK = 64 * 1024
    KILL_GRACE = 2

    def initialize(max_output:)
      @max_output = max_output
      @mutex = Mutex.new
      @children = {}
    end

    # Runs +argv+ with exactly the variables in +env+.
    #
    # +cancelled+ is checked under the runner's lock right before the
    # child is registered, so a concurrent #abort_all either sees the
    # child or the child is never started.
    def run(argv, env:, timeout:, stdin: nil, cancelled: nil)
      in_r, in_w = IO.pipe
      out_r, out_w = IO.pipe
      err_r, err_w = IO.pipe
      pid = spawn_registered(argv, env, cancelled, in: in_r, out: out_w, err: err_w)
      [in_r, out_w, err_w].each(&:close)

      collect(pid, in_w, out_r, err_r, stdin, timeout)
    ensure
      [in_r, in_w, out_r, out_w, err_r, err_w].each { |io| io&.close unless io&.closed? }
    end

    # Stops every running child and waits until they have exited.
    # Returns true if no child is left.
    def abort_all(timeout: 5)
      pids = @mutex.synchronize { @children.each_value { |c| c[:aborted] = true }.keys }
      pids.each { |pid| signal_group(pid, :TERM) }
      return true if wait_until_empty(timeout)

      pids.each { |pid| signal_group(pid, :KILL) }
      wait_until_empty(KILL_GRACE)
    end

    def running_count
      @mutex.synchronize { @children.size }
    end

    private

    def spawn_registered(argv, env, cancelled, **redirects)
      @mutex.synchronize do
        raise Aborted, "operation cancelled" if cancelled&.call

        pid = Process.spawn(env, [argv[0], argv[0]], *argv[1..], **redirects,
                            unsetenv_others: true, pgroup: true, close_others: true)
        @children[pid] = { aborted: false }
        pid
      end
    rescue SystemCallError => e
      raise SpawnError, "cannot start #{argv[0]}: #{e.class.name.split("::").last}"
    end

    def collect(pid, in_w, out_r, err_r, stdin, timeout)
      overflow = false
      on_overflow = lambda do
        overflow = true
        signal_group(pid, :KILL)
      end
      readers = [out_r, err_r].map { |io| Thread.new { read_limited(io, on_overflow) } }
      writer = Thread.new { feed(in_w, stdin) }
      status = wait_child(pid, timeout)
      stdout, stderr = readers.map { |t| t.value if t.join(KILL_GRACE) }
      writer.join(KILL_GRACE)

      aborted = @mutex.synchronize { @children.delete(pid)&.fetch(:aborted) }
      raise Aborted, "operation cancelled" if aborted
      raise OutputTooLarge, "output exceeds #{@max_output} bytes" if overflow
      raise TimedOut, "command timed out after #{timeout} seconds" if status.nil?

      Result.new(exit_code: status.exitstatus, termsig: status.termsig, stdout: stdout || "".b, stderr: stderr || "".b)
    ensure
      @mutex.synchronize { @children.delete(pid) }
    end

    def wait_child(pid, timeout)
      waiter = Process.detach(pid)
      return waiter.value if waiter.join(timeout)

      signal_group(pid, :TERM)
      signal_group(pid, :KILL) unless waiter.join(KILL_GRACE)
      waiter.join
      nil
    end

    def read_limited(io, on_overflow)
      buffer = +"".b
      loop do
        buffer << io.readpartial(CHUNK)
        next if buffer.bytesize <= @max_output

        on_overflow.call
        return nil
      end
    rescue IOError
      # EOFError is an IOError: the child closed its end.
      buffer
    end

    def feed(io, data)
      io.write(data) if data
    rescue Errno::EPIPE, IOError
      nil
    ensure
      io.close unless io.closed?
    end

    def signal_group(pid, signal)
      Process.kill(signal, -pid)
      true
    rescue Errno::ESRCH, Errno::EPERM
      false
    end

    def wait_until_empty(timeout)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      loop do
        return true if running_count.zero?
        return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

        sleep 0.05
      end
    end
  end
end
