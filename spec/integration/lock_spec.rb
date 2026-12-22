# frozen_string_literal: true

RSpec.describe "explicit lock", :integration do
  let(:env) { TestEnv.new }
  let(:reference) { "op://vault/item/password" }
  let(:marker) { File.join(env.runtime_dir, "locked") }

  after { env.cleanup }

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

  it "stays locked across stop and a lazy restart" do
    sign_in
    env.agent("lock")
    env.agent("stop")
    expect(File.exist?(marker)).to be(true)
    _, stderr, = env.op("read", reference)
    expect(stderr).to include("(LOCKED)")

    sign_in
    expect(File.exist?(marker)).to be(false)
    expect(env.op("read", reference)[0]).to eq("s3cret value\n")
  end

  it "locks while stopped without starting the agent" do
    expect(env.agent("lock")[0]).to eq("op-agent: locked (agent not running)\n")
    expect(File.exist?(File.join(env.runtime_dir, "agent.sock"))).to be(false)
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
