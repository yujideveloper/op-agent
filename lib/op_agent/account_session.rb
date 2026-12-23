# frozen_string_literal: true

module OpAgent
  # One account the agent serves: its backend and the processes the
  # backend runs, the lock state and the sign-in in progress. Accounts
  # share nothing of these, so that one is locked, signs in or runs
  # without holding up another.
  #
  # Operations that reach the backend (execute, resolve, unlock) take a
  # single slot, so at most one runs at a time and at most one
  # authentication is in progress. status and lock do not wait for the
  # slot.
  #
  # A lock takes effect at once: the session is marked locked, and only
  # then does the caller save the lock and release the backend. An unlock
  # is refused until that has finished, so that it cannot clear a lock
  # whose saving or release is still to come.
  #
  # The session does not talk to clients. Where an operation may need to
  # sign in, the caller passes a lambda that builds the AuthContext for
  # the client from the cancellation check the session gives it.
  class AccountSession
    attr_reader :account

    def initialize(config:, account:, backend:, runner:, locks:, logger:)
      @config = config
      @account = account
      @backend = backend
      @runner = runner
      @locks = locks
      @logger = logger
      @state_mutex = Mutex.new
      @slot = Thread::Queue.new
      @slot << :slot
      @locked = false
      @lock_epoch = 0
      @locking = 0
      @lock_error = nil
      @challenge = nil
      @stopping = false
    end

    # Sets the lock state saved when the agent starts.
    def restore(locked:)
      @locked = locked
    end

    # Refuses everything, as the saved lock state cannot be trusted.
    def invalidate(message)
      @locked = true
      @lock_error = message
    end

    def locked? = @locked

    def backend_name = @backend.name

    # Refuses new operations from now on.
    def stop!
      @stopping = true
    end

    # Runs the operations in the slot, stopping at the first that fails,
    # and yields their executions there unless a lock or shutdown came
    # meanwhile: a lock completes only after the caller has answered.
    def execute(operations, auth:, build_context:)
      context = build_context.call(cancellation(current_epoch, unlock: false))
      with_slot(context, auth: auth) do
        executions = []
        operations.each do |operation|
          executions << @backend.execute(operation, context: context)
          break unless executions.last.result.success?
        end
        check_not_cancelled!(context)
        yield executions
      end
    end

    def unlock(build_context:)
      raise AgentError.new("LOCK_MARKER_INVALID", lock_error_message) if @lock_error
      raise AgentError.new("LOCK_IN_PROGRESS", "a lock is still being completed; try again") if @locking.positive?

      epoch = current_epoch
      context = build_context.call(cancellation(epoch, unlock: true))
      acquire_slot!(context)
      begin
        was_locked = @locked
        @backend.unlock(context: context, force: was_locked)
        finish_unlock(epoch, context) if was_locked
      ensure
        @slot << :slot
      end
    end

    # The first part of a lock: refuses new operations, stops those
    # waiting and the sign-in in progress. #release completes it.
    def mark_locked
      @state_mutex.synchronize do
        @locked = true
        @lock_epoch += 1
        @locking += 1
        cancel_challenge
      end
      @logger.info("state: locked (#{@account.label})")
    end

    # Stops running operations, waits for the slot and lets the backend
    # discard its credentials. Returns the backend's warnings.
    def release
      release_backend
    ensure
      @state_mutex.synchronize { @locking -= 1 }
    end

    # Stops what runs and lets the backend discard its credentials.
    def shutdown
      @stopping = true
      @state_mutex.synchronize { cancel_challenge }
      @runner.abort_all
      acquired = @slot.pop(timeout: @config.request_timeout)
      @backend.lock.each { |w| @logger.warn(w) }
      @slot << :slot if acquired
    end

    # The account's part of the status frame.
    def status
      backend_status = @backend.status
      state = if @lock_error then "invalid_lock_marker"
              elsif @locked then "locked"
              elsif @challenge then "authenticating"
              else backend_status.fetch("authorization") == "authorized" ? "authorized" : "ready"
              end
      { "label" => @account.label, "state" => state, "locked" => @locked, "lock_marker_error" => @lock_error }
        .merge(backend_status)
    end

    # Challenge bookkeeping, used by AuthContext.
    def register_challenge(challenge, cancelled)
      @state_mutex.synchronize do
        raise AgentError.new("CANCELLED", "authentication was cancelled") if cancelled.call

        @challenge = challenge
      end
      @logger.info("state: authenticating (#{@account.label})")
    end

    def unregister_challenge(challenge)
      @state_mutex.synchronize { @challenge = nil if @challenge.equal?(challenge) }
    end

    private

    def current_epoch = @state_mutex.synchronize { @lock_epoch }

    # Whether an operation that started at the epoch is to stop: a lock
    # stops an unlock only by coming after it started.
    def cancellation(epoch, unlock:)
      if unlock
        -> { @stopping || @lock_epoch != epoch }
      else
        -> { @stopping || @locked || @lock_epoch != epoch }
      end
    end

    def with_slot(context, auth:)
      check_available!(auth: auth)
      acquire_slot!(context)
      begin
        check_available!(auth: auth)
        yield
      ensure
        @slot << :slot
      end
    end

    # Raises if a lock or shutdown came while the operation ran, so that its
    # result is not answered.
    def check_not_cancelled!(context)
      raise AgentError.new("LOCKED", locked_message) if context.cancelled.call && @locked
      raise AgentError.new("SHUTTING_DOWN", "the agent is shutting down") if context.cancelled.call
    end

    # Clears the lock only once it is saved. When it is not, whatever the
    # reason, the new credentials are discarded here.
    def finish_unlock(epoch, context)
      ids = @locks.identities(runner: @runner, cancelled: context.cancelled)
      @state_mutex.synchronize do
        raise AgentError.new("CANCELLED", "locked again while unlocking") unless @lock_epoch == epoch && @locking.zero?

        @locks.save_unlock(@account, ids)
        @locked = false
      end
      @logger.info("state: unlocked (#{@account.label})")
    rescue AgentError => e
      if e.code == "CANCELLED"
        @backend.lock.each { |w| @logger.warn(w) }
        raise
      end

      discard_credentials("authenticated, but #{AccountLocks::UNIDENTIFIED} (#{e.message})")
    rescue InsecurePathError, SystemCallError => e
      discard_credentials("authenticated, but the lock could not be cleared (#{e.message})")
    end

    def discard_credentials(reason)
      @backend.lock.each { |w| @logger.warn(w) }
      raise AgentError.new("PERSIST_FAILED", "#{reason}; the account stays locked")
    end

    # Stops running operations, waits for the slot and lets the backend
    # discard its credentials.
    def release_backend
      raise AgentError.new("LOCK_INCOMPLETE", "a running operation could not be stopped") unless @runner.abort_all

      acquired = @slot.pop(timeout: @config.request_timeout + 5)
      raise AgentError.new("LOCK_INCOMPLETE", "a running operation did not finish") unless acquired

      begin
        @backend.lock
      ensure
        @slot << :slot
      end
    end

    def acquire_slot!(context)
      return if @slot.pop(timeout: @config.request_timeout)
      raise AgentError.new("LOCKED", locked_message) if context.cancelled.call && @locked
      if @challenge
        raise AgentError.new("AUTH_IN_PROGRESS", "another client is signing in; finish or cancel it and try again")
      end

      raise AgentError.new("BUSY", "the agent is busy; try again")
    end

    def check_available!(auth:)
      raise AgentError.new("SHUTTING_DOWN", "the agent is shutting down") if @stopping
      raise AgentError.new("LOCK_MARKER_INVALID", lock_error_message) if @lock_error
      raise AgentError.new("LOCKED", locked_message) if @locked && auth
    end

    def cancel_challenge
      @challenge&.cancel
    end

    def locked_message
      if @config.accounts.size > 1
        "account #{@account.label} is locked; run `#{@config.unlock_command(@account)}` to unlock"
      else
        "op-agent is locked; run `op-agent unlock` (or `op signin`) to unlock"
      end
    end

    def lock_error_message
      "the saved lock state is not trustworthy (#{@lock_error}); inspect and repair it manually, " \
        "then restart the agent"
    end
  end
end
