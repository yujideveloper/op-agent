# frozen_string_literal: true

module OpAgent
  # Backends run allowlisted operations with one flavor of the official CLI.
  #
  # Every backend responds to:
  #
  # - name
  # - status -> Hash of display values
  # - ensure_authorized(context:)
  # - execute(operation, context:) -> Execution
  # - unlock(context:, force:) -> nil, raising AgentError on failure
  # - lock -> Array of warning strings
  module Backends
    # The outcome of an operation. +auth_hint+ is a message for the user
    # when a failure might have been an authentication error that could
    # not be identified.
    Execution = Data.define(:result, :auth_hint)

    # Variables copied from the agent's environment into every CLI child.
    # Everything else, including any OP_* variable, is left out.
    PASSTHROUGH_ENV = %w[HOME USER LOGNAME LANG LC_ALL LC_CTYPE LC_MESSAGES TZ].freeze
    SAFE_PATH = "/usr/local/bin:/usr/bin:/bin"

    def self.minimal_env(source = ENV)
      source.to_h.slice(*PASSTHROUGH_ENV).merge("PATH" => SAFE_PATH)
    end

    def self.build(config:, runner:, classifier: nil)
      case config.backend
      when "linux" then Linux.new(config: config, runner: runner, classifier: classifier || AuthErrorClassifier.load)
      when "windows" then Windows.new(config: config, runner: runner)
      else raise ConfigError, "unknown backend #{config.backend}"
      end
    end

    # Shared process handling for both backends.
    module Common
      # Whether +name+ identifies the account this agent serves: the one in
      # the configuration or, without one, the only account set up. A name
      # other than the configured one is looked up in `op account list`, so
      # that a shorthand, sign-in address, email or ID of the same account
      # all match. Raises ConfigError when the list cannot be read, or
      # ProcessRunner::Aborted when the agent locks or stops meanwhile.
      def serves_account?(name)
        return true if name == @config.account

        accounts = AccountList.fetch(@runner, @config.executable, env: base_env)
        served = @config.account ? AccountList.matching(accounts, @config.account) : accounts
        served.size == 1 && AccountList.matching(accounts, name) == served
      end

      private

      def run_cli(args, context:, env: base_env, stdin: nil, timeout: @config.command_timeout)
        argv = [@config.executable, *args]
        argv += ["--account", @config.account] if @config.account && args.first != "--version"
        @runner.run(argv, env: env, stdin: stdin, timeout: timeout, cancelled: context&.cancelled)
      rescue ProcessRunner::Aborted
        raise AgentError.new("CANCELLED", "the operation was cancelled by a lock or shutdown")
      rescue ProcessRunner::TimedOut => e
        raise AgentError.new("TIMEOUT", e.message)
      rescue ProcessRunner::OutputTooLarge => e
        raise AgentError.new("OUTPUT_TOO_LARGE", e.message)
      rescue ProcessRunner::SpawnError => e
        raise AgentError.new("BACKEND_ERROR", e.message)
      end

      def base_env
        Backends.minimal_env
      end
    end
  end
end

require_relative "backends/linux"
require_relative "backends/windows"
