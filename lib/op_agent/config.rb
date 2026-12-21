# frozen_string_literal: true

require "socket"
require "yaml"

module OpAgent
  # Settings read from the YAML configuration file.
  #
  # Only a fixed set of keys and scalar types is accepted. The file never
  # holds credentials.
  class Config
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
      backend executable account session_env runtime_dir log_file
      command_timeout auth_timeout request_timeout start_timeout max_frame_size
    ].freeze

    attr_reader :path, :backend, :executable, :account, :session_env, :runtime_dir, :log_file,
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
      @account = fetch_account(values)
      @session_env = fetch_session_env(values)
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

    def fetch_account(values)
      account = values["account"]
      if account.nil?
        raise ConfigError, "account is required for the linux backend" if @backend == "linux"

        return nil
      end
      return account if account.is_a?(String) && account.match?(ACCOUNT_PATTERN)

      raise ConfigError, "account must be a non-empty string without spaces that does not start with '-'"
    end

    def fetch_session_env(values)
      name = values["session_env"]
      if name.nil?
        return nil unless @backend == "linux"

        raise ConfigError, "session_env is required for the linux backend (see README: Session variable)"
      end
      return name if name.is_a?(String) && name.match?(SESSION_ENV_PATTERN)

      raise ConfigError, "session_env must be OP_SESSION or OP_SESSION_<identifier>"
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
