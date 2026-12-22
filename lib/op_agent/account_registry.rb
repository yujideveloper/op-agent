# frozen_string_literal: true

module OpAgent
  # The sessions of the accounts in the configuration, one each, and the
  # way to the one a client names.
  #
  # The lock marker is still one for the agent: it is there from a lock,
  # which is for every account, until the default account is unlocked,
  # and every account starts locked while it is there.
  class AccountRegistry
    attr_reader :default

    def self.build(config:, marker:, logger:)
      classifier = AuthErrorClassifier.load if config.linux?
      sessions = config.accounts.map do |account|
        runner = ProcessRunner.new(max_output: config.max_frame_size / 2)
        backend = Backends.build(config: config, account: account, runner: runner, classifier: classifier)
        AccountSession.new(config: config, account: account, backend: backend, runner: runner, marker: marker,
                           logger: logger)
      end
      new(config: config, sessions: sessions,
          resolver_runner: ProcessRunner.new(max_output: config.max_frame_size / 2))
    end

    # +resolver_runner+ runs `op account list` to find accounts by name.
    def initialize(config:, sessions:, resolver_runner:)
      @sessions = sessions
      @resolver_runner = resolver_runner
      @resolver = AccountResolver.new(config: config, runner: resolver_runner)
      @default = sessions.find { |s| s.account == config.default_account }
    end

    def each(&) = @sessions.each(&)

    def backend_name = @default.backend_name

    # The session of the account +name+ identifies, or of the default
    # account for nil. Raises AgentError.
    def session_for(name)
      account = @resolver.resolve(name)
      @sessions.find { |s| s.account == account }
    end

    # Locks every account, going on past one that fails, and raises the
    # first failure at the end. Returns the backends' warnings.
    def lock
      @resolver_runner.abort_all
      warnings = []
      failure = nil
      @sessions.each do |session|
        warnings.concat(session.lock)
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
