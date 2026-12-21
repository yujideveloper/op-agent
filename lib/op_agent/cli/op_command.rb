# frozen_string_literal: true

module OpAgent
  module Cli
    # The `op` wrapper. Supported commands go through the agent; anything
    # else is refused rather than passed to the official CLI.
    class OpCommand
      USAGE_ERROR = 2

      HELP = <<~TEXT.freeze
        op (op-agent #{VERSION}) - 1Password CLI wrapper backed by a per-user agent

        Supported commands:
          op read REFERENCE [-n] [-o FILE [--file-mode MODE] [-f]]
          op item get ITEM [--vault VAULT] [--fields FIELDS] [--otp] [--include-archive] [--format FORMAT]
          op item list [--vault VAULT] [--categories LIST] [--tags LIST] [--long] [--include-archive] [--format FORMAT]
          op vault get VAULT [--format FORMAT]
          op vault list [--format FORMAT]
          op inject [-i FILE] [-o FILE [--file-mode MODE] [-f]]
          op run --no-masking [--env-file FILE]... -- COMMAND [ARGS...]
          op signin     same as `op-agent unlock`
          op signout    same as `op-agent lock` (stays locked across restarts)
          op --version

        Global options accepted by read, item and vault: --format, --iso-timestamps, --no-color.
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
        return help if argv.empty? || argv.first == "help" || argv.intersect?(%w[-h --help])
        return version if [["--version"], ["-v"]].include?(argv)

        dispatch(argv)
      rescue UsageError => e
        @output.error(e.message)
        USAGE_ERROR
      rescue Commands::Run::ResolveFailed => e
        e.exit_code
      rescue Commands::Run::CommandNotStarted => e
        @output.error(e.message)
        127
      rescue Error, SystemCallError => e
        @output.error(e.message)
      end

      private

      def dispatch(argv)
        command, *rest = argv
        case command
        when "read" then read(rest)
        when "item", "vault" then execute("#{command} #{rest.first}", rest.drop(1))
        when "inject" then Commands::Inject.new(client: client, output: @output, stdin: @stdin,
                                                max_input: (config.max_frame_size * 3 / 4) - 4096).call(rest)
        when "run" then Commands::Run.new(client: client, output: @output, env: @env).call(rest)
        when "signin" then signin(rest)
        when "signout" then signout(rest)
        else raise UsageError, "unsupported command: #{command} (see `op --help`)"
        end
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
        SecureFileWriter.write(out_file, Protocol.decode_bytes(frame["stdout_b64"]),
                               mode: mode, force: force, confirm: SecureFileWriter.method(:ask_overwrite))
        0
      end

      def signin(args)
        raise UsageError, "op signin takes no options here; op-agent never prints session tokens" unless args.empty?

        AgentCommand.new(stdout: @stdout, stderr: @stderr).call(["unlock"])
      end

      def signout(args)
        raise UsageError, "op signout takes no options here" unless args.empty?

        AgentCommand.new(stdout: @stdout, stderr: @stderr).call(["lock"])
      end

      def version
        @stdout.write("op-agent #{VERSION}\n")
        frame = client.execute("version", [])
        return @output.emit(frame) unless @output.success?(frame)

        @stdout.write("official CLI (#{config.backend}): #{Protocol.decode_bytes(frame["stdout_b64"])}")
        unless frame["stdout_b64"].empty? || Protocol.decode_bytes(frame["stdout_b64"]).end_with?("\n")
          @stdout.write("\n")
        end
        0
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
