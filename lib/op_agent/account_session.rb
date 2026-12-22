# frozen_string_literal: true

module OpAgent
  # The account an agent serves: its backend and the processes the backend
  # runs, the lock state and the sign-in in progress.
  #
  # Operations that reach the backend (execute, resolve, unlock) take a
  # single slot, so at most one runs at a time and at most one
  # authentication is in progress. status and lock do not wait for the
  # slot.
  class AccountSession
    attr_reader :backend, :marker_error

    def initialize(config:, backend:, runner:, marker:, logger:)
      @config = config
      @backend = backend
      @runner = runner
      @marker = marker
      @logger = logger
      @state_mutex = Mutex.new
      @slot = Thread::Queue.new
      @slot << :slot
      @locked = false
      @lock_epoch = 0
      @marker_error = nil
      @challenge = nil
      @stopping = false
      @account_matcher = AccountMatcher.new(config: config, backend: backend)
    end

    def restore_lock_state
      @locked = @marker.locked?
    rescue InsecurePathError => e
      @locked = true
      @marker_error = e.message
    end

    def locked? = @locked

    # Refuses new operations from now on.
    def stop!
      @stopping = true
    end

    def verify_account!(name)
      @account_matcher.verify!(name)
    end

    def new_context(socket, request, epoch: nil)
      epoch ||= @state_mutex.synchronize { @lock_epoch }
      cancelled = if request["type"] == "unlock"
                    -> { @stopping || @lock_epoch != epoch }
                  else
                    -> { @stopping || @locked || @lock_epoch != epoch }
                  end
      AuthContext.new(session: self, socket: socket, request: request, cancelled: cancelled,
                      config: @config, interactive: request["interactive"] == true)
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

    def execute(operation, context:)
      @backend.execute(operation, context: context)
    end

    # Raises if a lock or shutdown came while the operation ran, so that its
    # result is not answered.
    def check_not_cancelled!(context)
      raise AgentError.new("LOCKED", locked_message) if context.cancelled.call && @locked
      raise AgentError.new("SHUTTING_DOWN", "the agent is shutting down") if context.cancelled.call
    end

    def unlock(socket, request)
      raise AgentError.new("LOCK_MARKER_INVALID", marker_error_message) if @marker_error

      epoch = @state_mutex.synchronize { @lock_epoch }
      context = new_context(socket, request, epoch: epoch)
      acquire_slot!(context)
      begin
        was_locked = @locked
        @backend.unlock(context: context, force: was_locked)
        finish_unlock(epoch) if was_locked
      ensure
        @slot << :slot
      end
    end

    # Returns the backend's warnings.
    def lock
      persist_error = @state_mutex.synchronize do
        @locked = true
        @lock_epoch += 1
        cancel_challenge
        begin
          @marker.create!
          nil
        rescue InsecurePathError, SystemCallError => e
          e.message
        end
      end
      @logger.info("state: locked")
      warnings = release_backend
      if persist_error
        raise AgentError.new("PERSIST_FAILED",
                             "locked until the agent stops, but the lock could not be saved: #{persist_error}")
      end

      warnings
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
      state = if @marker_error then "invalid_lock_marker"
              elsif @locked then "locked"
              elsif @challenge then "authenticating"
              else @backend.status.fetch("authorization") == "authorized" ? "authorized" : "ready"
              end
      { "state" => state, "locked" => @locked, "lock_marker_error" => @marker_error }
    end

    # Challenge bookkeeping, used by AuthContext.
    def register_challenge(challenge, cancelled)
      @state_mutex.synchronize do
        raise AgentError.new("CANCELLED", "authentication was cancelled") if cancelled.call

        @challenge = challenge
      end
      @logger.info("state: authenticating")
    end

    def unregister_challenge(challenge)
      @state_mutex.synchronize { @challenge = nil if @challenge.equal?(challenge) }
    end

    private

    def finish_unlock(epoch)
      @state_mutex.synchronize do
        raise AgentError.new("CANCELLED", "locked again while unlocking") unless @lock_epoch == epoch

        @marker.remove!
        @locked = false
      end
      @logger.info("state: unlocked")
    rescue InsecurePathError, SystemCallError
      @backend.lock.each { |w| @logger.warn(w) }
      raise AgentError.new("PERSIST_FAILED",
                           "authenticated, but the lock marker could not be removed; the agent stays locked")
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
      raise AgentError.new("LOCK_MARKER_INVALID", marker_error_message) if @marker_error
      raise AgentError.new("LOCKED", locked_message) if @locked && auth
    end

    def cancel_challenge
      @challenge&.cancel
    end

    def locked_message
      "op-agent is locked; run `op-agent unlock` (or `op signin`) to unlock"
    end

    def marker_error_message
      "the lock marker is not trustworthy (#{@marker_error}); inspect and remove it manually, then restart the agent"
    end
  end
end
