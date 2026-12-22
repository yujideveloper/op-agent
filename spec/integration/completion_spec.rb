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
end
