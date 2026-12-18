# frozen_string_literal: true

module OpAgent
  # Turns agent frames into process output and exit codes.
  #
  # Results of the official CLI are written byte for byte and keep its
  # exit code. Failures of op-agent itself are prefixed with "op-agent:"
  # on stderr so they can be told apart.
  class Output
    WRAPPER_FAILURE = 1

    def initialize(stdout:, stderr:)
      @stdout = stdout
      @stderr = stderr
    end

    # Writes a result or error frame and returns the exit code.
    def emit(frame, write_stdout: true)
      case frame["type"]
      when "result"
        @stdout.write(Protocol.decode_bytes(frame["stdout_b64"])) if write_stdout
        @stderr.write(Protocol.decode_bytes(frame["stderr_b64"]))
        @stdout.flush
        hint(frame)
        exit_code(frame)
      when "error"
        error("#{frame["message"]} (#{frame["code"]})")
      else
        error("unexpected response from the agent")
      end
    end

    def error(message)
      @stderr.write("op-agent: #{message}\n")
      WRAPPER_FAILURE
    end

    def warn(message)
      @stderr.write("op-agent: warning: #{message}\n")
    end

    def info(message)
      @stderr.write("op-agent: #{message}\n")
    end

    def exit_code(frame)
      return frame["exit_code"] if frame["exit_code"].is_a?(Integer)
      return 128 + frame["termsig"] if frame["termsig"].is_a?(Integer)

      WRAPPER_FAILURE
    end

    def success?(frame)
      frame["type"] == "result" && frame["exit_code"] == 0
    end

    private

    def hint(frame)
      return if success?(frame) || !frame["auth_hint"].is_a?(String)

      info(frame["auth_hint"])
    end
  end
end
