# frozen_string_literal: true

require "securerandom"

module OpAgent
  # The client side of the IPC protocol, including the terminal part of
  # the Linux sign-in handshake (see AuthContext).
  #
  # A client is for one account, so that everything one command asks for
  # comes from the same.
  class Client
    # An agent of another protocol version closes the connection without
    # an answer.
    CLOSED_MESSAGE = "the agent closed the connection; if op-agent was updated, run `op-agent restart`"
    TTY_PATH = "/dev/tty"
    POLL = 0.1

    # Sends one message on an open socket and returns the reply. For
    # messages that never trigger authentication (status, lock, stop).
    def self.call(socket, config, message, timeout: config.request_timeout + 5, version: Protocol::VERSION)
      id = SecureRandom.uuid
      Protocol.write(socket, message.merge("id" => id), max_size: config.max_frame_size,
                                                        timeout: config.request_timeout, version: version)
      response = Protocol.read(socket, max_size: config.max_frame_size, timeout: timeout, version: version)
      raise AgentUnavailableError, CLOSED_MESSAGE if response.nil?
      raise ProtocolError, "response does not match the request" unless response["id"] == id

      response
    end

    # +account+ is any name of a configured account; the agent takes nil
    # for the default account.
    def initialize(config, account: nil, lifecycle: Lifecycle.new(config), tty_path: TTY_PATH)
      @config = config
      @account = account
      @lifecycle = lifecycle
      @tty_path = tty_path
    end

    def execute(command, args, stdin: nil)
      operation = { "command" => command, "args" => args }
      operation["stdin_b64"] = Protocol.encode_bytes(stdin) if stdin
      request({ "type" => "execute", "account" => @account, "operation" => operation })
    end

    def resolve(references)
      timeout = (references.size * @config.command_timeout) + default_timeout
      request({ "type" => "resolve", "account" => @account, "references" => references }, timeout: timeout)
    end

    def unlock
      request({ "type" => "unlock", "account" => @account })
    end

    # Returns the final frame (result, resolved, ok or error).
    def request(message, timeout: default_timeout)
      socket = @lifecycle.connect_or_start
      tty = open_tty
      id = SecureRandom.uuid
      Protocol.write(socket, message.merge("id" => id, "interactive" => !tty.nil?),
                     max_size: @config.max_frame_size, timeout: @config.request_timeout)
      loop do
        frame = Protocol.read(socket, max_size: @config.max_frame_size, timeout: timeout)
        raise AgentUnavailableError, CLOSED_MESSAGE if frame.nil?
        raise ProtocolError, "response does not match the request" unless frame["id"] == id
        return frame unless frame["type"] == "auth_required"

        sign_in(socket, frame, tty)
      end
    ensure
      socket&.close
      tty&.close
    end

    private

    def default_timeout
      (@config.command_timeout * 2) + @config.auth_timeout + 30
    end

    def open_tty
      File.open(@tty_path, "r+")
    rescue SystemCallError
      nil
    end

    # Runs the official sign-in with the terminal for the prompt and the
    # agent's pipe as stdout, then reports how it ended.
    def sign_in(socket, frame, tty)
      token_writer = Native.recv_io(socket)
      raise ProtocolError, "sign-in requested without a terminal" unless tty

      label, account = frame.values_at("label", "account")
      tty.write("op-agent: sign in to 1Password account #{label == account ? account : "#{label} (#{account})"}\n")
      status = run_signin(socket, frame, tty, token_writer)
      return if status == :agent_message

      report = status.is_a?(Integer) ? { "status" => "exited", "exit_code" => status } : { "status" => status.to_s }
      Protocol.write(socket, { "type" => "auth_result", "id" => frame["id"], "challenge" => frame["challenge"] }
                               .merge(report), max_size: @config.max_frame_size, timeout: @config.request_timeout)
    ensure
      token_writer&.close unless token_writer&.closed?
    end

    def run_signin(socket, frame, tty, token_writer)
      @config.verify_executable!(wrapper_paths: Lifecycle::WRAPPER_BINS)
      exe = @config.executable
      pid = Process.spawn(signin_env, [exe, exe], "signin", "--raw", "--account", frame["account"].to_s,
                          in: tty, out: token_writer, err: tty, unsetenv_others: true, close_others: true)
      token_writer.close
      wait_signin(pid, socket, Protocol.deadline(frame["timeout"].to_f))
    rescue ConfigError, SystemCallError => e
      tty.write("op-agent: cannot run the official CLI: #{e.message}\n")
      :failed
    end

    def wait_signin(pid, socket, deadline)
      loop do
        _, status = Process.wait2(pid, Process::WNOHANG)
        return status.exitstatus || :failed if status

        if IO.select([socket], nil, nil, POLL)
          stop_child(pid)
          return :agent_message
        end
        if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          stop_child(pid)
          return :timeout
        end
      end
    rescue Interrupt
      stop_child(pid)
      :cancelled
    end

    def stop_child(pid)
      Process.kill(:TERM, pid)
      Process.wait(pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end

    def signin_env
      env = Backends.minimal_env
      env["TERM"] = ENV["TERM"] if ENV["TERM"]
      env
    end
  end
end
