# frozen_string_literal: true

module OpAgent
  module Cli
    # The `op-agent` command: process management and lock state.
    class AgentCommand
      NOT_RUNNING = 3
      USAGE_ERROR = 2

      HELP = <<~TEXT.freeze
        op-agent #{VERSION} - per-user agent for the 1Password CLI

        Usage:
          op-agent start      start the agent in the background (no sign-in)
          op-agent serve      run the agent in the foreground
          op-agent status     show whether the agent runs and its lock state
          op-agent unlock     sign in if needed and clear an explicit lock
          op-agent lock       discard credentials and refuse requests until unlocked
          op-agent stop       stop the agent
          op-agent restart    stop and start the agent
          op-agent version    show the version
          op-agent init --backend linux|windows [--executable PATH] [--account ACCOUNT] [--force]
                              write the configuration file
          op-agent completion bash
                              print the shell completion script

        Configuration: #{Config.default_path} (override with OP_AGENT_CONFIG)
      TEXT

      def initialize(stdout: $stdout, stderr: $stderr)
        @stdout = stdout
        @stderr = stderr
        @output = Output.new(stdout: stdout, stderr: stderr)
      end

      def call(argv)
        command = argv.first
        if argv.size > 1 && !%w[serve init completion].include?(command)
          raise UsageError, "unexpected arguments: #{argv.drop(1).join(" ")}"
        end

        run_command(command, argv.drop(1))
      rescue UsageError => e
        @output.error(e.message)
        USAGE_ERROR
      rescue Error, SystemCallError => e
        @output.error(e.message)
      end

      private

      def run_command(command, rest)
        case command
        when nil, "help", "-h", "--help" then print_help
        when "version", "--version" then print_line("op-agent #{VERSION}")
        when "start" then start
        when "serve" then serve(rest)
        when "status" then status
        when "unlock" then unlock
        when "lock" then lock
        when "stop" then stop
        when "restart" then restart
        when "init" then Commands::Init.new(stdout: @stdout).call(rest)
        when "completion" then completion(rest)
        else raise UsageError, "unknown command: #{command} (see `op-agent help`)"
        end
      end

      def start
        result = lifecycle.start
        print_line(result == :started ? "op-agent started" : "op-agent is already running")
      end

      def serve(rest)
        detach = rest == ["--detach"]
        raise UsageError, "unexpected arguments: #{rest.join(" ")}" unless rest.empty? || detach

        result = lifecycle.serve(detach: detach)
        result == :already_running && !detach ? @output.error("another agent is already running") : 0
      end

      def status
        socket = lifecycle.connect
        return offline_status unless socket

        frame = begin
          Client.call(socket, config, { "type" => "status" })
        ensure
          socket.close
        end
        print_line("op-agent: running (pid #{frame["pid"]}, backend #{frame["backend"]})")
        print_line("state: #{describe_state(frame)}")
        print_line("lock marker: #{frame["lock_marker_error"]}") if frame["lock_marker_error"]
        0
      end

      def offline_status
        print_line("op-agent: not running (starts on the next op command)")
        print_line("lock: #{offline_lock_state}")
        NOT_RUNNING
      end

      # The default account's, as the agent shows it.
      def offline_lock_state
        state = lifecycle.lock_store.read
        return "not locked" if !state.all && state.ids.empty?

        locked = state.all || state.locked?(lifecycle.account_ids.fetch(config.default_account.label))
        locked ? "locked (run `op-agent unlock`)" : "not locked"
      rescue InsecurePathError => e
        "invalid lock state: #{e.message}"
      rescue ConfigError => e
        "locked, as #{AccountLocks::UNIDENTIFIED} (#{e.message})"
      end

      def describe_state(frame)
        state = frame["state"]
        return "#{state} (authorization is managed by the 1Password app)" if frame["authorization"] == "external" &&
                                                                             state == "ready"

        state
      end

      def unlock
        frame = Client.new(config, lifecycle: lifecycle).unlock
        return @output.emit(frame) unless frame["type"] == "ok"

        print_line("op-agent: unlocked")
      end

      def lock
        socket = lifecycle.connect
        if socket.nil?
          warnings = lifecycle.lock_offline
          if warnings
            warnings.each { |w| @output.warn(w) }
            return print_line("op-agent: locked (agent not running)")
          end

          socket = lifecycle.connect_or_start
        end
        frame = begin
          Client.call(socket, config, { "type" => "lock" }, timeout: config.command_timeout + 30)
        ensure
          socket.close
        end
        return @output.emit(frame) unless frame["type"] == "ok"

        Array(frame["warnings"]).each { |w| @output.warn(w) }
        print_line("op-agent: locked")
      end

      def stop
        print_line(lifecycle.stop == :stopped ? "op-agent stopped" : "op-agent is not running")
      end

      def restart
        lifecycle.stop
        lifecycle.start
        print_line("op-agent restarted")
      end

      def completion(rest)
        raise UsageError, "usage: op-agent completion #{Completion::SHELLS.join("|")}" unless rest.size == 1

        @stdout.write(Completion.script(rest.first))
        0
      end

      def print_help
        @stdout.write(HELP)
        0
      end

      def print_line(text)
        @stdout.write("#{text}\n")
        0
      end

      def config
        @config ||= Config.load
      end

      def lifecycle
        @lifecycle ||= Lifecycle.new(config)
      end
    end
  end
end
