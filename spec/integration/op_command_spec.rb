# frozen_string_literal: true

RSpec.describe "op commands that mirror the official CLI", :integration do
  let(:env) { TestEnv.new }

  after { env.cleanup }

  it "prints only the official CLI's version for --version" do
    env.write_fake("version", "2.5.1")
    stdout, _, status = env.op("--version")
    expect([stdout, status.exitstatus]).to eq(["2.5.1\n", 0])
  end

  it "exits with 1 on a usage error, as the official CLI does" do
    _, stderr, status = env.op("vault", "list", "--bogus")
    expect([status.exitstatus, stderr]).to match([1, /--bogus/])
  end

  it "shows help for -h and --help before --, and leaves them to the command after it" do
    expect(env.op("run", "-h")[0]).to include("op-agent")
    expect(env.op("vault", "list", "--help")[0]).to include("op-agent")
    stdout, _, status = env.op("run", "--no-masking", "--", "echo", "-h", "--help")
    expect([stdout, status.exitstatus]).to eq(["-h --help\n", 0])
  end

  it "accepts ls for item list and vault list" do
    output, status = env.op_on_terminal("unlock", bin: TestEnv::BIN_AGENT)
    raise output unless status.success?

    expect(JSON.parse(env.op("item", "ls", "--vault", "v")[0])).to eq("args" => %w[item list --vault=v])
    expect(JSON.parse(env.op("vault", "ls")[0])).to eq("args" => %w[vault list])
  end

  describe "--account" do
    let(:reference) { "op://vault/item/password" }

    before do
      env.write_fake("accounts.json", JSON.generate([
                                                      { "shorthand" => "testaccount", "email" => "me@example.com" },
                                                      { "shorthand" => "other", "email" => "me@example.org" }
                                                    ]))
      output, status = env.op_on_terminal("unlock", bin: TestEnv::BIN_AGENT)
      raise output unless status.success?
    end

    it "is accepted for the configured account and never passed on" do
      expect(env.op("read", "--account", "testaccount", reference)[0]).to eq("s3cret value\n")
      expect(env.op("read", "--account=me@example.com", reference)[0]).to eq("s3cret value\n")
      expect(env.op("--account", "testaccount", "read", reference)[0]).to eq("s3cret value\n")
      expect(env.read_fake("calls").lines.grep(/^read /)).to all(eq("read REF --account testaccount\n"))
    end

    it "refuses another account before running anything" do
      calls = env.read_fake("calls")
      _, stderr, status = env.op("read", reference, "--account", "other")
      expect([status.exitstatus, stderr]).to match([1, /serves account testaccount, not other.*ACCOUNT_MISMATCH/])
      expect(env.read_fake("calls").delete_prefix(calls)).to eq("account list --format=json\n")
    end

    it "is checked for op run and left alone after --" do
      stdout, _, status = env.op("run", "--account", "testaccount", "--no-masking", "--",
                                 "echo", "--account", "other")
      expect([stdout, status.exitstatus]).to eq(["--account other\n", 0])
      _, stderr, = env.op("run", "--account", "other", "--no-masking", "--", "true")
      expect(stderr).to include("ACCOUNT_MISMATCH")
    end

    it "may come from OP_ACCOUNT, which --version ignores" do
      other = { "OP_ACCOUNT" => "other" }
      expect(env.op("read", reference, extra_env: { "OP_ACCOUNT" => "testaccount" })[0]).to eq("s3cret value\n")
      expect(env.op("read", reference, extra_env: other)[1]).to include("ACCOUNT_MISMATCH")
      expect(env.op("--version", extra_env: other)[2].exitstatus).to eq(0)
      expect(env.op("run", "--no-masking", "--", "echo", "no references", extra_env: other)[0]).to eq("no references\n")
    end

    it "leaves help alone" do
      stdout, _, status = env.op("--account", "other", "help")
      expect([status.exitstatus, stdout]).to match([0, /Supported commands/])
    end

    it "is checked before --version" do
      _, stderr, status = env.op("--account", "other", "--version")
      expect([status.exitstatus, stderr]).to match([1, /ACCOUNT_MISMATCH/])
      expect(env.op("--version", "--account", "testaccount")[2].exitstatus).to eq(0)
    end

    it "is ignored when empty, as in the official CLI" do
      stdout, _, status = env.op("run", "--account=", "--no-masking", "--", "echo", "Hello")
      expect([stdout, status.exitstatus]).to eq(["Hello\n", 0])
      expect(env.op("read", "--account", "", reference)[0]).to eq("s3cret value\n")
    end

    it "refuses different values" do
      _, stderr, status = env.op("vault", "list", "--account", "testaccount", "--account", "other")
      expect([status.exitstatus, stderr]).to match([1, /different values/])
    end
  end
end
