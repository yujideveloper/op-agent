# frozen_string_literal: true

RSpec.describe "several accounts", :integration do
  let(:env) do
    TestEnv.new("default_account" => "personal",
                "accounts" => [
                  { "label" => "personal", "account" => "testaccount", "session_env" => TestEnv::SESSION_ENV },
                  { "label" => "work", "account" => "other", "session_env" => "OP_SESSION_other" }
                ])
  end
  let(:reference) { "op://vault/item/password" }
  let(:work) { { "OP_ACCOUNT" => "work" } }

  after { env.cleanup }

  before do
    other = { "shorthand" => "other", "email" => "me@example.org", "user_uuid" => "OTHERUSER1" }
    env.write_fake("accounts.json", JSON.generate([TestEnv::ACCOUNT, other]))
    env.write_fake("session_env.other", "OP_SESSION_other")
    env.write_fake("secrets.json.other", JSON.generate("op://vault/item/password" => "work value"))
  end

  def unlock(*args)
    output, status = env.op_on_terminal("unlock", *args, bin: TestEnv::BIN_AGENT)
    raise output unless status.success?

    output
  end

  def states
    env.agent("status")[0].lines.drop(2).map(&:split)
  end

  def locked_ids
    JSON.parse(File.read(File.join(env.runtime_dir, "locks.json")))["locked_accounts"]
  end

  it "are written to the configuration by init" do
    path = File.join(env.root, "init.yml")
    stdout, stderr, status = env.agent("init", "--backend", "linux", "--executable", env.executable,
                                       "--account", "personal=testaccount", "--account", "work=me@example.org",
                                       "--default-account", "personal", extra_env: { "OP_AGENT_CONFIG" => path })
    expect([status.exitstatus, stderr, stdout]).to match([0, "", /Accounts: personal \(default\), work$/])
    expect(YAML.safe_load_file(path)).to eq(
      "backend" => "linux", "executable" => env.executable, "default_account" => "personal",
      "accounts" => [
        { "label" => "personal", "account" => "TESTUSER1", "session_env" => "OP_SESSION_TESTUSER1" },
        { "label" => "work", "account" => "OTHERUSER1", "session_env" => "OP_SESSION_OTHERUSER1" }
      ]
    )
  end

  it "signs in to each account on its own" do
    expect(unlock).to include("sign in to 1Password account personal (testaccount)", "op-agent: unlocked personal")
    expect(states).to eq([%w[personal * authorized], %w[work ready]])
    _, stderr, = env.op("read", "--account", "work", reference)
    expect(stderr).to match(/`op-agent unlock --account work`.*AUTH_REQUIRED/)

    expect(unlock("--account", "work")).to include("sign in to 1Password account work (other)", "unlocked work")
    expect(states).to eq([%w[personal * authorized], %w[work authorized]])
  end

  context "when signed in to both" do
    before do
      unlock
      unlock("--account=work")
    end

    it "chooses by --account, then OP_ACCOUNT, then the default" do
      expect(env.op("read", reference)[0]).to eq("s3cret value\n")
      expect(env.op("read", reference, extra_env: work)[0]).to eq("work value\n")
      expect(env.op("--account", "me@example.org", "read", reference)[0]).to eq("work value\n")
      expect(env.op("read", "--account", "personal", reference, extra_env: work)[0]).to eq("s3cret value\n")
      expect(env.op("read", reference, extra_env: { "OP_ACCOUNT" => "" })[0]).to eq("s3cret value\n")
    end

    it "gives the CLI only the account and session of the operation" do
      env.op("read", reference, extra_env: work)
      expect(env.read_fake("calls").lines.last).to eq("read REF --account other\n")
      expect(env.read_fake("envs").lines.last).to include("OP_SESSION_other")
      expect(env.read_fake("envs").lines.last).not_to include(TestEnv::SESSION_ENV)
    end

    it "refuses an account that is not configured before running anything" do
      calls = env.read_fake("calls")
      _, stderr, status = env.op("read", reference, extra_env: { "OP_ACCOUNT" => "third" })
      expect([status.exitstatus, stderr]).to match([1, /third is not configured.*personal, work.*ACCOUNT_MISMATCH/])
      expect(env.read_fake("calls").delete_prefix(calls)).to eq("account list --format=json\n")
    end

    it "resolves op run and op inject from the chosen account" do
      variables = { "X" => reference, "OP_ACCOUNT" => "work" }
      stdout, = env.op("run", "--no-masking", "--", "sh", "-c", "echo $X $OP_ACCOUNT", extra_env: variables)
      expect(stdout).to eq("work value work\n")
      stdout, = env.op("run", "--account", "personal", "--no-masking", "--", "sh", "-c", "echo $X $OP_ACCOUNT",
                       extra_env: variables)
      expect(stdout).to eq("s3cret value work\n")
      expect(env.op("inject", "--account", "work", stdin_data: "v={{ #{reference} }}")[0]).to eq("v=work value")
    end

    it "starts nothing when the chosen account lacks a reference" do
      stdout, stderr, status = env.op("run", "--", "echo", "started",
                                      extra_env: work.merge("X" => reference, "Y" => "op://vault/item/token"))
      expect([stdout, status.exitstatus, stderr]).to match(["", 1, /could not resolve Y/])
    end

    it "locks and unlocks one account without the other" do
      expect(env.agent("lock", "--account", "work")[0]).to eq("op-agent: locked work\n")
      expect(env.read_fake("calls").lines.grep(/^signout /)).to eq(["signout --account other\n"])
      expect(env.op("read", reference, extra_env: work)[1]).to match(/account work is locked.*LOCKED/)
      expect(env.op("read", reference)[0]).to eq("s3cret value\n")
      expect(states.last).to eq(%w[work locked])

      env.agent("restart")
      expect(states).to eq([%w[personal * ready], %w[work locked]])
      unlock("--account", "work")
      expect([states.last, locked_ids]).to eq([%w[work authorized], []])
    end

    it "locks every account whatever OP_ACCOUNT says, and only the chosen one with op signout" do
      expect(env.op("signout", extra_env: work)[0]).to eq("op-agent: locked work\n")
      expect(locked_ids).to eq(%w[OTHERUSER1])
      expect(env.agent("lock", extra_env: work)[0]).to eq("op-agent: locked\n")
      expect(locked_ids).to eq(%w[OTHERUSER1 TESTUSER1])
      expect(states).to eq([%w[personal * locked], %w[work locked]])
    end
  end

  it "keeps working for one account, and locks it, while another signs in" do
    unlock
    output = +""
    PTY.spawn(env.env, *TestEnv.command(TestEnv::BIN_OP), "signin", "--account", "work") do |reader, writer, pid|
      env.send(:read_until, reader, "Enter the password: ")
      expect(states.last).to eq(%w[work authenticating])
      expect(env.op("read", reference)[0]).to eq("s3cret value\n")
      expect(env.agent("lock", "--account", "personal")[2].exitstatus).to eq(0)
      writer.write("#{TestEnv::PASSWORD}\n")
      output << env.send(:read_rest, reader)
      Process.wait(pid)
    end
    expect(output).to include("op-agent: unlocked work")
    expect(states).to eq([%w[personal * locked], %w[work authorized]])
  end

  it "locks and shows one account while the agent is stopped" do
    expect(env.agent("lock", "--account", "work")[0]).to eq("op-agent: locked work (agent not running)\n")
    expect(locked_ids).to eq(%w[OTHERUSER1])
    stdout, _, status = env.agent("status")
    expect(status.exitstatus).to eq(3)
    expect(stdout).to match(/^personal +\* +not locked\nwork +locked \(run `op-agent unlock --account work`\)$/)
    expect(env.agent("status", "--account", "work")[0]).not_to include("personal")
    expect(env.agent("lock", "--account", "third")[1]).to include("third is not configured")
    expect(locked_ids).to eq(%w[OTHERUSER1])
  end

  it "refuses an empty --account for op-agent, where none means every account" do
    _, stderr, status = env.agent("lock", "--account", "")
    expect([status.exitstatus, stderr]).to match([2, /must not be empty/])
    expect(File.exist?(File.join(env.runtime_dir, "locks.json"))).to be(false)
  end
end
