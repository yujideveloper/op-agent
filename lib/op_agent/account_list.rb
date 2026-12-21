# frozen_string_literal: true

require "json"

module OpAgent
  # `op account list`, which needs no sign-in.
  module AccountList
    # The values that name an account, as `--account` accepts them.
    KEYS = %w[shorthand url email account_uuid user_uuid].freeze
    TIMEOUT = 30

    module_function

    # Returns the accounts set up for +executable+ as hashes.
    # Raises ConfigError, or ProcessRunner::Aborted when the agent stops
    # the run.
    def fetch(runner, executable, env:)
      result = runner.run([executable, "account", "list", "--format=json"], env: env, timeout: TIMEOUT)
      raise ConfigError, "`#{executable} account list` failed: #{result.stderr.strip}" unless result.success?

      accounts = JSON.parse(result.stdout)
      return accounts if accounts.is_a?(Array) && accounts.all?(Hash)

      raise ConfigError, "unexpected output from `op account list`"
    rescue JSON::ParserError
      raise ConfigError, "unexpected output from `op account list`"
    rescue ProcessRunner::SpawnError, ProcessRunner::TimedOut, ProcessRunner::OutputTooLarge => e
      raise ConfigError, "`#{executable} account list` failed: #{e.message}"
    end

    # The accounts that +name+ identifies.
    def matching(accounts, name)
      accounts.select { |account| KEYS.any? { |key| account[key] == name } }
    end
  end
end
