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
    expect(config).to have_attributes(backend: "linux", command_timeout: 120,
                                      auth_timeout: 180, request_timeout: 10, max_frame_size: 16 * 1024 * 1024)
    expect(config.runtime_dir).to eq(File.join(Dir.home, ".local", "state", "op-agent", "run"))
    expect(config.socket_path).to end_with("/run/agent.sock")
    account = described_class::AccountConfig.new(label: "personal", account: "personal",
                                                 session_env: "OP_SESSION_personal")
    expect([config.accounts, config.default_account]).to eq([[account], account])
  end

  it "accepts the windows backend without account or session_env" do
    write({ "backend" => "windows", "executable" => "/mnt/c/op.exe" })
    config = described_class.load(path)
    expect(config).to be_windows
    expect(config.default_account).to have_attributes(label: "default", account: nil, session_env: nil)
  end

  describe "accounts" do
    def self.listed(label, account, session_env = nil)
      { "label" => label, "account" => account, "session_env" => session_env }.compact
    end

    let(:base) do
      { "backend" => "linux", "executable" => "/usr/bin/true", "default_account" => "personal",
        "accounts" => [listed("personal", "my", "OP_SESSION_U1"), listed("work", "work@example.com", "OP_SESSION_U2")] }
    end

    def listed(...) = self.class.listed(...)

    def with_accounts(accounts, **settings)
      base.merge("accounts" => accounts, **settings.transform_keys(&:to_s)).compact
    end

    it "loads every account and the default" do
      write(base)
      config = described_class.load(path)
      expect(config.accounts.map { |a| [a.label, a.account, a.session_env] })
        .to eq([%w[personal my OP_SESSION_U1], %w[work work@example.com OP_SESSION_U2]])
      expect(config.default_account.label).to eq("personal")
    end

    it "takes a single account as the default" do
      write(with_accounts([listed("work", "work")], backend: "windows", default_account: nil))
      expect(described_class.load(path).default_account.label).to eq("work")
    end

    {
      "a missing default with several accounts" => [{ "default_account" => nil }, /default_account is required/],
      "an unknown default" => [{ "default_account" => "home" }, /default_account must be one of: personal, work/],
      "the top-level account beside accounts" => [{ "account" => "my" }, /account cannot be combined/],
      "an empty list" => [{ "accounts" => [] }, /accounts must be a non-empty list/],
      "a mapping by label" => [{ "accounts" => { "personal" => { "account" => "my" } } }, /must be a non-empty list/]
    }.each do |description, (override, error)|
      it "rejects #{description}" do
        write(base.merge(override).compact)
        expect { described_class.load(path) }.to raise_error(OpAgent::ConfigError, error)
      end
    end

    {
      "an entry that is not a mapping" => [["my"], /accounts\[0\] must be a mapping/],
      "unknown keys in an entry" => [[listed("x", "my", "OP_SESSION_A").merge("vault" => "v")],
                                     /unknown keys in accounts\[0\]: vault/],
      "an entry without a label" => [[{ "account" => "my", "session_env" => "OP_SESSION_A" }],
                                     /accounts\[0\].label must be/],
      "a label starting with -" => [[listed("-x", "my", "OP_SESSION_A")], /accounts\[0\].label must be/],
      "an entry without account" => [[{ "label" => "x", "session_env" => "OP_SESSION_A" }],
                                     /accounts\[0\].account is required/],
      "an entry without session_env on linux" => [[listed("x", "my")], /accounts\[0\].session_env is required/],
      "the same label twice" => [[listed("a", "my", "OP_SESSION_A"), listed("a", "work", "OP_SESSION_B")],
                                 /label a is used more than once/],
      "the same account twice" => [[listed("a", "my", "OP_SESSION_A"), listed("b", "my", "OP_SESSION_B")],
                                   /account my is listed more than once/],
      "the same session_env twice" => [[listed("a", "a", "OP_SESSION_A"), listed("b", "b", "OP_SESSION_A")],
                                       /session_env OP_SESSION_A is used by more than one account/],
      "a label that is another account" => [[listed("a", "b", "OP_SESSION_A"), listed("b", "c", "OP_SESSION_B")],
                                            /label b is the account of a/]
    }.each do |description, (accounts, error)|
      it "rejects #{description} in the list" do
        write(with_accounts(accounts, default_account: "a"))
        expect { described_class.load(path) }.to raise_error(OpAgent::ConfigError, error)
      end
    end

    it "rejects session_env for the windows backend" do
      write(with_accounts([listed("work", "work", "OP_SESSION_U2")], backend: "windows", default_account: nil))
      expect { described_class.load(path) }.to raise_error(OpAgent::ConfigError, /only for the linux backend/)
    end

    it "rejects default_account without accounts" do
      write({ "backend" => "windows", "executable" => "/mnt/c/op.exe", "default_account" => "work" })
      expect { described_class.load(path) }.to raise_error(OpAgent::ConfigError, /default_account needs accounts/)
    end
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
