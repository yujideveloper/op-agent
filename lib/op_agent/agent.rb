# frozen_string_literal: true

require "socket"
require "securerandom"

module OpAgent
  # The long-running agent: accepts IPC connections and hands each request
  # to the session of the account it is for, which serializes backend
  # operations and owns the lock state.
  #
  # Requests do not name an account yet: operations go to the default
  # account, which --account may only confirm, and a lock is for every
  # account.
  #
  # Each connection is handled in its own thread.
  class Agent
    def initialize(config:, registry:, logger:)
      @config = config
      @registry = registry
      @logger = logger
      @handlers = []
      @wakeup_r, @wakeup_w = IO.pipe
    end

    # Serves connections until #request_shutdown is called.
    def serve(server)
      @registry.each(&:restore_lock_state)
      @logger.info("agent started (backend=#{@registry.backend_name}, locked=#{@registry.default.locked?})")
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
      @registry.shutdown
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
      session = @registry.default
      session.execute([operation], auth: operation.auth?,
                                   build_context: context_for(session, socket, request)) do |executions|
        reply(socket, request, result_frame(executions.first))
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
      session = @registry.default
      session.execute(operations, auth: true, build_context: context_for(session, socket, request)) do |executions|
        reply(socket, request, resolve_frame(executions))
      end
    end

    # A request without a name is malformed here, unlike in resolution,
    # where it means the default account.
    def handle_check_account(socket, request)
      name = request["account"]
      raise AgentError.new("INVALID_REQUEST", "account must be a non-empty string") if name.nil?

      session = @registry.session_for(name)
      unless session.equal?(@registry.default)
        raise AgentError.new("ACCOUNT_MISMATCH",
                             "account #{name} is configured as #{session.account.label}, but only the default " \
                             "account #{@registry.default.account.label} can be used yet")
      end
      reply(socket, request, { "type" => "ok", "warnings" => [] })
    end

    def handle_unlock(socket, request)
      session = @registry.default
      session.unlock(build_context: context_for(session, socket, request))
      reply(socket, request, { "type" => "ok", "warnings" => [] })
    end

    def handle_lock(socket, request)
      reply(socket, request, { "type" => "ok", "warnings" => @registry.lock })
    end

    def handle_stop(socket, request)
      reply(socket, request, { "type" => "ok", "warnings" => [] })
      @registry.stop!
      request_shutdown
    end

    # Builds the context through which an operation of +session+ signs in
    # with this client, from the session's cancellation check.
    def context_for(session, socket, request)
      lambda do |cancelled|
        AuthContext.new(session: session, socket: socket, request: request, cancelled: cancelled,
                        config: @config, interactive: request["interactive"] == true)
      end
    end

    def status_frame
      { "type" => "status_result", "pid" => Process.pid, "backend" => @registry.backend_name,
        "agent_version" => VERSION }.merge(@registry.default.status)
    end

    # All values, or the result of the first reference that failed.
    def resolve_frame(executions)
      failed = executions.last
      return result_frame(failed).merge("failed_index" => executions.size - 1) unless failed.result.success?

      { "type" => "resolved", "values_b64" => executions.map { |e| Protocol.encode_bytes(e.result.stdout) } }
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

    # Logs only the kind of request, its outcome and duration.
    def log_operation(request, started, outcome)
      kind = request["type"]
      kind = "#{kind}:#{request.dig("operation", "command")}" if kind == "execute"
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      @logger.info(format("%<kind>s %<outcome>s %<ms>dms", kind: kind, outcome: outcome, ms: elapsed * 1000))
    end
  end
end
