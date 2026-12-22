# frozen_string_literal: true

RSpec.describe OpAgent::LockStore do
  let(:dir) { Dir.mktmpdir }
  let(:store) { described_class.new(dir) }
  let(:state) { described_class::State }

  after { FileUtils.rm_rf(dir) }

  it "locks nothing while neither file exists" do
    expect(store.read).to eq(state.new(ids: [], all: false))
  end

  it "adds IDs to a private file in place, leaving no temporary file" do
    store.add(%w[B A])
    store.add(%w[A C])
    expect(store.read.ids).to eq(%w[A B C])
    expect(JSON.parse(File.read(store.path))).to eq("version" => 1, "locked_accounts" => %w[A B C])
    expect([File.lstat(store.path).mode & 0o777, Dir.children(dir)]).to eq([0o600, ["locks.json"]])
  end

  it "removes one ID and keeps the others" do
    store.add(%w[A B])
    store.remove("A", all_ids: %w[A B])
    expect(store.read).to eq(state.new(ids: %w[B], all: false))
  end

  it "writes the locked IDs back when the new file cannot be confirmed" do
    store.add(%w[A B])
    calls = 0
    allow(store).to receive(:verify!).and_wrap_original do |original, ids|
      calls += 1
      calls == 1 ? raise(OpAgent::InsecurePathError, "changed") : original.call(ids)
    end
    expect { store.remove("A", all_ids: []) }.to raise_error(OpAgent::InsecurePathError, "changed")
    expect(store.read.ids).to eq(%w[A B])
  end

  it "replaces the marker with the IDs of every other account" do
    store.add(%w[GONE])
    store.lock_all
    expect(store.read.locked?("ANY")).to be(true)
    store.remove("A", all_ids: %w[A B])
    expect([store.read, File.exist?(store.marker.path)]).to eq([state.new(ids: %w[B GONE], all: false), false])
  end

  it "removes the marker alone only while no ID is locked" do
    store.lock_all
    store.add(%w[A])
    expect(store.remove_marker).to be(false)
    store.remove("A", all_ids: [])
    store.lock_all
    expect([store.remove_marker, store.read]).to eq([true, state.new(ids: [], all: false)])
  end

  {
    "a symbolic link" => -> { File.symlink("/etc/hostname", store.path) },
    "a file others can read" => -> { File.write(store.path, '{"version":1,"locked_accounts":[]}', perm: 0o644) },
    "broken JSON" => -> { File.write(store.path, "{", perm: 0o600) },
    "another version" => -> { File.write(store.path, '{"version":2,"locked_accounts":[]}', perm: 0o600) },
    "an ID that is not one" => -> { File.write(store.path, '{"version":1,"locked_accounts":["a b"]}', perm: 0o600) },
    "a file too large" => -> { File.write(store.path, " " * (2 * 1024 * 1024), perm: 0o600) }
  }.each do |description, setup|
    it "refuses #{description}" do
      instance_exec(&setup)
      expect { store.read }.to raise_error(OpAgent::InsecurePathError)
      expect { store.add(%w[A]) }.to raise_error(OpAgent::InsecurePathError)
    end
  end
end
