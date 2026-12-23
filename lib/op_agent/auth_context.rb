# frozen_string_literal: true

require "securerandom"

module OpAgent
  # Per-request context handed to a backend.
  #
  # For the Linux backend it carries out the sign-in handshake:
  #
  # 1. The agent sends an auth_required frame with a one-time challenge,
  #    followed by the write end of a fresh pipe (UNIXSocket#send_io).
  # 2. The client runs the official `op signin --raw` with the user's
  #    terminal as stdin and stderr and that pipe as stdout, so the token
  #    goes straight to the agent and never passes through the client.
  # 3. The client reports the exit status in an auth_result frame that
  #    names the challenge. The token is accepted only if the challenge
  #    matches, the status is a clean exit and the pipe produced a single
  #    well-formed line.
  class AuthContext
    TOKEN_LIMIT = 8192
    TOKEN_PATTERN = /\A[!-~]{8,4096}\z/
    MAX_HANDSHAKES = 2
    PIPE_GRACE = 5

    # One authentication attempt. #cancel can be called from another
    # thread (lock or shutdown) to abort the wait.
    class Challenge
      attr_reader :id, :cancel_reader

      def initialize
        @id = SecureRandom.hex(16)
        @cancel_reader, @cancel_writer = IO.pipe
      end

      def cancel
        @cancel_writer.write_nonblock("x", exception: false)
      rescue IOError
        nil
      end

      def cancelled?
        IO.select([@cancel_reader], nil, nil, 0) ? true : false
      end

      def close
        [@cancel_reader, @cancel_writer].each { |io| io.close unless io.closed? }
      end
    end

    attr_reader :cancelled

    def initialize(session:, socket:, request:, cancelled:, config:, interactive:)
      @session = session
      @socket = socket
      @request = request
      @cancelled = cancelled
      @config = config
      @interactive = interactive
      @handshakes = 0
    end

    def interactive? = @interactive

    def request_token(account:)
      unless interactive?
        raise AgentError.new("AUTH_REQUIRED",
                             "sign-in required, but this client has no terminal; " \
                             "run `#{@config.unlock_command(@session.account)}` in a terminal")
      end
      raise AgentError.new("AUTH_FAILED", "too many sign-in attempts in one request") if @handshakes >= MAX_HANDSHAKES

      @handshakes += 1
      challenge = Challenge.new
      @session.register_challenge(challenge, @cancelled)
      begin
        handshake(challenge, account)
      ensure
        @session.unregister_challenge(challenge)
        challenge.close
      end
    end

    private

    def handshake(challenge, account)
      token_reader, token_writer = IO.pipe
      deadline = Protocol.deadline(@config.auth_timeout)
      send_challenge(challenge, account, token_writer)
      token_writer.close
      token_thread = Thread.new { read_token(token_reader, challenge, deadline) }
      verify_result!(wait_for_result(challenge, deadline), challenge)
      token = token_thread.join(PIPE_GRACE) ? token_thread.value : nil
      raise AgentError.new("AUTH_FAILED", "sign-in did not produce a session token") unless token

      token
    ensure
      [token_reader, token_writer].each { |io| io&.close unless io&.closed? }
      token_thread&.join(1)
    end

    def send_challenge(challenge, account, token_writer)
      frame = { "type" => "auth_required", "id" => @request["id"], "challenge" => challenge.id,
                "account" => account, "label" => @session.account.label, "timeout" => @config.auth_timeout }
      Protocol.write(@socket, frame, max_size: @config.max_frame_size, timeout: @config.request_timeout)
      Native.send_io(@socket, token_writer)
    rescue ProtocolError, SystemCallError, IOError
      raise AgentError.new("AUTH_CANCELLED", "the client disconnected")
    end

    def wait_for_result(challenge, deadline)
      left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise AgentError.new("AUTH_TIMEOUT", "sign-in timed out") if left <= 0

      ready, = IO.select([@socket, challenge.cancel_reader], nil, nil, left)
      raise AgentError.new("AUTH_TIMEOUT", "sign-in timed out") if ready.nil?
      raise AgentError.new("CANCELLED", "sign-in was cancelled by a lock or shutdown") if challenge.cancelled?

      message = Protocol.read(@socket, max_size: @config.max_frame_size, timeout: @config.request_timeout)
      raise AgentError.new("AUTH_CANCELLED", "the client disconnected during sign-in") if message.nil?

      message
    rescue ProtocolError
      raise AgentError.new("AUTH_CANCELLED", "the client disconnected during sign-in")
    end

    def verify_result!(message, challenge)
      unless message["type"] == "auth_result" && message["id"] == @request["id"] &&
             message["challenge"] == challenge.id
        raise AgentError.new("AUTH_FAILED", "unexpected sign-in result")
      end
      raise AgentError.new("CANCELLED", "sign-in was cancelled by a lock or shutdown") if @cancelled.call
      raise AgentError.new("AUTH_CANCELLED", "sign-in was cancelled") if message["status"] == "cancelled"
      return if message["status"] == "exited" && message["exit_code"] == 0

      raise AgentError.new("AUTH_FAILED", "sign-in failed (exit #{message["exit_code"].inspect})")
    end

    # Returns the token, or nil if the output is not a single plausible
    # token line.
    def read_token(io, challenge, deadline)
      buffer = +"".b
      loop do
        left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return nil if left <= 0

        ready, = IO.select([io, challenge.cancel_reader], nil, nil, left)
        return nil if ready.nil? || challenge.cancelled?

        buffer << io.sysread(4096)
        return nil if buffer.bytesize > TOKEN_LIMIT
      end
    rescue EOFError
      token = buffer.chomp
      token.match?(TOKEN_PATTERN) ? token.force_encoding(Encoding::UTF_8) : nil
    rescue IOError
      nil
    end
  end
end
