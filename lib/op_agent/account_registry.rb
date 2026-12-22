# frozen_string_literal: true

module OpAgent
  # The sessions of the accounts in the configuration, one each, and the
  # way to the one a client names.
  class AccountRegistry
    attr_reader :default

    def self.build(config:, logger:)
      resolver_runner = ProcessRunner.new(max_output: config.max_frame_size / 2)
      resolver = AccountResolver.new(config: config, runner: resolver_runner)
      locks = AccountLocks.new(config: config, store: LockStore.new(config.runtime_dir), resolver: resolver,
                               logger: logger)
      classifier = AuthErrorClassifier.load if config.linux?
      sessions = config.accounts.map do |account|
        runner = ProcessRunner.new(max_output: config.max_frame_size / 2)
        backend = Backends.build(config: config, account: account, runner: runner, classifier: classifier)
        AccountSession.new(config: config, account: account, backend: backend, runner: runner, locks: locks,
                           logger: logger)
      end
      new(config: config, sessions: sessions, resolver: resolver, resolver_runner: resolver_runner, locks: locks)
    end

    # +resolver_runner+ is the one through which +resolver+ runs
    # `op account list`.
    def initialize(config:, sessions:, resolver:, resolver_runner:, locks:)
      @sessions = sessions
      @resolver = resolver
      @resolver_runner = resolver_runner
      @locks = locks
      @default = sessions.find { |s| s.account == config.default_account }
    end

    def each(&) = @sessions.each(&)

    def backend_name = @default.backend_name

    # Gives each session the lock state saved, or refuses everything when
    # that cannot be trusted.
    def restore
      locked = @locks.restore
      @sessions.each { |session| session.restore(locked: locked.fetch(session.account.label)) }
    rescue InsecurePathError => e
      @sessions.each { |session| session.invalidate(e.message) }
    end

    # The session of the account +name+ identifies, or of the default
    # account for nil. Raises AgentError.
    def session_for(name)
      account = @resolver.resolve(name)
      @sessions.find { |s| s.account == account }
    end

    # Locks the account +name+ identifies, or every account for nil.
    #
    # Every target is locked at once, then the lock is saved, and then
    # each target releases its backend in turn, so that no two slots are
    # held together. A failure does not stop what follows; the first is
    # raised at the end. Returns the warnings.
    def lock(name = nil)
      targets = name.nil? ? @sessions : [session_for(name)]
      @resolver_runner.abort_all
      targets.each(&:mark_locked)
      warnings = []
      failure = nil
      begin
        warnings.concat(@locks.save_lock(targets.map(&:account)))
      rescue AgentError => e
        failure = e
      end
      targets.each do |session|
        warnings.concat(session.release)
      rescue AgentError => e
        failure ||= e
      end
      raise failure if failure

      warnings
    end

    def stop!
      @sessions.each(&:stop!)
    end

    # Refuses new operations on every account before waiting for any.
    def shutdown
      stop!
      @resolver_runner.abort_all
      @sessions.each(&:shutdown)
    end
  end
end
