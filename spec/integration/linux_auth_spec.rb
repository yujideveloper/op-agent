# frozen_string_literal: true

RSpec.describe "Linux sign-in", :integration do
  let(:env) { TestEnv.new }
  let(:reference) { "op://vault/item/password" }

  after { env.cleanup }

  def sign_in
    output, status = env.op_on_terminal("read", reference)
    expect(status.exitstatus).to eq(0), output
    output
  end

  it "prompts on the terminal and shares the session with other clients" do
    output = sign_in
    expect(output).to include("Enter the password: ")
    expect(output).to include("s3cret value")

    stdout, stderr, status = env.op("read", reference)
    expect([stdout, stderr, status.exitstatus]).to eq(["s3cret value\n", "", 0])
  end

  it "does not echo the password and never shows the token" do
    output = sign_in
    token = env.read_fake("tokens").strip
    expect(output).not_to include(TestEnv::PASSWORD)
    expect(output).not_to include(token)
  end

  it "passes the token only through the session variable" do
    sign_in
    env.op("read", reference)
    token = env.read_fake("tokens").strip
    expect(env.read_fake("calls")).not_to include(token)
    allowed = %w[HOME LANG LC_ALL LC_CTYPE LC_MESSAGES LOGNAME PATH TERM TZ USER] + [TestEnv::SESSION_ENV]
    env.read_fake("envs").split("\n").each do |names|
      expect(names.split(",") - allowed).to eq([])
    end
  end

  it "keeps secrets, references and tokens out of the agent log" do
    sign_in
    env.op("run", "--no-masking", "--", "/bin/true", extra_env: { "X" => "op://vault/item/token" })
    log = File.read(File.join(env.root, "state", "agent.log"))
    token = env.read_fake("tokens").strip
    expect([token, "s3cret", "tok-123", "op://", TestEnv::PASSWORD].select { |s| log.include?(s) }).to eq([])
    expect(log).to include("execute:read ok")
  end

  it "fails without a terminal and points to op-agent unlock" do
    stdout, stderr, status = env.op("read", reference)
    expect([stdout, status.exitstatus]).to eq(["", 1])
    expect(stderr).to match(/^op-agent: .*op-agent unlock.*\(AUTH_REQUIRED\)$/)
  end

  it "keeps the agent signed out after a wrong password" do
    output, status = env.op_on_terminal("read", reference, password: "wrong")
    expect([status.exitstatus, output]).to match([1, /AUTH_FAILED/])
    expect(env.agent("status")[0]).to include("state: ready")
  end

  it "signs in with op-agent unlock" do
    output, status = env.op_on_terminal("unlock", bin: TestEnv::BIN_AGENT)
    expect([status.exitstatus, output]).to match([0, /unlocked/])
    expect(env.op("read", reference)[0]).to eq("s3cret value\n")
  end

  it "cancels sign-in on Ctrl-C" do
    output = +""
    PTY.spawn(env.env, *TestEnv.command(TestEnv::BIN_OP), "read", reference) do |reader, writer, pid|
      output << env.send(:read_until, reader, "Enter the password: ")
      writer.write("\x03")
      output << env.send(:read_rest, reader)
      Process.wait(pid)
    end
    expect(output).to match(/AUTH_CANCELLED|sign-in failed/)
    expect(env.agent("status")[0]).to include("state: ready")
  end

  it "suggests unlock when an unidentified failure occurs" do
    sign_in
    env.write_fake("expired_stderr", "[ERROR] 2026/01/01 00:00:00 session expired\n")
    stdout, stderr, status = env.op("read", reference)
    expect([stdout, status.exitstatus]).to eq(["", 1])
    expect(stderr).to eq("[ERROR] 2026/01/01 00:00:00 session expired\n" \
                         "op-agent: if this is an authentication error, run `op-agent unlock` to sign in again\n")
  end

  context "with the rules of a known CLI version" do
    let(:not_signed_in) do
      "[ERROR] 2026/01/01 00:00:00 You are not currently signed in. Please run `op signin --help` for instructions\n"
    end

    before do
      env.write_fake("version", "2.5.1")
      sign_in
      env.write_fake("expired_stderr", not_signed_in)
    end

    it "asks for op-agent unlock without a terminal and drops the session" do
      stdout, stderr, status = env.op("vault", "list")
      expect([stdout, status.exitstatus]).to eq(["", 1])
      expect(stderr).to include("no longer valid").and include("(AUTH_REQUIRED)")
      expect(env.agent("status")[0]).to include("state: ready")
    end

    it "signs in again on a terminal and retries the read once" do
      output, status = env.op_on_terminal("vault", "list")
      expect(status.exitstatus).to eq(0), output
      expect(output).to include("Enter the password: ")
      expect(env.read_fake("calls").scan(/^vault list/).size).to eq(2)
    end
  end

  it "re-authenticates on an explicit unlock when the session is no longer valid" do
    sign_in
    env.write_fake("expired_stderr", "expired\n")
    output, status = env.op_on_terminal("unlock", bin: TestEnv::BIN_AGENT)
    expect([status.exitstatus, output]).to match([0, /Enter the password: .*unlocked/m])
  end

  it "passes --format and other allowed flags through" do
    sign_in
    stdout, = env.op("item", "get", "example", "--vault", "Private", "--format", "json")
    expect(JSON.parse(stdout)).to eq("args" => ["item", "get", "--vault=Private", "--format=json", "example"])
  end

  it "refuses unsupported commands and options" do
    expect(env.op("item", "delete", "x")[1]).to include("unsupported command: item delete")
    _, stderr, = env.op("read", reference, "--session", "token")
    expect(stderr).to include("UNSUPPORTED")
    expect(env.read_fake("calls")).to eq("")
  end
end
