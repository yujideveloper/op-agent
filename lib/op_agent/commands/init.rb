# frozen_string_literal: true

require "fileutils"
require "json"
require "yaml"

module OpAgent
  module Commands
    # `op-agent init`: writes a configuration file for one backend.
    #
    # The official CLI is looked up on PATH, skipping the op-agent wrapper.
    # For the Linux backend the account and the session variable come from
    # `op account list`, which needs no sign-in. The session variable is
    # OP_SESSION_<user ID>, as observed with the official Linux CLI 2.5.1.
    class Init
      Options = Struct.new(:backend, :executable, :account, :force)

      EXECUTABLE_NAMES = { "linux" => "op", "windows" => "op.exe" }.freeze
      ACCOUNT_LIST_TIMEOUT = 30
      ACCOUNT_KEYS = %w[shorthand url email account_uuid user_uuid].freeze

      def initialize(stdout:, path: Config.default_path, env: ENV, runner: ProcessRunner.new(max_output: 1024 * 1024))
        @stdout = stdout
        @path = path
        @env = env
        @runner = runner
      end

      def call(args)
        options = parse(args)
        if File.exist?(@path) && !options.force
          raise UsageError, "#{@path} already exists; pass --force to overwrite it"
        end

        data = build(options)
        write(data, options.force)
        @stdout.write("op-agent: wrote #{@path}\n")
        @stdout.write("Run `op-agent restart` if the agent is running.\n")
        0
      end

      private

      def parse(args)
        options = Options.new(force: false)
        queue = args.dup
        until queue.empty?
          arg = queue.shift
          name, inline = arg.start_with?("--") ? arg.split("=", 2) : [arg, nil]
          case name
          when "--backend" then options.backend = value(name, inline, queue)
          when "--executable" then options.executable = value(name, inline, queue)
          when "--account" then options.account = value(name, inline, queue)
          when "--force" then options.force = true
          else raise UsageError, "unsupported option for init: #{arg}"
          end
        end
        return options if Config::BACKENDS.include?(options.backend)

        raise UsageError, "init needs --backend #{Config::BACKENDS.join(" or ")}"
      end

      def value(name, inline, queue)
        inline || queue.shift || raise(UsageError, "#{name} requires a value")
      end

      def build(options)
        executable = options.executable ? File.expand_path(options.executable) : find_executable(options)
        Config.verify_executable!(executable, wrapper_paths: Lifecycle::WRAPPER_BINS)
        data = { "backend" => options.backend, "executable" => executable }
        if options.backend == "linux"
          account = find_account(data["executable"], options.account)
          data["account"] = options.account || account["shorthand"] || account["account_uuid"]
          data["session_env"] = "OP_SESSION_#{account["user_uuid"]}"
        elsif options.account
          data["account"] = options.account
        end
        Config.new(data)
        data
      end

      def find_executable(options)
        name = EXECUTABLE_NAMES.fetch(options.backend)
        wrappers = Lifecycle::WRAPPER_BINS.filter_map { |p| File.realpath(p) if File.exist?(p) }
        found = @env.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |dir|
          next unless dir.start_with?("/")

          candidate = File.join(dir, name)
          next unless File.file?(candidate) && File.executable?(candidate)
          break candidate unless wrappers.include?(File.realpath(candidate))
        end
        return found if found.is_a?(String)

        raise ConfigError, "the official CLI (#{name}) was not found on PATH; pass --executable"
      end

      def find_account(executable, wanted)
        accounts = list_accounts(executable)
        matches = wanted ? accounts.select { |a| ACCOUNT_KEYS.any? { |k| a[k] == wanted } } : accounts
        raise ConfigError, "account #{wanted} is not in `op account list`" if matches.empty? && wanted
        raise ConfigError, "no account is set up; run `#{executable} account add` first" if matches.empty?

        if matches.size > 1
          names = matches.map { |a| a["shorthand"] || a["account_uuid"] }
          raise ConfigError, "several accounts are set up; pass --account with one of: #{names.join(", ")}"
        end

        account = matches.first
        return account if account["user_uuid"].is_a?(String) && account["user_uuid"].match?(/\A[A-Za-z0-9]+\z/)

        raise ConfigError, "`op account list` did not report a user ID for the account"
      end

      def list_accounts(executable)
        result = @runner.run([executable, "account", "list", "--format=json"],
                             env: Backends.minimal_env(@env), timeout: ACCOUNT_LIST_TIMEOUT)
        raise ConfigError, "`#{executable} account list` failed: #{result.stderr.strip}" unless result.success?

        accounts = JSON.parse(result.stdout)
        return accounts if accounts.is_a?(Array) && accounts.all?(Hash)

        raise ConfigError, "unexpected output from `op account list`"
      rescue JSON::ParserError
        raise ConfigError, "unexpected output from `op account list`"
      rescue ProcessRunner::SpawnError, ProcessRunner::TimedOut, ProcessRunner::OutputTooLarge => e
        raise ConfigError, "`#{executable} account list` failed: #{e.message}"
      end

      def write(data, force)
        dir = File.dirname(@path)
        FileUtils.mkdir_p(dir, mode: 0o700)
        content = "# op-agent configuration; see the README for every key.\n#{YAML.dump(data).delete_prefix("---\n")}"
        SecureFileWriter.write(@path, content, mode: 0o600, force: force)
        Config.load(@path)
      end
    end
  end
end
