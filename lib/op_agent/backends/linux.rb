# frozen_string_literal: true

module OpAgent
  module Backends
    # The official Linux CLI with manual (password) sign-in.
    #
    # The agent keeps the session token in memory and passes it only to
    # CLI children, through the session variable configured for the
    # account. The token never appears in argv.
    class Linux
      include Common

      SIGNOUT_TIMEOUT = 15

      def initialize(config:, account:, runner:, classifier:)
        @config = config
        @account = account
        @runner = runner
        @classifier = classifier
        @token = nil
        @cli_version = nil
      end

      def name = "linux"

      def status
        { "authorization" => @token ? "authorized" : "signed_out" }
      end

      def authorized? = !@token.nil?

      def ensure_authorized(context:)
        return if @token

        @token = context.request_token(account: @account.account)
      end

      def execute(operation, context:)
        ensure_authorized(context: context) if operation.auth?
        result = run_operation(operation, context)
        return Execution.new(result: result, auth_hint: nil) if result.success? || !operation.auth?

        handle_failure(operation, result, context)
      end

      # An explicit unlock re-authenticates whenever the current session
      # cannot be confirmed, discarding the previous token.
      def unlock(context:, force:)
        if @token && !force
          probe = run_cli(["whoami"], context: context, env: session_env)
          return if probe.success?
        end
        @token = nil
        @token = context.request_token(account: @account.account)
        nil
      end

      def lock
        token = @token
        @token = nil
        return [] unless token

        result = @runner.run([@config.executable, "signout", "--account", @account.account],
                             env: base_env.merge(@account.session_env => token), timeout: SIGNOUT_TIMEOUT)
        result.success? ? [] : ["official signout failed (exit #{result.exit_code}); the session expires on its own"]
      rescue ProcessRunner::Error => e
        ["official signout failed (#{e.message}); the session expires on its own"]
      end

      private

      def handle_failure(operation, result, context)
        kind = @classifier.classify(cli_version: cli_version(context), exit_code: result.exit_code,
                                    stderr: result.stderr)
        return Execution.new(result: result, auth_hint: unknown_failure_hint) if kind == :unknown

        @token = nil
        raise AgentError.new("AUTH_REQUIRED", expired_message) unless operation.read_only? && context.interactive?

        # Read-only operations are retried once; no output has been
        # returned to the client yet because results are buffered.
        ensure_authorized(context: context)
        retried = run_operation(operation, context)
        Execution.new(result: retried, auth_hint: retried.success? ? nil : unknown_failure_hint)
      end

      def expired_message
        "the 1Password session is no longer valid; run `#{@config.unlock_command(@account)}` in a terminal"
      end

      def unknown_failure_hint
        "if this is an authentication error, run `#{@config.unlock_command(@account)}` to sign in again"
      end

      def run_operation(operation, context)
        env = operation.auth? ? session_env : base_env
        run_cli(operation.argv, context: context, env: env, stdin: operation.stdin)
      end

      def session_env
        base_env.merge(@account.session_env => @token)
      end

      def cli_version(context)
        @cli_version ||= begin
          result = run_cli(["--version"], context: context)
          result.success? ? result.stdout.strip : ""
        end
      end
    end
  end
end
