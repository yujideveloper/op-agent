# frozen_string_literal: true

module OpAgent
  # Runs a command for `op run` with its stdout and stderr on pipes and
  # writes their output here with secret values replaced, as the official
  # CLI does unless --no-masking is given. stdin is left as it is.
  class MaskedProcess
    # Signals passed on to the command. INT and QUIT come from the
    # terminal to the whole foreground process group, the command
    # included, so they are passed on only when op is not in that group:
    # the official CLI passes them on always, and the command then gets
    # Ctrl-C twice, which makes some programs exit at once.
    FORWARDED_SIGNALS = %w[INT QUIT TERM HUP].freeze
    TERMINAL_SIGNALS = %w[INT QUIT].freeze
    READ_SIZE = 65_536

    def initialize(stdout:, stderr:)
      @stdout = stdout
      @stderr = stderr
    end

    # Returns the command's exit status. A command ended by a signal ends
    # this process by the same signal, as it would without masking.
    # Raises SystemCallError when the command cannot be started.
    def run(environment, command, secrets)
      out_r, out_w = IO.pipe
      err_r, err_w = IO.pipe
      begin
        pid = Process.spawn(environment, [command[0], command[0]], *command[1..],
                            unsetenv_others: true, out: out_w, err: err_w)
      ensure
        [out_w, err_w].each(&:close)
      end
      wait(pid, out_r, err_r, secrets)
    end

    private

    def wait(pid, out_r, err_r, secrets)
      previous = forward_signals(pid)
      copiers = [[out_r, @stdout], [err_r, @stderr]].map do |reader, writer|
        Thread.new { copy(reader, writer, OutputMasker.new(secrets)) }
      end
      copiers.each(&:join)
      _, status = Process.wait2(pid)
      restore_signals(previous)
      finish(status)
    end

    # Copies until the command closes the pipe. When the destination has
    # gone, the pipe is closed so that the command's next write fails as it
    # would have written there itself.
    def copy(reader, writer, masker)
      writer.binmode
      writer.flush
      loop { write_now(writer, masker.feed(reader.readpartial(READ_SIZE))) }
    rescue EOFError
      write_now(writer, masker.finish)
    rescue Errno::EPIPE
      nil
    ensure
      reader.close
    end

    # Unbuffered, so that output reaches the reader at once and a broken
    # pipe is reported by every Ruby implementation.
    def write_now(writer, data)
      until data.empty?
        written = writer.syswrite(data)
        data = data.byteslice(written..)
      end
    end

    def forward_signals(pid)
      FORWARDED_SIGNALS.to_h do |signal|
        [signal, Signal.trap(signal) { forward(signal, pid) }]
      end
    end

    def forward(signal, pid)
      return if TERMINAL_SIGNALS.include?(signal) && terminal_foreground?

      Process.kill(signal, pid)
    rescue Errno::ESRCH
      nil # the command has just ended
    end

    # Whether this process is in the foreground process group of its
    # terminal, from the pgrp and tpgid fields of /proc/self/stat.
    def terminal_foreground?
      fields = File.read("/proc/self/stat").rpartition(") ").last.split
      fields[2] == fields[5]
    rescue SystemCallError
      false
    end

    def restore_signals(previous)
      previous.each { |signal, handler| Signal.trap(signal, handler || "DEFAULT") }
    end

    def finish(status)
      return status.exitstatus if status.exitstatus

      signal = status.termsig
      begin
        # SYSTEM_DEFAULT: Ruby's DEFAULT for PIPE is to ignore it.
        Signal.trap(signal, "SYSTEM_DEFAULT")
        Process.kill(signal, Process.pid)
      rescue ArgumentError, Errno::EINVAL
        # KILL cannot be trapped but ends this process all the same; Ruby
        # reserves SEGV, BUS and the like, so those become an exit status.
        Process.kill(signal, Process.pid) if signal == Signal.list.fetch("KILL")
      end
      128 + signal
    end
  end
end
