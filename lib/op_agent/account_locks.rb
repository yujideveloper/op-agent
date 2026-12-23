# frozen_string_literal: true

module OpAgent
  # Saves the agent's explicit locks in a LockStore, under the user IDs
  # that the resolver finds for the configured accounts.
  #
  # The IDs come from `op account list`, which is run only when a lock is
  # saved or cleared, or when the agent starts with accounts locked by ID.
  # A lock that cannot find them locks every account instead; an unlock
  # that cannot find them fails, and the account stays locked.
  #
  # With a single account, locking every account is locking it: its lock
  # is always the marker, as in earlier versions, which therefore keep it,
  # and the account need not be found in `op account list`. An ID is
  # still cleared from the store when the configuration had several
  # accounts before.
  class AccountLocks
    UNIDENTIFIED = "the accounts could not be identified"

    def initialize(config:, store:, resolver:, logger:)
      @config = config
      @store = store
      @resolver = resolver
      @logger = logger
    end

    # Whether each account starts locked, by label. Raises
    # InsecurePathError when the store cannot be trusted.
    def restore
      state = @store.read
      return every(state.all) if state.all || state.ids.empty?

      ids = @resolver.identities
      @config.accounts.to_h { |account| [account.label, state.locked?(ids.fetch(account.label))] }
    rescue AgentError => e
      @logger.warn("every account starts locked, as #{UNIDENTIFIED}: #{e.message}")
      every(true)
    end

    # Saves a lock of +accounts+ and returns warnings. Raises AgentError
    # when it could not be saved.
    def save_lock(accounts)
      return lock_all if single?

      ids, failure = find_identities
      if ids
        @store.add(accounts.map { |account| ids.fetch(account.label) })
        []
      else
        @store.lock_all
        ["the lock was saved for every account, as #{UNIDENTIFIED}: #{failure}"]
      end
    rescue InsecurePathError, SystemCallError => e
      raise AgentError.new("PERSIST_FAILED",
                           "locked until the agent stops, but the lock could not be saved: #{e.message}")
    end

    # The IDs that #save_unlock needs, found before the session holds its
    # state: nil for a single account without an ID to clear, or that
    # cannot be identified. Raises AgentError or InsecurePathError.
    # +runner+ is the session's own, so that a lock of its account stops
    # the search and a lock of another does not.
    def identities(runner:, cancelled:)
      return nil if single? && @store.read.ids.empty?

      @resolver.identities(runner: runner, cancelled: cancelled)
    rescue AgentError
      raise unless single?

      nil
    end

    # Clears the lock of +account+. Raises AgentError, InsecurePathError or
    # SystemCallError when it could not be saved.
    def save_unlock(account, ids)
      return @store.remove(ids.fetch(account.label), all_ids: ids.values) if ids
      return if @store.remove_marker

      raise AgentError.new("PERSIST_FAILED",
                           "locks.json holds user IDs, so the account must be found in `op account list`; " \
                           "set account in the configuration to a name it shows for the account")
    end

    private

    def lock_all
      @store.lock_all
      []
    end

    # The IDs and nil, or nil and why they could not be found.
    def find_identities
      [@resolver.identities, nil]
    rescue AgentError => e
      [nil, e.message]
    end

    def single? = @config.accounts.size == 1

    def every(locked) = @config.accounts.to_h { |account| [account.label, locked] }
  end
end
