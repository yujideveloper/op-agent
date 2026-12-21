# frozen_string_literal: true

module OpAgent
  # Decides whether the account a client names with --account is the one
  # the agent serves. The official CLI is asked only when the name is not
  # the configured one; no sign-in is needed. With an account in the
  # configuration, names found to match are remembered until the agent
  # stops, so that a script passing the same name with every command does
  # not start the CLI each time; a name that did not match is asked again,
  # as an account may be added. Without one, nothing is remembered: the
  # name matches only while it is the only account set up, and the
  # official CLI runs with its own default once another is added.
  class AccountMatcher
    def initialize(config:, backend:)
      @config = config
      @backend = backend
      @mutex = Mutex.new
      @served = {}
    end

    # Raises AgentError unless +name+ is the account the agent serves.
    def verify!(name)
      unless name.is_a?(String) && !name.empty?
        raise AgentError.new("INVALID_REQUEST", "account must be a non-empty string")
      end
      return if @mutex.synchronize { @served.key?(name) }
      raise AgentError.new("ACCOUNT_MISMATCH", mismatch_message(name)) unless serves?(name)

      @mutex.synchronize { @served[name] = true } if @config.account
    end

    private

    def serves?(name)
      @backend.serves_account?(name)
    rescue ProcessRunner::Aborted
      raise AgentError.new("CANCELLED", "the operation was cancelled by a lock or shutdown")
    rescue ConfigError => e
      raise AgentError.new("BACKEND_ERROR", e.message)
    end

    def mismatch_message(name)
      if @config.account
        "the agent serves account #{@config.account}, not #{name}; use the official CLI for other accounts"
      else
        "account #{name} is not the only account set up; set account in the configuration to choose one"
      end
    end
  end
end
