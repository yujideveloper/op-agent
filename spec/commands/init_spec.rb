# frozen_string_literal: true

RSpec.describe OpAgent::Commands::Init do
  let(:test_env) { TestEnv.new }
  let(:dir) { Dir.mktmpdir }
  let(:path) { File.join(dir, "op-agent", "config.yml") }
  let(:stdout) { StringIO.new }
  let(:path_env) { File.dirname(test_env.executable) }
  let(:account) do
    { "url" => "my.example.com", "email" => "user@example.com", "user_uuid" => "USERUUID1",
      "account_uuid" => "ACCOUNTUUID1", "shorthand" => "my" }
  end

  before { test_env.write_fake("accounts.json", JSON.generate([account])) }

  after do
    FileUtils.rm_rf(dir)
    FileUtils.rm_rf(test_env.root)
  end

  def init(*args, env_path: path_env)
    described_class.new(stdout: stdout, path: path, env: { "PATH" => env_path, "HOME" => Dir.home }).call(args)
  end

  def written
    YAML.safe_load_file(path)
  end

  it "writes a private Linux configuration from the official CLI's account list" do
    expect(init("--backend", "linux")).to eq(0)
    expect(written).to eq("backend" => "linux", "executable" => test_env.executable, "account" => "my",
                          "session_env" => "OP_SESSION_USERUUID1")
    expect(File.stat(path).mode & 0o777).to eq(0o600)
    expect(File.stat(File.dirname(path)).mode & 0o777).to eq(0o700)
    expect(OpAgent::Config.load(path)).to be_linux
    expect(stdout.string).to include("wrote #{path}")
  end

  it "skips the op-agent wrapper on PATH" do
    init("--backend=linux", env_path: [File.dirname(TestEnv::BIN_OP), path_env].join(":"))
    expect(written["executable"]).to eq(test_env.executable)
  end

  it "refuses an existing file unless --force is given" do
    init("--backend", "linux")
    expect { init("--backend", "linux") }.to raise_error(OpAgent::UsageError, /already exists/)
    test_env.write_fake("accounts.json", JSON.generate([account.merge("shorthand" => "other")]))
    init("--backend", "linux", "--force")
    expect(written["account"]).to eq("other")
  end

  it "asks for --account when several accounts are set up" do
    other = account.merge("shorthand" => "work", "email" => "work@example.com", "user_uuid" => "USERUUID2")
    test_env.write_fake("accounts.json", JSON.generate([account, other]))
    expect { init("--backend", "linux") }.to raise_error(OpAgent::ConfigError, /--account with one of: my, work/)
    init("--backend", "linux", "--account", "work@example.com")
    expect(written).to include("account" => "work@example.com", "session_env" => "OP_SESSION_USERUUID2")
  end

  it "reports a missing account" do
    test_env.write_fake("accounts.json", "[]\n")
    expect { init("--backend", "linux") }.to raise_error(OpAgent::ConfigError, /account add/)
    expect { init("--backend", "linux", "--account", "none") }.to raise_error(OpAgent::ConfigError, /not in/)
    expect(File.exist?(path)).to be(false)
  end

  it "writes a Windows configuration without asking the CLI" do
    windows_dir = File.join(dir, "windows")
    FileUtils.mkdir_p(windows_dir)
    op_exe = File.join(windows_dir, "op.exe")
    FileUtils.cp(test_env.executable, op_exe)
    init("--backend", "windows", env_path: windows_dir)
    expect(written).to eq("backend" => "windows", "executable" => op_exe)
    expect(test_env.read_fake("calls")).to eq("")
  end

  it "refuses the wrapper as the executable without running it" do
    expect { init("--backend", "linux", "--executable", TestEnv::BIN_OP) }
      .to raise_error(OpAgent::ConfigError, /wrapper/)
  end

  it "requires a backend and reports an executable missing from PATH" do
    expect { init }.to raise_error(OpAgent::UsageError, /--backend linux or windows/)
    expect { init("--backend", "windows") }.to raise_error(OpAgent::ConfigError, /op\.exe.*not found on PATH/)
  end
end
