# frozen_string_literal: true

require "fileutils"
require "yaml"

module OpAgent
  module Commands
    # `op-agent init`: writes a configuration file for one backend.
    #
    # The official CLI is looked up on PATH, skipping the op-agent wrapper.
    # For the Linux backend the account and the session variable come from
    # `op account list`, which needs no sign-in. The session variable is
    # OP_SESSION_<user ID>, as observed with the official Linux CLI 2.5.1.
    #
    # One account without a label is written at the top level. Several, or
    # one with a label, are written under +accounts+, by user ID: the one
    # name that no other account shares and that does not change.
    class Init
      Options = Struct.new(:backend, :executable, :accounts, :default_account, :force)
      # An --account option: NAME, or LABEL=NAME.
      Request = Data.define(:label, :name)

      EXECUTABLE_NAMES = { "linux" => "op", "windows" => "op.exe" }.freeze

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
        config = write(data, options.force)
        @stdout.write("op-agent: wrote #{@path}\n")
        @stdout.write("Accounts: #{describe_accounts(config)}\n") if data.key?("accounts")
        @stdout.write("Run `op-agent restart` if the agent is running.\n")
        0
      end

      private

      def parse(args)
        options = Options.new(accounts: [], force: false)
        queue = args.dup
        until queue.empty?
          arg = queue.shift
          name, inline = arg.start_with?("--") ? arg.split("=", 2) : [arg, nil]
          case name
          when "--backend" then options.backend = value(name, inline, queue)
          when "--executable" then options.executable = value(name, inline, queue)
          when "--account"
            # Taken first: Spinel 2026.12.22.1 would evaluate it twice as
            # the argument of <<, and so drop an argument from the queue.
            account = request(value(name, inline, queue))
            options.accounts << account
          when "--default-account" then options.default_account = value(name, inline, queue)
          when "--force" then options.force = true
          else raise UsageError, "unsupported option for init: #{arg}"
          end
        end
        verify!(options)
        options
      end

      def value(name, inline, queue)
        inline || queue.shift || raise(UsageError, "#{name} requires a value")
      end

      def request(text)
        label, name = text.include?("=") ? text.split("=", 2) : [nil, text]
        raise UsageError, "--account takes NAME or LABEL=NAME" if name.empty? || label&.empty?

        Request.new(label: label, name: name)
      end

      def verify!(options)
        unless Config::BACKENDS.include?(options.backend)
          raise UsageError, "init needs --backend #{Config::BACKENDS.join(" or ")}"
        end

        if options.accounts.size > 1 && options.default_account.nil?
          raise UsageError, "several accounts need --default-account, the one used when a command chooses none"
        end
        return if options.default_account.nil? || listed?(options)

        raise UsageError, "--default-account needs several --account options"
      end

      # Whether the accounts go under +accounts+.
      def listed?(options)
        options.accounts.size > 1 || options.accounts.any?(&:label)
      end

      def build(options)
        executable = options.executable ? File.expand_path(options.executable) : find_executable(options)
        Config.verify_executable!(executable, wrapper_paths: Lifecycle::WRAPPER_BINS)
        data = { "backend" => options.backend, "executable" => executable }
        data.merge!(listed?(options) ? listed_accounts(options, executable) : single_account(options, executable))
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

      # The top-level keys of a single account. The Windows backend needs
      # none: without them the CLI is not asked.
      def single_account(options, executable)
        wanted = options.accounts.first&.name
        return {} if options.backend == "windows" && wanted.nil?

        all = fetch_accounts(executable)
        account = find_account(all, wanted)
        # The official CLI does not take an email for --account.
        name = wanted.nil? || wanted == account["email"] ? unique_name(account, all) : wanted
        data = { "account" => name }
        data["session_env"] = session_env(account) if options.backend == "linux"
        data
      end

      def listed_accounts(options, executable)
        all = fetch_accounts(executable)
        chosen = options.accounts.map do |request|
          account = find_account(all, request.name)
          [request.label || default_label(account, request.name), account]
        end
        verify_labels!(chosen, all)
        entries = chosen.map do |label, account|
          entry = { "label" => label, "account" => account["user_uuid"] }
          entry["session_env"] = session_env(account) if options.backend == "linux"
          entry
        end
        { "default_account" => default_account(chosen, options.default_account), "accounts" => entries }
      end

      # The shorthand, which the official CLI makes from the sign-in address
      # by default. The Windows CLI reports none.
      def default_label(account, name)
        label = account["shorthand"] || AccountList.address(account["url"]).split(".").first
        return label if label&.match?(Config::ACCOUNT_PATTERN)

        raise ConfigError, "account #{name} has no name to use as its label; pass --account LABEL=#{name}"
      end

      # Checks what the agent would refuse later, where another label can
      # still be chosen.
      def verify_labels!(chosen, all)
        chosen.combination(2) do |(label, account), (other_label, other)|
          if account["user_uuid"] == other["user_uuid"]
            raise ConfigError, "the same account is given more than once (#{label}, #{other_label})"
          end
          next unless label == other_label

          raise ConfigError, "two accounts have the label #{label}; choose labels with --account LABEL=NAME"
        end
        chosen.each do |label, account|
          next if AccountList.matching(all, label).all? { |a| a["user_uuid"] == account["user_uuid"] }

          raise ConfigError, "label #{label} also names another account set up; " \
                             "choose a label with --account LABEL=NAME"
        end
      end

      # The label of the default account, given as its label or as another
      # name of it.
      def default_account(chosen, wanted)
        return chosen.first.first if wanted.nil?

        found = chosen.select { |label, _| label == wanted }
        found = chosen.select { |_, account| AccountList.matching([account], wanted).any? } if found.empty?
        return found.first.first if found.size == 1

        raise ConfigError, "--default-account must be one of: #{chosen.map(&:first).join(", ")}"
      end

      def fetch_accounts(executable)
        AccountList.fetch(@runner, executable, env: Backends.minimal_env(@env))
      end

      # The account that +wanted+ names, or the only one for nil.
      def find_account(accounts, wanted)
        if accounts.empty?
          raise ConfigError, "no account is set up; add one with `op account add` of the official CLI, " \
                             "or turn on the CLI integration in the 1Password app"
        end

        matches = wanted ? AccountList.matching(accounts, wanted) : accounts
        raise ConfigError, "account #{wanted} is not in `op account list`" if matches.empty?

        if matches.size > 1
          names = matches.map { |a| unique_name(a, accounts) }.join(", ")
          raise ConfigError, "#{wanted} names several accounts; use one of: #{names}" if wanted

          raise ConfigError, "several accounts are set up; pass --account with one of: #{names}; " \
                             "or repeat it to use several, with --default-account"
        end

        account = matches.first
        id = account["user_uuid"]
        return account if id.is_a?(String) && id.match?(AccountList::ID_PATTERN)

        raise ConfigError, "`op account list` did not report a user ID for the account"
      end

      # The most readable name that the official CLI takes and that fits no
      # other account.
      def unique_name(account, accounts)
        names = [account["shorthand"], AccountList.address(account["url"])]
        names.find { |name| name.to_s != "" && AccountList.matching(accounts, name).size == 1 } || account["user_uuid"]
      end

      def session_env(account)
        "OP_SESSION_#{account["user_uuid"]}"
      end

      def describe_accounts(config)
        config.accounts.map { |a| a == config.default_account ? "#{a.label} (default)" : a.label }.join(", ")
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
