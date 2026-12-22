# frozen_string_literal: true

RSpec.describe OpAgent::AccountSession do
  let(:dir) { Dir.mktmpdir }
  let(:config) do
    OpAgent::Config.new({ "backend" => "windows", "executable" => "/bin/true", "runtime_dir" => dir,
                          "request_timeout" => 1, "default_account" => "personal",
                          "accounts" => [{ "label" => "personal", "account" => "home" },
                                         { "label" => "job", "account" => "work" }] })
  end
  let(:registry) do
    OpAgent::AccountRegistry.build(config: config, logger: OpAgent::Log.new(StringIO.new))
  end
  let(:personal) { registry.each.find { |s| s.account.label == "personal" } }
  let(:job) { registry.each.find { |s| s.account.label == "job" } }
  let(:vault_list) { OpAgent::CommandPolicy.build("vault list", []) }

  after { FileUtils.rm_rf(dir) }

  def run(session)
    build_context = ->(cancelled) { instance_double(OpAgent::AuthContext, cancelled: cancelled) }
    session.execute([vault_list], auth: true, build_context: build_context) { |executions| executions.first.result }
  rescue OpAgent::AgentError => e
    e.code
  end

  it "is locked apart from the other accounts" do
    personal.mark_locked
    personal.release
    expect([personal.status["state"], job.status["state"]]).to eq(%w[locked ready])
    expect(run(personal)).to eq("LOCKED")
    expect(run(job)).to be_success
  end

  it "discards the new credentials when the search for the IDs is cancelled" do
    backend = instance_double(OpAgent::Backends::Windows, unlock: nil, lock: [])
    locks = instance_double(OpAgent::AccountLocks)
    allow(locks).to receive(:identities).and_raise(OpAgent::AgentError.new("CANCELLED", "cancelled"))
    session = described_class.new(config: config, account: config.default_account, backend: backend,
                                  runner: OpAgent::ProcessRunner.new(max_output: 1024), locks: locks,
                                  logger: OpAgent::Log.new(StringIO.new))
    session.restore(locked: true)
    context = ->(cancelled) { instance_double(OpAgent::AuthContext, cancelled: cancelled) }
    expect { session.unlock(build_context: context) }.to raise_error(OpAgent::AgentError) { |e|
      expect(e.code).to eq("CANCELLED")
    }
    expect(session).to be_locked
    expect(backend).to have_received(:lock)
  end
end
