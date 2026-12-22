# frozen_string_literal: true

RSpec.describe OpAgent::Backends::Windows do
  let(:config) { OpAgent::Config.new({ "backend" => "windows", "executable" => "/mnt/c/op.exe" }) }
  let(:runner) { instance_double(OpAgent::ProcessRunner) }
  let(:backend) { described_class.new(config: config, account: config.default_account, runner: runner) }
  let(:context) { instance_double(OpAgent::AuthContext, interactive?: false, cancelled: -> { false }) }

  def result(code)
    OpAgent::ProcessRunner::Result.new(exit_code: code, termsig: nil, stdout: "out", stderr: "")
  end

  around do |example|
    ENV["WSL_INTEROP"] = "/run/WSL/1_interop"
    ENV["OP_SESSION_x"] = "leak"
    example.run
  ensure
    ENV.delete("WSL_INTEROP")
    ENV.delete("OP_SESSION_x")
  end

  it "delegates without a token and without WSL_INTEROP" do
    allow(runner).to receive(:run).and_return(result(0))
    backend.execute(OpAgent::CommandPolicy.build("vault list", []), context: context)
    expect(runner).to have_received(:run) do |argv, env:, **|
      expect(argv).to eq(["/mnt/c/op.exe", "vault", "list"])
      expect(env.keys).not_to include("WSL_INTEROP", "OP_SESSION_x")
    end
  end

  context "with an account in the configuration" do
    let(:config) do
      OpAgent::Config.new({ "backend" => "windows", "executable" => "/mnt/c/op.exe", "account" => "work" })
    end

    it "names it to the official CLI" do
      allow(runner).to receive(:run).and_return(result(0))
      backend.execute(OpAgent::CommandPolicy.build("vault list", []), context: context)
      expect(runner).to have_received(:run).with(["/mnt/c/op.exe", "vault", "list", "--account", "work"], any_args)
    end
  end

  it "reports authorization as external" do
    expect(backend.status).to eq("authorization" => "external")
  end

  it "unlocks through a read operation and fails when the app refuses" do
    allow(runner).to receive(:run).and_return(result(0), result(1))
    expect(backend.unlock(context: context, force: true)).to be_nil
    expect { backend.unlock(context: context, force: true) }.to raise_error(OpAgent::AgentError, /did not authorize/)
  end

  it "has nothing to revoke on lock" do
    expect(backend.lock).to eq([])
  end
end
