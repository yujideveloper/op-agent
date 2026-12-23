# frozen_string_literal: true

require "json"

module OpAgent
  # `op account list`, which needs no sign-in.
  module AccountList
    # The values that name an account: those the official CLI takes for
    # `--account`, and the email, which it does not take.
    KEYS = %w[shorthand url email account_uuid user_uuid].freeze
    TIMEOUT = 30
    ID_PATTERN = /\A[A-Za-z0-9]+\z/

    module_function

    # Returns the accounts set up for +executable+ as hashes.
    # Raises ConfigError, or ProcessRunner::Aborted when the agent stops
    # the run.
    def fetch(runner, executable, env:, cancelled: nil)
      result = runner.run([executable, "account", "list", "--format=json"], env: env, timeout: TIMEOUT,
                                                                            cancelled: cancelled)
      raise ConfigError, "`#{executable} account list` failed: #{result.stderr.strip}" unless result.success?

      accounts = JSON.parse(result.stdout)
      return accounts if accounts.is_a?(Array) && accounts.all?(Hash)

      raise ConfigError, "unexpected output from `op account list`"
    rescue JSON::ParserError
      raise ConfigError, "unexpected output from `op account list`"
    rescue ProcessRunner::SpawnError, ProcessRunner::TimedOut, ProcessRunner::OutputTooLarge => e
      raise ConfigError, "`#{executable} account list` failed: #{e.message}"
    end

    # The accounts that +name+ identifies. A sign-in address is the same
    # with or without its scheme, as for the official CLI: the Linux CLI
    # lists it with one and the Windows CLI without.
    def matching(accounts, name)
      accounts.select do |account|
        KEYS.any? { |key| account[key] == name } || (account["url"] && address(account["url"]) == address(name))
      end
    end

    # A sign-in address without its scheme.
    def address(url)
      url.to_s.delete_prefix("https://")
    end

    # The accounts set up that a configured account (a
    # Config::AccountConfig) names; without an identifier, all of them.
    def served(accounts, configured)
      configured.account ? matching(accounts, configured.account) : accounts
    end

    # The user ID of each configured account, by label: the ID under which
    # its lock is kept, which stays the same whatever name the
    # configuration gives the account. Raises ConfigError unless each names
    # exactly one account set up.
    def identify(accounts, configured)
      ids = configured.to_h do |account|
        served = served(accounts, account)
        id = served.first&.fetch("user_uuid", nil) if served.size == 1
        unless id.is_a?(String) && id.match?(ID_PATTERN)
          raise ConfigError, "account #{account.label} does not name exactly one account set up with a user ID"
        end

        [account.label, id]
      end
      same = ids.group_by { |_, id| id }.values.find { |pairs| pairs.size > 1 }
      raise ConfigError, "#{same.map(&:first).join(" and ")} are the same account" if same

      ids
    end
  end
end
