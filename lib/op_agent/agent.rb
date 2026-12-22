# frozen_string_literal: true

require "socket"
require "securerandom"

module OpAgent
  # The long-running agent: accepts IPC connections, serializes backend
  # operations and owns the lock state.
  #
  # Each connection is handled in its own thread. Operations that reach
  # the backend (execute, resolve, unlock) take a single slot, so at most
  # one runs at a time and at most one authentication is in progress.
  # status, lock and stop do not wait for the slot.
  class Agent
    attr_reader :marker_error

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
      @handlers = []
      @account_matcher = AccountMatcher.new(config: config, backend: backend)
      @wakeup_r, @wakeup_w = IO.pipe
    end

    def restore_lock_state
      @locked = @marker.locked?
    rescue InsecurePathError => e
      @locked = true
      @marker_error = e.message
    end

    def locked? = @locked

    def stopping? = @stopping

    # Serves connections until #request_shutdown is called.
    def serve(server)
      restore_lock_state
      @logger.info("agent started (backend=#{@backend.name}, locked=#{@locked})")
      accept_loop(server)
    ensure
      shutdown
    end

    # Safe to call from a signal handler.
    def request_shutdown
      @wakeup_w.write_nonblock("x", exception: false)
    end

    private

    def accept_loop(server)
      loop do
        ready, = IO.select([server, @wakeup_r])
        break if ready.include?(@wakeup_r)

        socket = server.accept_nonblock(exception: false)
        next if socket == :wait_readable

        @handlers.select!(&:alive?)
        @handlers << Thread.new(socket) { |s| handle_connection(s) }
      end
    end

    def shutdown
      @stopping = true
      @state_mutex.synchronize { cancel_challenge }
      @runner.abort_all
      acquired = @slot.pop(timeout: @config.request_timeout)
      @backend.lock.each { |w| @logger.warn(w) }
      @slot << :slot if acquired
      @handlers.each { |t| t.join(1) }
      @logger.info("agent stopped")
    end

    def handle_connection(socket)
      uid = Native.peer_uid(socket)
      unless uid == Process.uid
        @logger.warn("rejected connection from uid #{uid}")
        return
      end

      request = Protocol.read(socket, max_size: @config.max_frame_size, timeout: @config.request_timeout)
      return if request.nil?

      dispatch(socket, request)
    rescue ProtocolError => e
      @logger.warn("protocol error: #{e.message}")
    rescue StandardError => e
      @logger.error("internal error: #{e.class}")
      safe_reply(socket, request, error_frame("INTERNAL", "internal agent error"))
    ensure
      socket.close unless socket.closed?
    end

    def dispatch(socket, request)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      type = request["type"]
      case type
      when "status" then reply(socket, request, status_frame)
      when "execute" then handle_execute(socket, request)
      when "resolve" then handle_resolve(socket, request)
      when "check_account" then handle_check_account(socket, request)
      when "unlock" then handle_unlock(socket, request)
      when "lock" then handle_lock(socket, request)
      when "stop" then handle_stop(socket, request)
      else raise AgentError.new("INVALID_REQUEST", "unexpected message type")
      end
      log_operation(request, started, "ok")
    rescue AgentError => e
      log_operation(request, started, e.code)
      safe_reply(socket, request, error_frame(e.code, e.message))
    end

    def handle_execute(socket, request)
      operation_spec = request["operation"]
      raise AgentError.new("INVALID_REQUEST", "missing operation") unless operation_spec.is_a?(Hash)

      stdin = operation_spec["stdin_b64"] && Protocol.decode_bytes(operation_spec["stdin_b64"])
      operation = CommandPolicy.build(operation_spec["command"], operation_spec["args"], stdin: stdin)
      context = new_context(socket, request)
      with_slot(context, auth: operation.auth?) do
        execution = @backend.execute(operation, context: context)
        respond_unless_cancelled(socket, request, context, result_frame(execution))
      end
    end

    # Reads every reference with `read --no-newline`; either all values are
    # returned or none.
    def handle_resolve(socket, request)
      references = request["references"]
      unless CommandPolicy.string_list?(references) && !references.empty?
        raise AgentError.new("INVALID_REQUEST", "references must be a non-empty list of strings")
      end

      operations = references.map { |ref| CommandPolicy.build("read", ["--no-newline", ref]) }
      context = new_context(socket, request)
      with_slot(context, auth: true) do
        values = operations.each_with_index.map do |operation, index|
          execution = @backend.execute(operation, context: context)
          unless execution.result.success?
            return respond_unless_cancelled(socket, request, context,
                                            result_frame(execution).merge("failed_index" => index))
          end

          Protocol.encode_bytes(execution.result.stdout)
        end
        respond_unless_cancelled(socket, request, context, { "type" => "resolved", "values_b64" => values })
      end
    end

    def handle_check_account(socket, request)
      @account_matcher.verify!(request["account"])
      reply(socket, request, { "type" => "ok", "warnings" => [] })
    end

    def handle_unlock(socket, request)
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
      reply(socket, request, { "type" => "ok", "warnings" => [] })
    end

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

    def handle_lock(socket, request)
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

      reply(socket, request, { "type" => "ok", "warnings" => warnings })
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

    def handle_stop(socket, request)
      reply(socket, request, { "type" => "ok", "warnings" => [] })
      @stopping = true
      request_shutdown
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

    def respond_unless_cancelled(socket, request, context, frame)
      raise AgentError.new("LOCKED", locked_message) if context.cancelled.call && @locked
      raise AgentError.new("SHUTTING_DOWN", "the agent is shutting down") if context.cancelled.call

      reply(socket, request, frame)
    end

    def new_context(socket, request, epoch: nil)
      epoch ||= @state_mutex.synchronize { @lock_epoch }
      cancelled = if request["type"] == "unlock"
                    -> { @stopping || @lock_epoch != epoch }
                  else
                    -> { @stopping || @locked || @lock_epoch != epoch }
                  end
      AuthContext.new(agent: self, socket: socket, request: request, cancelled: cancelled,
                      config: @config, interactive: request["interactive"] == true)
    end

    def status_frame
      state = if @marker_error then "invalid_lock_marker"
              elsif @locked then "locked"
              elsif @challenge then "authenticating"
              else @backend.status.fetch("authorization") == "authorized" ? "authorized" : "ready"
              end
      { "type" => "status_result", "pid" => Process.pid, "backend" => @backend.name, "state" => state,
        "locked" => @locked, "lock_marker_error" => @marker_error, "agent_version" => VERSION }
        .merge(@backend.status)
    end

    def result_frame(execution)
      result = execution.result
      { "type" => "result", "exit_code" => result.exit_code, "termsig" => result.termsig,
        "stdout_b64" => Protocol.encode_bytes(result.stdout), "stderr_b64" => Protocol.encode_bytes(result.stderr),
        "auth_hint" => execution.auth_hint }
    end

    def error_frame(code, message)
      { "type" => "error", "code" => code, "message" => message }
    end

    def reply(socket, request, frame)
      Protocol.write(socket, frame.merge("id" => request["id"]), max_size: @config.max_frame_size,
                                                                 timeout: @config.request_timeout)
    end

    def safe_reply(socket, request, frame)
      return if socket.closed?

      reply(socket, request || { "id" => "unknown" }, frame)
    rescue ProtocolError, IOError, SystemCallError
      nil
    end

    def locked_message
      "op-agent is locked; run `op-agent unlock` (or `op signin`) to unlock"
    end

    def marker_error_message
      "the lock marker is not trustworthy (#{@marker_error}); inspect and remove it manually, then restart the agent"
    end

    # Logs only the kind of request, its outcome and duration.
    def log_operation(request, started, outcome)
      kind = request["type"]
      kind = "#{kind}:#{request.dig("operation", "command")}" if kind == "execute"
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      @logger.info(format("%<kind>s %<outcome>s %<ms>dms", kind: kind, outcome: outcome, ms: elapsed * 1000))
    end

    # Challenge bookkeeping, used by AuthContext.
    public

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

    def cancel_challenge
      @challenge&.cancel
    end
  end
end
