# frozen_string_literal: true

require "socket"

module OpAgent
  # Starting, stopping and locating the agent process.
  #
  # The agent holds an exclusive flock on agent.lock in the runtime
  # directory while it runs. Only the holder of that lock may remove a
  # leftover socket and bind a new one, so concurrent starts leave at most
  # one agent.
  class Lifecycle
    WRAPPER_BINS = Native.wrapper_paths.freeze
    LOCK_RETRY = 2
    POLL = 0.05

    # Variables passed to a background agent. Everything else is dropped so
    # that the agent does not depend on the session that started it.
    AGENT_ENV = %w[HOME USER LOGNAME LANG LC_ALL LC_CTYPE LC_MESSAGES TZ].freeze

    attr_reader :config

    def initialize(config)
      @config = config
    end

    def lock_store
      LockStore.new(config.runtime_dir)
    end

    # The user ID of every configured account, by label, as the agent
    # keeps its locks. Raises ConfigError when they cannot be found.
    def account_ids
      config.verify_executable!(wrapper_paths: WRAPPER_BINS)
      runner = ProcessRunner.new(max_output: config.max_frame_size / 2)
      accounts = AccountList.fetch(runner, config.executable, env: Backends.minimal_env)
      AccountList.identify(accounts, config.accounts)
    end

    # The configured account that +name+ identifies, or the default account
    # for nil, as the agent finds it. Raises AgentError or ConfigError.
    def resolve_account(name)
      return config.default_account if name.nil?

      config.verify_executable!(wrapper_paths: WRAPPER_BINS)
      runner = ProcessRunner.new(max_output: config.max_frame_size / 2)
      AccountResolver.new(config: config, runner: runner).resolve(name)
    end

    # Returns a connected socket, or nil if no agent is listening.
    def connect
      prepare_runtime_dir
      begin
        stat = File.lstat(config.socket_path)
      rescue Errno::ENOENT
        return nil
      end
      raise InsecurePathError, "#{config.socket_path} is not a socket" unless stat.socket?

      SecureFS.verify_owner!(config.socket_path, stat)
      socket = UNIXSocket.new(config.socket_path)
      verify_peer!(socket)
      socket
    rescue Errno::ECONNREFUSED, Errno::ENOENT
      nil
    end

    # Connects to the agent, starting it first if it is not running.
    def connect_or_start
      connect || begin
        start
        connect or raise AgentUnavailableError, "the agent started but is not accepting connections"
      end
    end

    def running?
      socket = connect
      return false unless socket

      socket.close
      true
    end

    # Starts the agent in the background and waits until it answers.
    def start
      return :already_running if running?

      config.verify_executable!(wrapper_paths: WRAPPER_BINS)
      prepare_state_dir
      Log.open(config.log_file).close # the detached agent can report only there
      pid = Process.spawn(agent_env, *Native.agent_command, "serve", "--detach",
                          in: File::NULL, out: File::NULL, err: File::NULL,
                          pgroup: true, unsetenv_others: true, chdir: "/")
      Process.detach(pid)
      return :started if wait_until(config.start_timeout) { responsive? }

      raise AgentUnavailableError, "the agent did not start within #{config.start_timeout}s; see #{config.log_file}"
    end

    # Asks the agent to stop and waits until it has released its lock.
    def stop
      socket = connect
      return :not_running unless socket

      begin
        Client.call(socket, config, { "type" => "stop" }, version: Protocol::STOP_VERSION)
      ensure
        socket.close
      end
      return :stopped if wait_until(config.command_timeout + 10) { !agent_lock_held? }

      raise AgentUnavailableError, "the agent did not stop in time"
    end

    # Runs the agent in this process until it is asked to stop.
    def serve(detach: false)
      prepare_state_dir
      config.verify_executable!(wrapper_paths: WRAPPER_BINS)
      logger = build_logger(detach)
      File.umask(0o077)
      limit_core_dumps
      Process.daemon(false, false) if detach

      with_agent_lock(logger) do |lock_file|
        server = bind_socket
        run_agent(server, logger, lock_file)
      end
    rescue StandardError => e
      # Detached, the log is the only place a failure to start can be seen.
      # Failures while serving are not logged here, as their messages could
      # carry what the agent handles.
      logger&.error("the agent could not start: #{e.message}") if detach && !@serving
      raise
    end

    # Saves a lock of +accounts+ while no agent is running, as the agent
    # would. Returns the warnings, or nil if an agent holds the lock,
    # in which case the caller should go through it.
    def lock_offline(accounts)
      prepare_runtime_dir
      File.open(config.lock_path, File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |file|
        verify_lock_file!(file)
        return nil unless file.flock(File::LOCK_EX | File::LOCK_NB)

        save_offline_lock(lock_store, accounts)
      end
    end

    def prepare_runtime_dir
      SecureFS.ensure_private_dir(config.runtime_dir)
    end

    private

    # As AccountLocks#save_lock does.
    def save_offline_lock(store, accounts)
      if config.accounts.size == 1
        store.lock_all
        return []
      end

      ids = account_ids
      store.add(accounts.map { |account| ids.fetch(account.label) })
      []
    rescue ConfigError => e
      store.lock_all
      ["the lock was saved for every account, as #{AccountLocks::UNIDENTIFIED}: #{e.message}"]
    end

    def prepare_state_dir
      SecureFS.ensure_private_dir(File.dirname(config.runtime_dir)) if default_layout?
      prepare_runtime_dir
    end

    def default_layout?
      config.runtime_dir == File.join(Config.default_state_dir, "run")
    end

    def responsive?
      socket = connect
      return false unless socket

      Client.call(socket, config, { "type" => "status", "scope" => "all" })["type"] == "status_result"
    rescue Error, SystemCallError
      false
    ensure
      socket&.close
    end

    def agent_lock_held?
      File.open(config.lock_path, File::RDWR | File::NOFOLLOW) do |file|
        acquired = file.flock(File::LOCK_EX | File::LOCK_NB)
        file.flock(File::LOCK_UN) if acquired
        !acquired
      end
    rescue Errno::ENOENT
      false
    end

    def with_agent_lock(logger)
      File.open(config.lock_path, File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |file|
        verify_lock_file!(file)
        unless wait_until(LOCK_RETRY) { file.flock(File::LOCK_EX | File::LOCK_NB) }
          logger.info("another agent is running; exiting")
          return :already_running
        end
        yield file
      end
    end

    def verify_lock_file!(file)
      stat = file.stat
      SecureFS.verify_private_file!(config.lock_path, stat)
    end

    # Called with the agent lock held, so a leftover socket cannot belong
    # to a live agent.
    def bind_socket
      path = config.socket_path
      begin
        stat = File.lstat(path)
        raise InsecurePathError, "#{path} exists and is not a socket" unless stat.socket?

        SecureFS.verify_owner!(path, stat)
        File.unlink(path)
      rescue Errno::ENOENT
        # Nothing to clean up.
      end
      server = UNIXServer.new(path)
      File.chmod(0o600, path)
      server
    end

    def run_agent(server, logger, _lock_file)
      registry = AccountRegistry.build(config: config, logger: logger)
      agent = Agent.new(config: config, registry: registry, logger: logger)
      %w[TERM INT HUP].each { |sig| trap(sig) { agent.request_shutdown } }
      socket_inode = File.lstat(config.socket_path).ino
      @serving = true
      agent.serve(server)
      :stopped
    ensure
      server&.close
      remove_socket(socket_inode)
    end

    def remove_socket(inode)
      return unless inode

      stat = File.lstat(config.socket_path)
      File.unlink(config.socket_path) if stat.socket? && stat.ino == inode
    rescue Errno::ENOENT
      nil
    end

    def verify_peer!(socket)
      uid = Native.peer_uid(socket)
      return if uid == Process.uid

      socket.close
      raise InsecurePathError, "the agent socket is served by another user (uid #{uid})"
    end

    def agent_env
      env = ENV.to_h.slice(*AGENT_ENV)
      env["PATH"] = Backends::SAFE_PATH
      env["OP_AGENT_CONFIG"] = config.path if config.path && ENV.key?("OP_AGENT_CONFIG")
      env
    end

    def build_logger(detach)
      detach ? Log.open(config.log_file) : Log.new($stderr)
    end

    def limit_core_dumps
      Process.setrlimit(Process::RLIMIT_CORE, 0)
    rescue NotImplementedError, SystemCallError
      nil
    end

    def wait_until(timeout)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      loop do
        return true if yield
        return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

        sleep POLL
      end
    end
  end
end
