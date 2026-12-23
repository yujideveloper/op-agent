# frozen_string_literal: true

RSpec.describe "op-agent completion", :integration do
  let(:env) { TestEnv.new }

  after { env.cleanup }

  it "prints a bash script that defines the completion functions" do
    stdout, stderr, status = env.agent("completion", "bash")
    expect([status.exitstatus, stderr]).to eq([0, ""])
    expect(stdout).to include("_op_agent_op()", "complete -F _op_agent_op op")
    expect(stdout).not_to include("@@")
  end

  it "prints the labels of the configured accounts without the CLI or the agent" do
    expect(env.agent("completion", "labels")).to match(["testaccount\n", "", be_success])
    expect(env.read_fake("calls")).to eq("")
    expect(File.exist?(env.runtime_dir)).to be(false)
    File.write(env.config_path, "accounts: broken\n")
    expect(env.agent("completion", "labels")).to match(["", "", be_success])
  end
end
