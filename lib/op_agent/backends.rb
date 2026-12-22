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

    # A backend for one account, a Config::AccountConfig. Each account has
    # its own backend, so that what one holds never reaches the other's
    # CLI children.
    def self.build(config:, account:, runner:, classifier: nil)
      case config.backend
      when "linux"
        Linux.new(config: config, account: account, runner: runner, classifier: classifier || AuthErrorClassifier.load)
      when "windows" then Windows.new(config: config, account: account, runner: runner)
      else raise ConfigError, "unknown backend #{config.backend}"
      end
    end

    # Shared process handling for both backends.
    module Common
      private

      def run_cli(args, context:, env: base_env, stdin: nil, timeout: @config.command_timeout)
        argv = [@config.executable, *args]
        argv += ["--account", @account.account] if @account.account && args.first != "--version"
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
