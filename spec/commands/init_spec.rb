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
    init("--backend", "linux", "--account", "USERUUID2")
    expect(written).to include("account" => "USERUUID2", "session_env" => "OP_SESSION_USERUUID2")
  end

  it "reports a missing account" do
    test_env.write_fake("accounts.json", "[]\n")
    expect { init("--backend", "linux") }.to raise_error(OpAgent::ConfigError, /account add/)
    expect { init("--backend", "linux", "--account", "none") }
      .to raise_error(OpAgent::ConfigError, /account add/)
    test_env.write_fake("accounts.json", JSON.generate([account]))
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

  it "does not write an email, which the official CLI does not take" do
    init("--backend", "linux", "--account", "user@example.com")
    expect(written["account"]).to eq("my")
  end

  context "with several accounts" do
    # As the official CLIs list them: the Linux CLI gives the address with
    # its scheme, and the Windows CLI gives no shorthand.
    let(:personal) { account.merge("url" => "https://my.example.com") }
    let(:work) do
      { "url" => "https://team.example.com", "email" => "work@example.com", "user_uuid" => "USERUUID2",
        "account_uuid" => "ACCOUNTUUID2", "shorthand" => "team" }
    end

    def list(*accounts)
      test_env.write_fake("accounts.json", JSON.generate(accounts))
    end

    before { list(personal, work) }

    it "writes them by user ID, labelled with their shorthands" do
      init("--backend", "linux", "--account", "my", "--account=team.example.com", "--default-account", "team")
      expect(written.except("backend", "executable")).to eq(
        "default_account" => "team",
        "accounts" => [
          { "label" => "my", "account" => "USERUUID1", "session_env" => "OP_SESSION_USERUUID1" },
          { "label" => "team", "account" => "USERUUID2", "session_env" => "OP_SESSION_USERUUID2" }
        ]
      )
      expect(stdout.string).to include("Accounts: my, team (default)\n")
    end

    it "takes labels, and any name of an account as the default" do
      init("--backend", "linux", "--account", "home=my", "--account=work=work@example.com",
           "--default-account", "work@example.com")
      expect(written["accounts"].map { |a| a["label"] }).to eq(%w[home work])
      expect(written["default_account"]).to eq("work")
    end

    it "labels accounts of the Windows CLI from their sign-in addresses" do
      list(*[personal, work].map { |a| a.except("shorthand").merge("url" => a["url"].delete_prefix("https://")) })
      init("--backend", "windows", "--executable", test_env.executable, "--account", "USERUUID1",
           "--account", "USERUUID2", "--default-account", "my")
      expect(written["accounts"]).to eq([{ "label" => "my", "account" => "USERUUID1" },
                                         { "label" => "team", "account" => "USERUUID2" }])
    end

    it "lists a single account that is given a label" do
      init("--backend", "linux", "--account", "work=team")
      expect(written).to include("default_account" => "work", "accounts" => [include("label" => "work")])
    end

    it "requires a default account among those given" do
      expect { init("--backend", "linux", "--account", "my", "--account", "team") }
        .to raise_error(OpAgent::UsageError, /need --default-account/)
      expect { init("--backend", "linux", "--account", "my", "--account", "team", "--default-account", "x") }
        .to raise_error(OpAgent::ConfigError, /must be one of: my, team/)
      expect { init("--backend", "linux", "--account", "my", "--default-account", "my") }
        .to raise_error(OpAgent::UsageError, /needs several/)
    end

    it "refuses an empty label or name" do
      ["=my", "work=", ""].each do |value|
        expect { init("--backend", "linux", "--account", value) }.to raise_error(OpAgent::UsageError, /LABEL=NAME/)
      end
    end

    it "refuses the same account twice and labels that do not tell accounts apart" do
      add = lambda do |*names|
        init("--backend", "linux", *names.map { |name| "--account=#{name}" }, "--default-account", "a")
      end
      expect { add.call("a=my", "b=USERUUID1") }.to raise_error(OpAgent::ConfigError, /same account.*\(a, b\)/)
      expect { add.call("a=my", "a=team") }.to raise_error(OpAgent::ConfigError, /two accounts have the label a/)
      list(personal, work, work.merge("shorthand" => "a", "url" => "https://a.example.com", "user_uuid" => "USERUUID3",
                                      "email" => "a@example.com", "account_uuid" => "ACCOUNTUUID3"))
      expect { add.call("a=my", "b=team") }.to raise_error(OpAgent::ConfigError, /label a also names another/)
      expect(File.exist?(path)).to be(false)
    end

    it "offers names that tell apart accounts sharing one" do
      list(personal, personal.merge("shorthand" => "my2", "user_uuid" => "USERUUID3"))
      expect { init("--backend", "linux", "--account", "my.example.com") }
        .to raise_error(OpAgent::ConfigError, /names several accounts; use one of: my, my2/)
    end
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
