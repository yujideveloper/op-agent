# frozen_string_literal: true

RSpec.describe OpAgent::Config do
  let(:dir) { Dir.mktmpdir }
  let(:path) { File.join(dir, "config.yml") }
  let(:base) do
    { "backend" => "linux", "executable" => "/usr/bin/true", "account" => "personal",
      "session_env" => "OP_SESSION_personal" }
  end

  after { FileUtils.rm_rf(dir) }

  def write(data, mode: 0o600)
    File.write(path, data.is_a?(String) ? data : YAML.dump(data))
    File.chmod(mode, path)
  end

  it "loads a valid file with defaults" do
    write(base)
    config = described_class.load(path)
    expect(config).to have_attributes(backend: "linux", account: "personal", command_timeout: 120,
                                      auth_timeout: 180, request_timeout: 10, max_frame_size: 16 * 1024 * 1024)
    expect(config.runtime_dir).to eq(File.join(Dir.home, ".local", "state", "op-agent", "run"))
    expect(config.socket_path).to end_with("/run/agent.sock")
  end

  it "accepts the windows backend without account or session_env" do
    write({ "backend" => "windows", "executable" => "/mnt/c/op.exe" })
    expect(described_class.load(path)).to be_windows
  end

  it "expands ~/ in paths" do
    write(base.merge("runtime_dir" => "~/opa/run"))
    expect(described_class.load(path).runtime_dir).to eq(File.join(Dir.home, "opa/run"))
  end

  {
    "unknown keys" => [{ "extra" => 1 }, /unknown configuration keys/],
    "an unknown backend" => [{ "backend" => "mac" }, /backend/],
    "a relative executable" => [{ "executable" => "op" }, /absolute/],
    "a missing session_env on linux" => [{ "session_env" => nil }, /session_env is required/],
    "an arbitrary session variable" => [{ "session_env" => "PATH" }, /session_env/],
    "an account starting with -" => [{ "account" => "--debug" }, /account/],
    "a non-positive timeout" => [{ "command_timeout" => 0 }, /command_timeout/],
    "a string timeout" => [{ "auth_timeout" => "10" }, /auth_timeout/],
    "a runtime_dir too long for a socket" => [{ "runtime_dir" => "/#{"d" * 100}" }, /set a shorter runtime_dir/],
    "a tiny frame size" => [{ "max_frame_size" => 10 }, /max_frame_size/]
  }.each do |description, (override, error)|
    it "rejects #{description}" do
      write(base.merge(override).compact)
      expect { described_class.load(path) }.to raise_error(OpAgent::ConfigError, error)
    end
  end

  it "rejects YAML objects and aliases" do
    write("--- !ruby/object:Object {}\n")
    expect { described_class.load(path) }.to raise_error(OpAgent::ConfigError, /invalid YAML/)
  end

  it "rejects a file writable by others" do
    write(base, mode: 0o666)
    expect { described_class.load(path) }.to raise_error(OpAgent::ConfigError, /writable/)
  end

  it "reports a missing file" do
    expect { described_class.load(path) }.to raise_error(OpAgent::ConfigError, /not found/)
  end

  it "refuses the wrapper itself as the official CLI" do
    write(base.merge("executable" => TestEnv::BIN_OP))
    config = described_class.load(path)
    expect { config.verify_executable!(wrapper_paths: [TestEnv::BIN_OP]) }
      .to raise_error(OpAgent::ConfigError, /wrapper/)
  end

  it "refuses a missing executable" do
    write(base.merge("executable" => File.join(dir, "missing")))
    expect { described_class.load(path).verify_executable! }.to raise_error(OpAgent::ConfigError, /No such file/)
  end
end
