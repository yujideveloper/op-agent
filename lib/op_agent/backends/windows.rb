# frozen_string_literal: true

module OpAgent
  module Backends
    # The official Windows CLI (op.exe) integrated with the 1Password
    # desktop app.
    #
    # Authorization belongs to the desktop app: the app decides when to ask
    # for approval (for example with Windows Hello) and the agent never
    # holds a token. Locking the agent does not lock the app.
    #
    # WSL_INTEROP is not passed to op.exe so that WSL locates the interop
    # server itself instead of relying on the variable inherited from the
    # session that started the agent.
    class Windows
      include Common

      def initialize(config:, account:, runner:)
        @config = config
        @account = account
        @runner = runner
      end

      def name = "windows"

      def status
        { "authorization" => "external" }
      end

      def ensure_authorized(context:) # rubocop:disable Lint/UnusedMethodArgument
        nil
      end

      def execute(operation, context:)
        result = run_cli(operation.argv, context: context, stdin: operation.stdin)
        Execution.new(result: result, auth_hint: nil)
      end

      # Runs a read operation whose output is discarded so that the app can
      # ask for approval if it needs to.
      def unlock(context:, force:) # rubocop:disable Lint/UnusedMethodArgument
        result = run_cli(%w[vault list --format=json], context: context)
        return if result.success?

        raise AgentError.new("AUTH_FAILED",
                             "the 1Password app did not authorize the request (exit #{result.exit_code})")
      end

      def lock
        []
      end
    end
  end
end
