# frozen_string_literal: true

require "socket"
require "yaml"

module OpAgent
  # Settings read from the YAML configuration file.
  #
  # Only a fixed set of keys and scalar types is accepted. The file never
  # holds credentials.
  #
  # The accounts the agent serves are either listed under +accounts+, each
  # with a label of the user's choosing, or given as the single +account+
  # and +session_env+ at the top level, as before; that form becomes one
  # account. With several accounts, +default_account+ names the one a
  # client gets when it does not choose. +accounts+ is a list rather than
  # a mapping by label, as YAML loading lets a repeated key replace the
  # first silently, and a label must not name two accounts.
  class Config
    # +account+ is what the official CLI takes for --account; it is nil
    # only for the windows backend's single account given without one.
    AccountConfig = Data.define(:label, :account, :session_env)

    BACKENDS = %w[linux windows].freeze
    SESSION_ENV_PATTERN = /\AOP_SESSION(?:_[A-Za-z0-9_]+)?\z/
    ACCOUNT_PATTERN = /\A[^\s\-\x00-\x1f][^\s\x00-\x1f]*\z/
    MIB = 1024 * 1024

    DEFAULTS = {
      "command_timeout" => 120,
      "auth_timeout" => 180,
      "request_timeout" => 10,
      "start_timeout" => 10,
      "max_frame_size" => 16 * MIB
    }.freeze

    KEYS = %w[
      backend executable account session_env accounts default_account runtime_dir log_file
      command_timeout auth_timeout request_timeout start_timeout max_frame_size
    ].freeze
    ACCOUNT_KEYS = %w[account session_env].freeze
    LISTED_ACCOUNT_KEYS = %w[label account session_env].freeze
    # The label of a single account given at the top level without one.
    UNNAMED_LABEL = "default"

    attr_reader :path, :backend, :executable, :accounts, :default_account, :runtime_dir, :log_file,
                :command_timeout, :auth_timeout, :request_timeout, :start_timeout, :max_frame_size

    # The configuration file path. OP_AGENT_CONFIG overrides the default
    # location, mainly for tests and for running several isolated agents.
    def self.default_path(env = ENV)
      override = env["OP_AGENT_CONFIG"]
      return File.expand_path(override) if override && !override.empty?

      File.join(Dir.home, ".config", "op-agent", "config.yml")
    end

    def self.default_state_dir
      File.join(Dir.home, ".local", "state", "op-agent")
    end

    def self.load(path = default_path)
      stat = begin
        File.stat(path)
      rescue Errno::ENOENT
        raise ConfigError, "configuration file not found: #{path} (see README for an example)"
      rescue SystemCallError => e
        raise ConfigError, "cannot read #{path}: #{e.message}"
      end
      verify_file_permissions!(path, stat)

      data = begin
        YAML.safe_load_file(path, permitted_classes: [], aliases: false)
      rescue Psych::Exception => e
        raise ConfigError, "#{path}: invalid YAML (#{e.message})"
      end
      raise ConfigError, "#{path}: top level must be a mapping" unless data.is_a?(Hash)

      new(data, path: path)
    end

    # Another user able to rewrite the file could point op-agent at a
    # different executable, so the file must be private to its owner.
    def self.verify_file_permissions!(path, stat)
      raise ConfigError, "#{path} is not a regular file" unless stat.file?
      raise ConfigError, "#{path} is owned by another user" unless [Process.uid, 0].include?(stat.uid)
      return if stat.mode.nobits?(0o022)

      raise ConfigError, "#{path} must not be writable by other users"
    end

    def initialize(data, path: nil)
      @path = path
      unknown = data.keys - KEYS
      raise ConfigError, "unknown configuration keys: #{unknown.join(", ")}" unless unknown.empty?

      values = DEFAULTS.merge(data)
      @backend = fetch_backend(values)
      @executable = fetch_absolute_path(values, "executable", required: true)
      @accounts = fetch_accounts(data)
      @default_account = fetch_default_account(data)
      @runtime_dir = fetch_absolute_path(values, "runtime_dir") || File.join(self.class.default_state_dir, "run")
      verify_socket_path!
      @log_file = fetch_absolute_path(values, "log_file") || File.join(File.dirname(@runtime_dir), "agent.log")
      @command_timeout = fetch_positive_number(values, "command_timeout")
      @auth_timeout = fetch_positive_number(values, "auth_timeout")
      @request_timeout = fetch_positive_number(values, "request_timeout")
      @start_timeout = fetch_positive_number(values, "start_timeout")
      @max_frame_size = fetch_frame_size(values)
      freeze
    end

    # What the user runs to sign in to +account+. With several accounts it
    # names the account, whatever OP_ACCOUNT says there.
    def unlock_command(account)
      accounts.size > 1 ? "op-agent unlock --account #{account.label}" : "op-agent unlock"
    end

    def linux?
      backend == "linux"
    end

    def windows?
      backend == "windows"
    end

    def socket_path
      File.join(runtime_dir, "agent.sock")
    end

    def lock_path
      File.join(runtime_dir, "agent.lock")
    end

    # The official CLI must be a real executable and must not be the
    # wrapper itself, which would recurse.
    def self.verify_executable!(executable, wrapper_paths: [])
      stat = File.stat(executable)
      raise ConfigError, "executable #{executable} is not a regular file" unless stat.file?
      raise ConfigError, "executable #{executable} is not executable" unless File.executable?(executable)

      real = File.realpath(executable)
      wrappers = wrapper_paths.filter_map { |p| File.realpath(p) if File.exist?(p) }
      return unless wrappers.include?(real)

      raise ConfigError, "executable #{executable} points to the op-agent wrapper; set the official CLI path"
    rescue Errno::ENOENT, Errno::EACCES, Errno::ENOTDIR => e
      raise ConfigError, "executable #{executable}: #{e.message}"
    end

    def verify_executable!(wrapper_paths: [])
      self.class.verify_executable!(executable, wrapper_paths: wrapper_paths)
    end

    private

    def fetch_backend(values)
      backend = values["backend"]
      return backend if BACKENDS.include?(backend)

      raise ConfigError, "backend must be one of: #{BACKENDS.join(", ")}"
    end

    def fetch_accounts(data)
      return [top_level_account(data)].freeze unless data.key?("accounts")

      mixed = ACCOUNT_KEYS.select { |key| data.key?(key) }
      unless mixed.empty?
        raise ConfigError, "#{mixed.join(" and ")} cannot be combined with accounts; set them under each account"
      end

      entries = data["accounts"]
      raise ConfigError, "accounts must be a non-empty list" unless entries.is_a?(Array) && !entries.empty?

      accounts = entries.each_with_index.map { |entry, index| listed_account(entry, index) }
      verify_distinct!(accounts)
      accounts.freeze
    end

    # The account given at the top level, as before accounts existed.
    def top_level_account(data)
      account = fetch_account(data["account"], "account", required: @backend == "linux")
      session_env = fetch_session_env(data["session_env"], "session_env", required: @backend == "linux")
      AccountConfig.new(label: account || UNNAMED_LABEL, account: account, session_env: session_env)
    end

    def listed_account(entry, index)
      key = "accounts[#{index}]"
      raise ConfigError, "#{key} must be a mapping" unless entry.is_a?(Hash)

      unknown = entry.keys - LISTED_ACCOUNT_KEYS
      raise ConfigError, "unknown keys in #{key}: #{unknown.join(", ")}" unless unknown.empty?

      label = entry["label"]
      unless label.is_a?(String) && label.match?(ACCOUNT_PATTERN)
        raise ConfigError, "#{key}.label must be a non-empty string without spaces that does not start with '-'"
      end
      if @backend == "windows" && entry.key?("session_env")
        raise ConfigError, "#{key}.session_env is only for the linux backend"
      end

      AccountConfig.new(label: label,
                        account: fetch_account(entry["account"], "#{key}.account", required: true),
                        session_env: fetch_session_env(entry["session_env"], "#{key}.session_env",
                                                       required: @backend == "linux"))
    end

    # Labels, accounts and session variables are each used once, and a label
    # that is another account's identifier would name two accounts.
    def verify_distinct!(accounts)
      verify_once!(accounts.map(&:label)) { |label| "label #{label} is used more than once" }
      verify_once!(accounts.map(&:account)) { |account| "account #{account} is listed more than once" }
      verify_once!(accounts.filter_map(&:session_env)) { |name| "session_env #{name} is used by more than one account" }
      accounts.each do |listed|
        other = accounts.find { |a| a.account == listed.label && !a.equal?(listed) }
        raise ConfigError, "label #{listed.label} is the account of #{other.label}" if other
      end
    end

    # Raises with the message the block builds from a value given twice.
    def verify_once!(values)
      duplicate = values.tally.find { |_, count| count > 1 }
      raise ConfigError, yield(duplicate.first) if duplicate
    end

    def fetch_default_account(data)
      label = data["default_account"]
      if label.nil?
        raise ConfigError, "default_account is required with several accounts" if @accounts.size > 1

        return @accounts.first
      end
      raise ConfigError, "default_account needs accounts" unless data.key?("accounts")

      @accounts.find { |a| a.label == label } or
        raise ConfigError, "default_account must be one of: #{@accounts.map(&:label).join(", ")}"
    end

    def fetch_account(account, key, required:)
      if account.nil?
        raise ConfigError, "#{key} is required for the #{@backend} backend" if required

        return nil
      end
      return account if account.is_a?(String) && account.match?(ACCOUNT_PATTERN)

      raise ConfigError, "#{key} must be a non-empty string without spaces that does not start with '-'"
    end

    def fetch_session_env(name, key, required:)
      if name.nil?
        return nil unless required

        raise ConfigError, "#{key} is required for the linux backend (see README: Session variable)"
      end
      return name if name.is_a?(String) && name.match?(SESSION_ENV_PATTERN)

      raise ConfigError, "#{key} must be OP_SESSION or OP_SESSION_<identifier>"
    end

    def fetch_absolute_path(values, key, required: false)
      value = values[key]
      if value.nil?
        raise ConfigError, "#{key} is required" if required

        return nil
      end
      raise ConfigError, "#{key} must be a string" unless value.is_a?(String)

      path = value.start_with?("~/") ? File.join(Dir.home, value.delete_prefix("~/")) : value
      raise ConfigError, "#{key} must be an absolute path" unless path.start_with?("/")
      raise ConfigError, "#{key} must not contain NUL" if path.include?("\0")

      path
    end

    # A Unix socket path has a small fixed limit, which a deep runtime_dir
    # can exceed; the system reports the limit.
    def verify_socket_path!
      Socket.sockaddr_un(socket_path)
    rescue ArgumentError => e
      raise ConfigError, "runtime_dir is too long for the agent socket #{socket_path} (#{e.message}); " \
                         "set a shorter runtime_dir"
    end

    def fetch_positive_number(values, key)
      value = values[key]
      return value if value.is_a?(Numeric) && value.positive? && value.finite?

      raise ConfigError, "#{key} must be a positive number of seconds"
    end

    def fetch_frame_size(values)
      value = values["max_frame_size"]
      return value if value.is_a?(Integer) && value.between?(64 * 1024, 256 * MIB)

      raise ConfigError, "max_frame_size must be an integer between 65536 and #{256 * MIB}"
    end
  end
end
