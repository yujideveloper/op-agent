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

  it "accepts ls for item list and vault list" do
    output, status = env.op_on_terminal("unlock", bin: TestEnv::BIN_AGENT)
    raise output unless status.success?

    expect(JSON.parse(env.op("item", "ls", "--vault", "v")[0])).to eq("args" => %w[item list --vault=v])
    expect(JSON.parse(env.op("vault", "ls")[0])).to eq("args" => %w[vault list])
  end
end
