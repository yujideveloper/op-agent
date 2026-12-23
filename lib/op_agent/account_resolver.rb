# frozen_string_literal: true

module OpAgent
  # Finds the configured account that a client names with --account or
  # OP_ACCOUNT.
  #
  # The account given in the configuration is taken as it is. Any other
  # name is looked up in `op account list`, which needs no sign-in, so that
  # the shorthand, sign-in address, email or an ID of a configured account
  # names it too. Names are compared exactly, and a name is refused unless
  # it identifies one account set up, which in turn is one configured
  # account: the agent never guesses.
  #
  # A label is looked up too: the user chose it, and it may be the name of
  # another account set up, which a script written for the official CLI
  # would mean. Such a label is refused rather than taken.
  #
  # Names found are remembered until the agent stops, so that a script
  # passing the same name with every command does not start the CLI each
  # time; a name that was not found is asked again, as an account may be
  # added. An account added later that comes to share a name already
  # found, a label included, is noticed only when the agent restarts.
  # Nothing is remembered for the single account configured without
  # an identifier: it is the only account set up, and the official CLI
  # runs with its own default once another is added.
  class AccountResolver
    def initialize(config:, runner:)
      @config = config
      @runner = runner
      @mutex = Mutex.new
      @found = {}
      @identities = nil
    end

    # Returns the Config::AccountConfig that +name+ identifies, or the
    # default account for nil. Raises AgentError otherwise.
    def resolve(name)
      return @config.default_account if name.nil?
      unless name.is_a?(String) && !name.empty?
        raise AgentError.new("INVALID_REQUEST", "account must be a non-empty string")
      end

      found = @mutex.synchronize { @found[name] }
      return found if found

      account = configured(name)
      account = account ? confirm_label(name, account) : look_up(name)
      @mutex.synchronize { @found[name] = account } if account.account
      account
    end

    # The user ID of every configured account by label, from
    # `op account list` the first time and the same until the agent stops.
    # Raises AgentError. +runner+ runs the CLI for a caller that has one of
    # its own to stop it with, unless +cancelled+ says it is too late.
    def identities(runner: @runner, cancelled: nil)
      known = @mutex.synchronize { @identities }
      return known if known

      ids = identify(fetch_accounts(runner: runner, cancelled: cancelled))
      @mutex.synchronize { @identities ||= ids.freeze }
    end

    private

    def identify(accounts)
      AccountList.identify(accounts, @config.accounts)
    rescue ConfigError => e
      raise AgentError.new("BACKEND_ERROR", e.message)
    end

    # Configuration refuses a label that is another account's identifier,
    # so at most one account matches. The account configured without an
    # identifier has a label the user did not choose, which names nothing.
    def configured(name)
      @config.accounts.find { |a| a.account && (a.label == name || a.account == name) }
    end

    # The account +name+ is the label or the identifier of, unless the
    # label names another account set up as well.
    def confirm_label(name, account)
      return account if account.account == name

      accounts = fetch_accounts
      named = AccountList.matching(accounts, name)
      return account if named.empty? || named == AccountList.served(accounts, account)

      raise AgentError.new("ACCOUNT_AMBIGUOUS",
                           "label #{name} also names another account set up; choose a label that names nothing else")
    end

    def look_up(name)
      accounts = fetch_accounts
      named = AccountList.matching(accounts, name)
      raise AgentError.new("ACCOUNT_MISMATCH", not_configured_message(name)) if named.empty?
      if named.size > 1
        raise AgentError.new("ACCOUNT_AMBIGUOUS", "#{name} names #{named.size} accounts; use a more specific name")
      end

      owners = @config.accounts.select { |a| AccountList.served(accounts, a) == named }
      raise AgentError.new("ACCOUNT_MISMATCH", not_configured_message(name)) if owners.empty?
      if owners.size > 1
        raise AgentError.new("ACCOUNT_AMBIGUOUS",
                             "#{name} is configured more than once (#{owners.map(&:label).join(", ")})")
      end

      owners.first
    end

    def fetch_accounts(runner: @runner, cancelled: nil)
      AccountList.fetch(runner, @config.executable, env: Backends.minimal_env, cancelled: cancelled)
    rescue ProcessRunner::Aborted
      raise AgentError.new("CANCELLED", "the operation was cancelled by a lock or shutdown")
    rescue ConfigError => e
      raise AgentError.new("BACKEND_ERROR", e.message)
    end

    def not_configured_message(name)
      if @config.accounts.size > 1
        "account #{name} is not configured; the agent serves #{@config.accounts.map(&:label).join(", ")}"
      elsif (account = @config.default_account.account)
        "the agent serves account #{account}, not #{name}; use the official CLI for other accounts"
      else
        "account #{name} is not the only account set up; set account in the configuration to choose one"
      end
    end
  end
end
