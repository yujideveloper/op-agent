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

  after { env.cleanup }

  before do
    other = { "shorthand" => "other", "email" => "me@example.org", "user_uuid" => "OTHERUSER1" }
    env.write_fake("accounts.json", JSON.generate([TestEnv::ACCOUNT, other]))
    output, status = env.op_on_terminal("unlock", bin: TestEnv::BIN_AGENT)
    raise output unless status.success?
  end

  it "runs operations with the default account" do
    expect(env.op("read", reference)[0]).to eq("s3cret value\n")
    expect(env.op("read", "--account", "personal", reference)[0]).to eq("s3cret value\n")
    expect(env.read_fake("calls").lines.grep(/^read /)).to all(eq("read REF --account testaccount\n"))
    expect(env.read_fake("envs").lines.last).not_to include("OP_SESSION_other")
  end

  it "refuses another configured account before running anything" do
    calls = env.read_fake("calls")
    _, stderr, status = env.op("read", "--account", "work", reference)
    expect([status.exitstatus, stderr]).to match([1, /configured as work, but only the default.*ACCOUNT_MISMATCH/])
    expect(env.read_fake("calls").delete_prefix(calls)).to eq("account list --format=json\n")
  end

  it "locks every account" do
    expect(env.agent("lock")[0]).to eq("op-agent: locked\n")
    expect(env.read_fake("calls").lines.grep(/^signout /)).to eq(["signout --account testaccount\n"])
    expect(env.agent("status")[0]).to include("state: locked")
    locks = JSON.parse(File.read(File.join(env.runtime_dir, "locks.json")))
    expect(locks["locked_accounts"]).to eq(%w[OTHERUSER1 TESTUSER1])
  end
end
