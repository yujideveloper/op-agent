# frozen_string_literal: true

RSpec.describe OpAgent::Backends::Windows do
  let(:config) { OpAgent::Config.new({ "backend" => "windows", "executable" => "/mnt/c/op.exe" }) }
  let(:runner) { instance_double(OpAgent::ProcessRunner) }
  let(:backend) { described_class.new(config: config, runner: runner) }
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

  describe "#serves_account?" do
    let(:work) { { "shorthand" => "work", "email" => "me@example.com", "account_uuid" => "WORK" } }
    let(:home) { { "shorthand" => "home", "email" => "me@example.org", "account_uuid" => "HOME" } }

    def accounts(*list)
      OpAgent::ProcessRunner::Result.new(exit_code: 0, termsig: nil, stdout: JSON.generate(list), stderr: "")
    end

    context "with an account in the configuration" do
      let(:config) do
        OpAgent::Config.new({ "backend" => "windows", "executable" => "/mnt/c/op.exe", "account" => "work" })
      end

      it "accepts the configured name without asking the official CLI" do
        allow(runner).to receive(:run)
        expect(backend.serves_account?("work")).to be(true)
        expect(runner).not_to have_received(:run)
      end

      it "accepts another name of the same account and refuses other accounts" do
        allow(runner).to receive(:run).and_return(accounts(work, home))
        expect(backend.serves_account?("me@example.com")).to be(true)
        expect(backend.serves_account?("home")).to be(false)
        expect(backend.serves_account?("unknown")).to be(false)
        expect(runner).to have_received(:run).with(["/mnt/c/op.exe", "account", "list", "--format=json"],
                                                   env: hash_excluding("WSL_INTEROP"), timeout: 30).exactly(3).times
      end
    end

    context "without an account in the configuration" do
      it "accepts the only account set up" do
        allow(runner).to receive(:run).and_return(accounts(work))
        expect(backend.serves_account?("WORK")).to be(true)
        expect(backend.serves_account?("home")).to be(false)
      end

      it "refuses every name when several accounts are set up" do
        allow(runner).to receive(:run).and_return(accounts(work, home))
        expect(backend.serves_account?("work")).to be(false)
      end
    end

    it "raises ConfigError when the list cannot be read" do
      allow(runner).to receive(:run).and_return(result(1))
      expect { backend.serves_account?("work") }.to raise_error(OpAgent::ConfigError, /account list` failed/)
    end
  end
end
