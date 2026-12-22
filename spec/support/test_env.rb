# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "pty"
require "rbconfig"
require "tmpdir"
require "yaml"

# An isolated op-agent installation: a fake official CLI, a config file
# and a private runtime directory under a temporary directory.
class TestEnv
  ROOT = File.expand_path("../..", __dir__)
  # OP_AGENT_TEST_BIN_DIR runs the specs against the binaries that
  # script/build-spinel compiled into that directory.
  COMPILED_BIN_DIR = ENV.fetch("OP_AGENT_TEST_BIN_DIR", nil)
  BIN_DIR = COMPILED_BIN_DIR || File.join(ROOT, "bin")
  BIN_OP = File.join(BIN_DIR, "op")
  BIN_AGENT = File.join(BIN_DIR, "op-agent")
  FAKE_OP = File.join(ROOT, "spec", "support", "fake_op.rb")
  SETSID = "/usr/bin/setsid"
  PASSWORD = "correct horse battery staple"
  SESSION_ENV = "OP_SESSION_testaccount"
  # The account the configuration names, as `op account list` shows it.
  ACCOUNT = { "shorthand" => "testaccount", "email" => "me@example.com", "user_uuid" => "TESTUSER1",
              "account_uuid" => "TESTACCOUNT1" }.freeze

  attr_reader :root, :fake_dir, :config_path, :runtime_dir, :executable

  # The command line that runs one of the binaries.
  def self.command(bin)
    COMPILED_BIN_DIR ? [bin] : [RbConfig.ruby, bin]
  end

  def initialize(backend: "linux", **overrides)
    @root = Dir.mktmpdir("opa")
    @fake_dir = File.join(root, "fake")
    @runtime_dir = File.join(root, "state", "run")
    FileUtils.mkdir_p([fake_dir, File.join(root, "bin")])
    @executable = install_fake_op
    write_fake("password", PASSWORD)
    write_fake("session_env", SESSION_ENV)
    write_fake("accounts.json", JSON.generate([ACCOUNT]))
    write_fake("secrets.json", JSON.generate("op://vault/item/password" => "s3cret value",
                                             "op://vault/item/token" => "tok-123\n"))
    write_config(backend, overrides)
  end

  def write_fake(name, content)
    File.write(File.join(fake_dir, name), content)
  end

  def read_fake(name)
    path = File.join(fake_dir, name)
    File.exist?(path) ? File.read(path) : ""
  end

  def remove_fake(name)
    FileUtils.rm_f(File.join(fake_dir, name))
  end

  def config
    OpAgent::Config.load(config_path)
  end

  def env
    { "OP_AGENT_CONFIG" => config_path }
  end

  # Runs a command without a controlling terminal, as a script or an AI
  # agent would.
  def run(bin, *, stdin_data: "", extra_env: {}, chdir: root)
    stdout, stderr, status = Open3.capture3(env.merge(extra_env), SETSID, "--wait", *TestEnv.command(bin), *,
                                            stdin_data: stdin_data, chdir: chdir, binmode: true)
    [stdout, stderr, status]
  end

  def op(*, **)
    run(BIN_OP, *, **)
  end

  def agent(*, **)
    run(BIN_AGENT, *, **)
  end

  # Runs a command on a pseudo terminal and answers the password prompt.
  # Returns [terminal output, exit status].
  def op_on_terminal(*args, password: PASSWORD, bin: BIN_OP, answer: true)
    output = +""
    status = nil
    PTY.spawn(env, *TestEnv.command(bin), *args) do |reader, writer, pid|
      if answer
        output << read_until(reader, "Enter the password: ")
        writer.write("#{password}\n")
      end
      output << read_rest(reader)
      _, status = Process.wait2(pid)
    end
    [output, status]
  end

  # Runs a command on a pseudo terminal and answers each prompt in order.
  # Returns [terminal output, exit status].
  def run_on_terminal(bin, *args, replies: {})
    output = +""
    status = nil
    PTY.spawn(env, *TestEnv.command(bin), *args) do |reader, writer, pid|
      replies.each do |prompt, reply|
        output << read_until(reader, prompt)
        writer.write(reply)
      end
      output << read_rest(reader)
      _, status = Process.wait2(pid)
    end
    [output, status]
  end

  def cleanup
    agent("stop")
  ensure
    FileUtils.rm_rf(root)
  end

  private

  def install_fake_op
    path = File.join(root, "bin", "op")
    File.write(path, <<~RUBY)
      #!#{RbConfig.ruby}
      STATE_DIR = #{fake_dir.inspect}
      load #{FAKE_OP.inspect}
    RUBY
    File.chmod(0o755, path)
    path
  end

  def write_config(backend, overrides)
    settings = {
      "backend" => backend, "executable" => executable, "account" => "testaccount",
      "runtime_dir" => runtime_dir, "log_file" => File.join(root, "state", "agent.log"),
      "command_timeout" => 10, "auth_timeout" => 10, "request_timeout" => 3, "start_timeout" => 10
    }
    settings["session_env"] = SESSION_ENV if backend == "linux"
    # Accounts take the place of the single account at the top level.
    settings = settings.except("account", "session_env") if overrides.key?("accounts")
    @config_path = File.join(root, "config.yml")
    File.write(config_path, YAML.dump(settings.merge(overrides)))
    File.chmod(0o600, config_path)
  end

  def read_until(reader, marker, timeout: 15)
    buffer = +""
    deadline = Time.now + timeout
    until buffer.include?(marker)
      raise "timed out waiting for #{marker.inspect}; got #{buffer.inspect}" if Time.now > deadline
      next unless reader.wait_readable(0.1)

      buffer << reader.readpartial(4096)
    end
    buffer
  rescue EOFError, Errno::EIO
    raise "terminal closed while waiting for #{marker.inspect}; got #{buffer.inspect}"
  end

  def read_rest(reader)
    buffer = +""
    loop { buffer << reader.readpartial(4096) }
  rescue EOFError, Errno::EIO
    buffer
  end
end
