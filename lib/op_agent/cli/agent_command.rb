# frozen_string_literal: true

module OpAgent
  module Cli
    # The `op-agent` command: process management and lock state.
    class AgentCommand
      NOT_RUNNING = 3
      USAGE_ERROR = 2
      ACCOUNT_COMMANDS = %w[status unlock lock].freeze

      HELP = <<~TEXT.freeze
        op-agent #{VERSION} - per-user agent for the 1Password CLI

        Usage:
          op-agent start      start the agent in the background (no sign-in)
          op-agent serve      run the agent in the foreground
          op-agent status [--account ACCOUNT]
                              show whether the agent runs and the state of every account
          op-agent unlock [--account ACCOUNT]
                              sign in if needed and clear an explicit lock; without
                              --account, of OP_ACCOUNT or the default account
          op-agent lock [--account ACCOUNT]
                              discard credentials and refuse requests until unlocked,
                              for every account unless --account is given
          op-agent stop       stop the agent
          op-agent restart    stop and start the agent
          op-agent version    show the version
          op-agent init --backend linux|windows [--executable PATH] [--force]
                        [--account [LABEL=]ACCOUNT]... [--default-account LABEL]
                              write the configuration file; repeat --account to
                              use several accounts
          op-agent completion bash
                              print the shell completion script

        Configuration: #{Config.default_path} (override with OP_AGENT_CONFIG)
      TEXT

      def initialize(stdout: $stdout, stderr: $stderr, env: ENV.to_h)
        @stdout = stdout
        @stderr = stderr
        @env = env
        @output = Output.new(stdout: stdout, stderr: stderr)
      end

      def call(argv)
        command, *rest = argv
        return run_account_command(command, rest) if ACCOUNT_COMMANDS.include?(command)

        unless rest.empty? || %w[serve init completion].include?(command)
          raise UsageError, "unexpected arguments: #{rest.join(" ")}"
        end

        run_command(command, rest)
      rescue UsageError => e
        @output.error(e.message)
        USAGE_ERROR
      rescue Error, SystemCallError => e
        @output.error(e.message)
      end

      # Unlocks the account +name+ identifies, or the default account for
      # nil.
      def unlock(name)
        frame = Client.new(config, account: name, lifecycle: lifecycle).unlock
        return @output.emit(frame) unless frame["type"] == "ok"

        print_line("op-agent: unlocked#{labels(frame["accounts"])}")
      end

      # Locks the accounts of +target+, the scope and account of a request.
      def lock(target)
        socket = lifecycle.connect
        if socket.nil?
          accounts = offline_accounts(target)
          warnings = lifecycle.lock_offline(accounts)
          return locked_offline(target, accounts, warnings) if warnings

          socket = lifecycle.connect_or_start
        end
        frame = begin
          Client.call(socket, config, target.merge("type" => "lock"), timeout: config.command_timeout + 30)
        ensure
          socket.close
        end
        return @output.emit(frame) unless frame["type"] == "ok"

        Array(frame["warnings"]).each { |w| @output.warn(w) }
        print_line("op-agent: locked#{labels(frame["accounts"]) unless target["scope"] == "all"}")
      end

      private

      # Unlike in op, an empty name is an error here: `lock` without an
      # account means every account.
      def extract_account(args)
        name, rest = AccountOption.extract(args)
        raise UsageError, "--account must not be empty" if name.nil? && rest.size < args.size

        [name, rest]
      end

      # The scope of lock and status, which OP_ACCOUNT does not narrow.
      def scope(account)
        account ? { "scope" => "account", "account" => account } : { "scope" => "all" }
      end

      # Names the accounts when there are several to tell apart.
      def labels(names)
        config.accounts.size > 1 ? " #{names.join(", ")}" : ""
      end

      def run_account_command(command, args)
        account, rest = extract_account(args)
        raise UsageError, "unexpected arguments: #{rest.join(" ")}" unless rest.empty?

        case command
        when "status" then status(scope(account))
        when "unlock" then unlock(account || AccountOption.from_env(@env))
        else lock(scope(account))
        end
      end

      def run_command(command, rest)
        case command
        when nil, "help", "-h", "--help" then print_help
        when "version", "--version" then print_line("op-agent #{VERSION}")
        when "start" then start
        when "serve" then serve(rest)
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

      def status(target)
        socket = lifecycle.connect
        return offline_status(target) unless socket

        frame = begin
          Client.call(socket, config, target.merge("type" => "status"))
        ensure
          socket.close
        end
        return @output.emit(frame) unless frame["type"] == "status_result"

        accounts = frame["accounts"]
        print_line("op-agent: running (pid #{frame["pid"]}, backend #{frame["backend"]})")
        print_states("state", accounts.map { |a| [a["label"], a["default"], describe_state(a)] })
        error = accounts.first["lock_marker_error"]
        print_line("lock marker: #{error}") if error
        0
      end

      def offline_status(target)
        accounts = offline_accounts(target)
        states = offline_lock_states(accounts)
        print_line("op-agent: not running (starts on the next op command)")
        print_states("lock", accounts.map { |a| [a.label, a == config.default_account, states.fetch(a.label)] })
        NOT_RUNNING
      end

      # One line for a single account, or a table of [label, default, state]
      # when there are several to tell apart.
      def print_states(name, rows)
        return print_line("#{name}: #{rows.first.last}") if config.accounts.size == 1 && rows.size == 1

        width = rows.map { |row| row.first.length }.push(7).max
        print_line("#{"ACCOUNT".ljust(width)}  DEFAULT  #{name.upcase}")
        rows.each do |label, default, state|
          print_line("#{label.ljust(width)}  #{(default ? "*" : "").ljust(7)}  #{state}")
        end
        0
      end

      # The accounts of a request's scope while no agent runs.
      def offline_accounts(target)
        target["scope"] == "all" ? config.accounts : [lifecycle.resolve_account(target["account"])]
      end

      # The state of each account by label, as the agent would start.
      def offline_lock_states(accounts)
        state = lifecycle.lock_store.read
        ids = lifecycle.account_ids unless state.all || state.ids.empty?
        accounts.to_h do |account|
          locked = state.all || (ids && state.locked?(ids.fetch(account.label)))
          [account.label, locked ? "locked (run `#{config.unlock_command(account)}`)" : "not locked"]
        end
      rescue InsecurePathError => e
        accounts.to_h { |account| [account.label, "invalid lock state: #{e.message}"] }
      rescue ConfigError => e
        accounts.to_h { |account| [account.label, "locked, as #{AccountLocks::UNIDENTIFIED} (#{e.message})"] }
      end

      def describe_state(account)
        state = account["state"]
        return "#{state} (authorization is managed by the 1Password app)" if account["authorization"] == "external" &&
                                                                             state == "ready"

        state
      end

      def locked_offline(target, accounts, warnings)
        warnings.each { |w| @output.warn(w) }
        names = labels(accounts.map(&:label)) unless target["scope"] == "all"
        print_line("op-agent: locked#{names} (agent not running)")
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

        # The script itself asks for the labels, so the help leaves it out.
        @stdout.write(rest == ["labels"] ? Completion.labels : Completion.script(rest.first))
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
