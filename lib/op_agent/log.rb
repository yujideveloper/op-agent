# frozen_string_literal: true

require "time"

module OpAgent
  # A minimal thread-safe line logger.
  #
  # Callers log only the kind of an operation, its outcome, its duration
  # and state transitions: never arguments, references, output or tokens.
  class Log
    def initialize(io)
      @io = io
      @mutex = Mutex.new
    end

    def self.open(path)
      # The file stays open for the lifetime of the agent.
      file = File.open(path, File::WRONLY | File::APPEND | File::CREAT | File::NOFOLLOW, 0o600) # rubocop:disable Style/FileOpen
      SecureFS.verify_private_file!(path, file.stat)
      file.sync = true
      new(file)
    end

    def close
      @io.close
    end

    def info(message) = write("INFO", message)

    def warn(message) = write("WARN", message)

    def error(message) = write("ERROR", message)

    private

    def write(level, message)
      @mutex.synchronize do
        @io.write("#{Time.now.utc.iso8601(3)} #{level} [#{Process.pid}] #{message}\n")
        @io.flush
      end
    rescue IOError, SystemCallError
      nil
    end
  end
end
