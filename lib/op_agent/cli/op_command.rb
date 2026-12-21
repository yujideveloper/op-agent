# frozen_string_literal: true

module OpAgent
  module Cli
    # The `op` wrapper. Supported commands go through the agent; anything
    # else is refused rather than passed to the official CLI.
    class OpCommand
      # Aliases the official CLI accepts for `item list` and `vault list`.
      SUBCOMMAND_ALIASES = { "ls" => "list" }.freeze

      HELP = <<~TEXT.freeze
        op (op-agent #{VERSION}) - 1Password CLI wrapper backed by a per-user agent

        Supported commands:
          op read REFERENCE [-n] [-o FILE [--file-mode MODE] [-f]]
          op item get ITEM [--vault VAULT] [--fields FIELDS] [--otp] [--include-archive] [--format FORMAT]
          op item list|ls [--vault VAULT] [--categories LIST] [--tags LIST] [--long] [--include-archive] [--format FORMAT]
          op vault get VAULT [--format FORMAT]
          op vault list|ls [--format FORMAT]
          op inject [-i FILE] [-o FILE [--file-mode MODE] [-f]]
          op run [--no-masking] [--env-file FILE]... -- COMMAND [ARGS...]
          op signin     same as `op-agent unlock`
          op signout    same as `op-agent lock` (stays locked across restarts)
          op --version  the official CLI's version (`op-agent version` shows op-agent's)

        Global options accepted by read, item and vault: --format, --iso-timestamps, --no-color.
        --account is accepted by every command when it names the account op-agent serves.
        Use the official CLI directly for account setup and other commands.
      TEXT

      def initialize(stdin: $stdin, stdout: $stdout, stderr: $stderr, env: ENV.to_h)
        @stdin = stdin
        @stdout = stdout
        @stderr = stderr
        @env = env
        @output = Output.new(stdout: stdout, stderr: stderr)
      end

      def call(argv)
        return help if argv.empty? || argv.first == "help" || help_option?(argv)

        # --account is a global option: it may come before the command too.
        account, argv = extract_account(argv)
        return help if argv.empty? || argv.first == "help"

        status = check_account(account) if account
        return status if status

        return version if [["--version"], ["-v"]].include?(argv)

        dispatch(argv)
      rescue Commands::Run::ResolveFailed => e
        e.exit_code
      rescue Error, SystemCallError => e
        # Usage errors and a command that op run cannot start exit with 1,
        # as in the official CLI.
        @output.error(e.message)
      end

      private

      def dispatch(argv)
        command, *rest = argv
        case command
        when "read" then read(rest)
        when "item", "vault"
          execute("#{command} #{SUBCOMMAND_ALIASES.fetch(rest.first, rest.first)}", rest.drop(1))
        when "inject" then Commands::Inject.new(client: client, output: @output, stdin: @stdin,
                                                max_input: (config.max_frame_size * 3 / 4) - 4096).call(rest)
        when "run"
          Commands::Run.new(client: client, output: @output, env: @env, stdout: @stdout, stderr: @stderr).call(rest)
        when "signin" then signin(rest)
        when "signout" then signout(rest)
        else raise UsageError, "unsupported command: #{command} (see `op --help`)"
        end
      end

      # Arguments after `--` are the command's own, as in the official CLI.
      def help_option?(argv)
        argv.take_while { |arg| arg != "--" }.intersect?(%w[-h --help])
      end

      # Takes --account out of the options, which end at `--` for op run.
      # The agent always runs the official CLI with its own account, so the
      # option is only checked against it, never passed on.
      def extract_account(args)
        accounts = []
        rest = []
        queue = args.dup
        until queue.empty?
          arg = queue.shift
          if arg == "--"
            rest.push(arg, *queue)
            break
          end

          name, inline = arg.split("=", 2)
          if name == "--account"
            accounts << (inline || queue.shift || raise(UsageError, "--account requires a value"))
          else
            rest << arg
          end
        end
        # An empty value means no account, as in the official CLI.
        accounts.reject!(&:empty?)
        raise UsageError, "--account was given different values" if accounts.uniq.size > 1

        [accounts.first, rest]
      end

      # Returns an exit status when the agent does not serve +account+.
      def check_account(account)
        frame = client.check_account(account)
        @output.emit(frame) unless frame["type"] == "ok"
      end

      def execute(name, args)
        raise UsageError, "unsupported command: #{name} (see `op --help`)" unless CommandPolicy.supported?(name)

        @output.emit(client.execute(name, args))
      end

      # --out-file, --file-mode and --force are handled here so that the
      # official CLI never writes files on the agent's side.
      def read(args)
        out_file = nil
        mode = SecureFileWriter::DEFAULT_MODE
        force = false
        passthrough = []
        queue = args.dup
        until queue.empty?
          arg = queue.shift
          name, inline = arg.start_with?("--") ? arg.split("=", 2) : [arg, nil]
          case name
          when "-o", "--out-file" then out_file = inline || queue.shift || raise(UsageError, "#{name} requires a value")
          when "--file-mode"
            mode = SecureFileWriter.parse_mode(inline || queue.shift || raise(UsageError,
                                                                              "--file-mode requires a value"))
          when "-f", "--force" then force = true
          else passthrough << arg
          end
        end

        frame = client.execute("read", passthrough)
        return @output.emit(frame) unless out_file && @output.success?(frame)

        @output.emit(frame, write_stdout: false)
        @output.write_file(out_file, Protocol.decode_bytes(frame["stdout_b64"]), mode: mode, force: force)
      end

      def signin(args)
        raise UsageError, "op signin takes no options here; op-agent never prints session tokens" unless args.empty?

        AgentCommand.new(stdout: @stdout, stderr: @stderr).call(["unlock"])
      end

      def signout(args)
        raise UsageError, "op signout takes no options here" unless args.empty?

        AgentCommand.new(stdout: @stdout, stderr: @stderr).call(["lock"])
      end

      # Prints the official CLI's version only, as the official CLI does, so
      # that scripts reading it keep working. `op-agent version` shows the
      # wrapper's version.
      def version
        @output.emit(client.execute("version", []))
      end

      def help
        @stdout.write(HELP)
        0
      end

      def config
        @config ||= Config.load
      end

      def client
        @client ||= Client.new(config)
      end
    end
  end
end
