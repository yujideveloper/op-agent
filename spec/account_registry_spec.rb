# frozen_string_literal: true

RSpec.describe OpAgent::AccountRegistry do
  let(:dir) { Dir.mktmpdir }
  let(:runtime_dir) { File.join(dir, "run").tap { |path| Dir.mkdir(path, 0o700) } }
  let(:executable) do
    File.join(dir, "op").tap do |path|
      File.write(path, "#!/bin/sh\n[ \"$1\" = account ] && cat #{File.join(dir, "accounts.json")}\nexit 0\n")
      File.chmod(0o755, path)
    end
  end
  let(:config) do
    OpAgent::Config.new({ "backend" => "windows", "executable" => executable, "runtime_dir" => runtime_dir,
                          "request_timeout" => 1, "default_account" => "personal",
                          "accounts" => [{ "label" => "personal", "account" => "home" },
                                         { "label" => "job", "account" => "work" }] })
  end
  let(:log) { StringIO.new }
  let(:registry) { described_class.build(config: config, logger: OpAgent::Log.new(log)) }
  let(:store) { OpAgent::LockStore.new(runtime_dir) }
  let(:context) { ->(cancelled) { instance_double(OpAgent::AuthContext, cancelled: cancelled) } }

  before do
    accounts = [{ "shorthand" => "home", "user_uuid" => "HOMEUSER" },
                { "shorthand" => "work", "user_uuid" => "WORKUSER" }]
    File.write(File.join(dir, "accounts.json"), JSON.generate(accounts))
  end

  after { FileUtils.rm_rf(dir) }

  def session(label) = registry.each.find { |s| s.account.label == label }

  def locked = registry.each.to_h { |s| [s.account.label, s.locked?] }

  def unlock(label)
    session(label).unlock(build_context: context)
  rescue OpAgent::AgentError => e
    e.code
  end

  it "starts with the accounts locked by ID" do
    store.add(["WORKUSER"])
    registry.restore
    expect(locked).to eq("personal" => false, "job" => true)
  end

  it "does not ask the official CLI when nothing is locked" do
    File.write(File.join(dir, "accounts.json"), "broken")
    registry.restore
    expect([locked, log.string]).to eq([{ "personal" => false, "job" => false }, ""])
  end

  it "starts with every account locked when they cannot be identified" do
    store.add(["WORKUSER"])
    File.write(File.join(dir, "accounts.json"), "[]")
    registry.restore
    expect(locked).to eq("personal" => true, "job" => true)
    expect(log.string).to include("every account starts locked")
  end

  it "refuses everything when the store cannot be trusted" do
    File.write(store.path, "{}", perm: 0o600)
    registry.restore
    expect([unlock("personal"), session("job").status["state"]]).to eq(%w[LOCK_MARKER_INVALID invalid_lock_marker])
  end

  it "locks one account and keeps the other's lock when unlocking" do
    registry.lock([session("personal")])
    registry.lock([session("job")])
    expect([locked, store.read.ids.sort]).to eq([{ "personal" => true, "job" => true }, %w[HOMEUSER WORKUSER]])
    unlock("personal")
    expect([locked, store.read.ids]).to eq([{ "personal" => false, "job" => true }, %w[WORKUSER]])
  end

  it "locks every account at once" do
    expect(registry.lock).to eq([])
    expect([locked, store.read.ids.sort]).to eq([{ "personal" => true, "job" => true }, %w[HOMEUSER WORKUSER]])
  end

  it "moves the marker into the store when an account is unlocked" do
    store.lock_all
    registry.restore
    expect(locked).to eq("personal" => true, "job" => true)
    unlock("job")
    expect([locked, store.read]).to eq([{ "personal" => true, "job" => false },
                                        OpAgent::LockStore::State.new(ids: ["HOMEUSER"], all: false)])
  end

  context "when the accounts cannot be identified" do
    before { File.write(File.join(dir, "accounts.json"), "[]") }

    it "locks every account with the marker and does not unlock without them" do
      expect(registry.lock([session("job")])).to contain_exactly(/saved for every account/)
      expect(store.read.all).to be(true)
      expect(unlock("job")).to eq("PERSIST_FAILED")
      expect([session("job").locked?, store.read.all]).to eq([true, true])
    end
  end

  context "when the search for the IDs hangs during an unlock" do
    # The first `op account list` hangs, later ones answer.
    def hanging = File.join(dir, "hanging")

    before do
      File.write(executable, "#!/bin/sh\n[ \"$1\" = account ] || exit 0\nmkdir #{hanging} 2>/dev/null && sleep 30\n" \
                             "cat #{File.join(dir, "accounts.json")}\n")
    end

    it "is stopped by a lock of its account but not of another" do
      session("job").mark_locked
      session("job").release
      unlocking = Thread.new { unlock("job") }
      sleep 0.01 until File.exist?(hanging)

      registry.lock([session("personal")])
      expect(unlocking).to be_alive
      registry.lock([session("job")])
      expect(unlocking.join(5)&.value).to eq("CANCELLED")
      expect([locked, store.read.ids.sort]).to eq([{ "personal" => true, "job" => true }, %w[HOMEUSER WORKUSER]])
    end
  end

  it "refuses an unlock until a lock has released the backend" do
    session("job").mark_locked
    expect(unlock("job")).to eq("LOCK_IN_PROGRESS")
    session("job").release
    unlock("job")
    expect(session("job")).not_to be_locked
  end
end
