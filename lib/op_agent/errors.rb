# frozen_string_literal: true

module OpAgent
  # Base class of every error raised by op-agent itself.
  class Error < StandardError; end

  # The configuration file is missing, unreadable or invalid.
  class ConfigError < Error; end

  # A file or directory that op-agent relies on fails an ownership,
  # permission or type check.
  class InsecurePathError < Error; end

  # A peer sent a frame that violates the IPC protocol.
  class ProtocolError < Error; end

  # The command line could not be understood.
  class UsageError < Error; end

  # The agent is not running and could not be started.
  class AgentUnavailableError < Error; end

  # An error with a stable code that the agent reports to clients.
  class AgentError < Error
    attr_reader :code

    def initialize(code, message)
      super(message)
      @code = code
    end
  end
end
