# frozen_string_literal: true

RSpec.describe OpAgent::Backends::Linux do
  let(:config) do
    OpAgent::Config.new({ "backend" => "linux", "executable" => "/opt/op", "account" => "acct",
                          "session_env" => "OP_SESSION_acct" })
  end
  let(:runner) { instance_double(OpAgent::ProcessRunner) }
  let(:rule) do
    OpAgent::AuthErrorClassifier::Rule.new(cli_version: "9.9.9", exit_code: 1, stderr: /\Aexpired\n\z/,
                                           kind: :session_expired)
  end
  let(:backend) do
    described_class.new(config: config, account: config.default_account, runner: runner,
                        classifier: OpAgent::AuthErrorClassifier.new([rule]))
  end
  let(:context) do
    instance_double(OpAgent::AuthContext, interactive?: true, cancelled: -> { false })
  end
  let(:read) { OpAgent::CommandPolicy.build("read", ["op://v/i/f"]) }

  def result(code, stdout: "", stderr: "")
    OpAgent::ProcessRunner::Result.new(exit_code: code, termsig: nil, stdout: stdout, stderr: stderr)
  end

  before do
    allow(runner).to receive(:run) do |argv, **|
      argv[1] == "--version" ? result(0, stdout: "9.9.9\n") : result(0, stdout: "value\n")
    end
  end

  it "requests a token once and reuses it" do
    allow(context).to receive(:request_token).and_return("token-1").once
    2.times { backend.execute(read, context: context) }
    expect(runner).to have_received(:run).with(
      ["/opt/op", "read", "op://v/i/f", "--account", "acct"],
      hash_including(env: hash_including("OP_SESSION_acct" => "token-1"))
    ).twice
  end

  it "never puts the token in argv or in unrelated variables" do
    allow(context).to receive(:request_token).and_return("token-1")
    backend.execute(read, context: context)
    expect(runner).to have_received(:run) do |argv, env:, **|
      expect(argv.join(" ")).not_to include("token-1")
      expect(env.select { |_, v| v == "token-1" }.keys).to eq(["OP_SESSION_acct"])
      expect(env.keys).not_to include("OP_SESSION")
    end
  end

  it "re-authenticates once after an identified expiry" do
    allow(context).to receive(:request_token).and_return("old", "new")
    calls = 0
    allow(runner).to receive(:run) do |argv, **|
      next result(0, stdout: "9.9.9\n") if argv[1] == "--version"

      calls += 1
      calls == 2 ? result(1, stderr: "expired\n") : result(0, stdout: "value\n")
    end
    backend.execute(read, context: context)
    execution = backend.execute(read, context: context)
    expect([execution.result.stdout, calls]).to eq(["value\n", 3])
    expect(context).to have_received(:request_token).twice
  end

  it "asks for an explicit unlock after an expiry without a terminal" do
    allow(context).to receive_messages(request_token: "old", interactive?: false)
    backend.ensure_authorized(context: context)
    allow(runner).to receive(:run) do |argv, **|
      argv[1] == "--version" ? result(0, stdout: "9.9.9\n") : result(1, stderr: "expired\n")
    end
    expect { backend.execute(read, context: context) }
      .to raise_error(OpAgent::AgentError, /op-agent unlock/)
    expect(backend).not_to be_authorized
  end

  it "keeps the token and returns the original error when the failure is not identified" do
    allow(context).to receive(:request_token).and_return("token")
    backend.ensure_authorized(context: context)
    allow(runner).to receive(:run) do |argv, **|
      argv[1] == "--version" ? result(0, stdout: "9.9.9\n") : result(1, stderr: "not found\n")
    end
    execution = backend.execute(read, context: context)
    expect([execution.result.stderr, execution.auth_hint, backend.authorized?])
      .to eq(["not found\n", "if this is an authentication error, run `op-agent unlock` to sign in again", true])
  end

  it "warns instead of raising when signout cannot run" do
    allow(context).to receive(:request_token).and_return("token")
    backend.ensure_authorized(context: context)
    allow(runner).to receive(:run).and_raise(OpAgent::ProcessRunner::TimedOut, "timed out after 10s")
    expect(backend.lock)
      .to contain_exactly("official signout failed (timed out after 10s); the session expires on its own")
  end

  it "signs out and discards the token on lock, even if signout fails" do
    allow(context).to receive(:request_token).and_return("token")
    backend.ensure_authorized(context: context)
    allow(runner).to receive(:run).and_return(result(1))
    expect(backend.lock).to contain_exactly(/signout failed/)
    expect(runner).to have_received(:run).with(["/opt/op", "signout", "--account", "acct"],
                                               hash_including(env: hash_including("OP_SESSION_acct" => "token")))
    expect(backend).not_to be_authorized
  end

  it "discards the old token on a forced unlock" do
    allow(context).to receive(:request_token).and_return("old", "new")
    backend.ensure_authorized(context: context)
    backend.unlock(context: context, force: true)
    backend.execute(read, context: context)
    expect(runner).to have_received(:run).with(anything,
                                               hash_including(env: hash_including("OP_SESSION_acct" => "new")))
  end

  it "keeps a working session on a plain unlock" do
    allow(context).to receive(:request_token).and_return("token")
    backend.ensure_authorized(context: context)
    backend.unlock(context: context, force: false)
    expect(context).to have_received(:request_token).once
  end
end
