# frozen_string_literal: true

RSpec.describe "explicit lock", :integration do
  let(:env) { TestEnv.new }
  let(:reference) { "op://vault/item/password" }
  let(:marker) { File.join(env.runtime_dir, "locked") }
  let(:store) { File.join(env.runtime_dir, "locks.json") }

  after { env.cleanup }

  def locked_ids
    JSON.parse(File.read(store)).fetch("locked_accounts")
  end

  def sign_in(bin: TestEnv::BIN_AGENT, args: ["unlock"])
    output, status = env.op_on_terminal(*args, bin: bin)
    expect(status.exitstatus).to eq(0), output
  end

  it "refuses requests and signs out until unlocked" do
    sign_in
    expect(env.agent("lock")[0]).to eq("op-agent: locked\n")
    expect(env.read_fake("calls")).to include("signout --account testaccount")
    _, stderr, status = env.op("read", reference)
    expect([status.exitstatus, stderr]).to match([1, /\(LOCKED\)/])
    expect(env.agent("status")[0]).to include("state: locked")
  end

  it "stays locked across stop and a lazy restart, with the marker of a single account" do
    sign_in
    calls = env.read_fake("calls")
    expect(env.agent("lock")).to match(["op-agent: locked\n", "", anything])
    env.agent("stop")
    expect([File.exist?(marker), File.exist?(store)]).to eq([true, false])
    _, stderr, = env.op("read", reference)
    expect(stderr).to include("(LOCKED)")

    sign_in
    expect(File.exist?(marker)).to be(false)
    expect(env.op("read", reference)[0]).to eq("s3cret value\n")
    expect(env.read_fake("calls").delete_prefix(calls)).not_to include("account list")
  end

  it "clears the ID that several accounts left, and says what to do when it cannot be found" do
    FileUtils.mkdir_p(env.runtime_dir, mode: 0o700)
    File.write(store, JSON.generate({ "version" => 1, "locked_accounts" => ["TESTUSER1"] }), perm: 0o600)
    env.write_fake("accounts.json", "[]")
    output, status = env.op_on_terminal("unlock", bin: TestEnv::BIN_AGENT)
    expect([status.exitstatus, output]).to match([1, /set account in the configuration.*PERSIST_FAILED/])

    env.write_fake("accounts.json", JSON.generate([TestEnv::ACCOUNT]))
    env.agent("restart")
    sign_in
    expect(locked_ids).to eq([])
  end

  it "moves the marker of an earlier version into the store on unlock" do
    FileUtils.mkdir_p(env.runtime_dir, mode: 0o700)
    File.open(marker, File::WRONLY | File::CREAT, 0o600, &:close)
    File.write(store, JSON.generate({ "version" => 1, "locked_accounts" => ["GONEUSER"] }), perm: 0o600)
    expect(env.op("read", reference)[1]).to include("(LOCKED)")

    sign_in
    expect([File.exist?(marker), locked_ids]).to eq([false, ["GONEUSER"]])
  end

  it "refuses to operate with an untrustworthy store" do
    FileUtils.mkdir_p(env.runtime_dir, mode: 0o700)
    File.write(store, "{", perm: 0o600)
    _, stderr, = env.op("read", reference)
    expect(stderr).to include("LOCK_MARKER_INVALID")
    expect(env.agent("stop")[2].exitstatus).to eq(0)
    stdout, = env.agent("status")
    expect(stdout).to include("lock: invalid lock state")
  end

  it "locks while stopped without starting the agent" do
    expect(env.agent("lock")[0]).to eq("op-agent: locked (agent not running)\n")
    expect(File.exist?(File.join(env.runtime_dir, "agent.sock"))).to be(false)
    expect(File.exist?(marker)).to be(true)
    stdout, _, status = env.agent("status")
    expect([status.exitstatus, stdout]).to match([3, /lock: locked/])
  end

  it "requires a fresh sign-in to unlock" do
    sign_in
    env.agent("lock")
    output, status = env.op_on_terminal("unlock", bin: TestEnv::BIN_AGENT, password: "wrong")
    expect(status.exitstatus).to eq(1), output
    expect(File.exist?(marker)).to be(true)
    expect(env.op("read", reference)[1]).to include("(LOCKED)")
  end

  it "maps op signout and op signin to lock and unlock" do
    sign_in(bin: TestEnv::BIN_OP, args: ["signin"])
    expect(env.op("signout")[0]).to eq("op-agent: locked\n")
    sign_in(bin: TestEnv::BIN_OP, args: ["signin"])
    expect(env.op("read", reference)[0]).to eq("s3cret value\n")
  end

  it "refuses to operate with an untrustworthy marker" do
    FileUtils.mkdir_p(env.runtime_dir, mode: 0o700)
    File.symlink("/etc/hostname", marker)
    _, stderr, = env.op("read", reference)
    expect(stderr).to include("LOCK_MARKER_INVALID")
    expect(env.agent("status")[0]).to include("invalid_lock_marker")
  end

  it "stays locked when the marker cannot be removed after sign-in" do
    sign_in
    env.agent("lock")
    File.chmod(0o500, env.runtime_dir)
    output, status = env.op_on_terminal("unlock", bin: TestEnv::BIN_AGENT)
    File.chmod(0o700, env.runtime_dir)
    expect([status.exitstatus, output]).to match([1, /PERSIST_FAILED/])
    expect(env.op("read", reference)[1]).to include("(LOCKED)")
    expect(env.read_fake("calls").scan("signout").size).to eq(2)
  end

  it "cancels a sign-in in progress" do
    PTY.spawn(env.env, *TestEnv.command(TestEnv::BIN_OP), "read", reference) do |reader, _writer, pid|
      env.send(:read_until, reader, "Enter the password: ")
      expect(env.agent("lock")[0]).to eq("op-agent: locked\n")
      output = env.send(:read_rest, reader)
      Process.wait(pid)
      expect(output).to include("CANCELLED")
    end
  end
end
