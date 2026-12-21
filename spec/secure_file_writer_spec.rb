# frozen_string_literal: true

RSpec.describe OpAgent::SecureFileWriter do
  let(:dir) { Dir.mktmpdir }
  let(:path) { File.join(dir, "out.txt") }

  after { FileUtils.rm_rf(dir) }

  def leftovers
    Dir.children(dir).grep(/\.tmp\z/)
  end

  it "creates a new file with mode 0600 by default" do
    described_class.write(path, "secret")
    expect([File.read(path), File.stat(path).mode & 0o777]).to eq(["secret", 0o600])
  end

  it "applies --file-mode to a new file" do
    described_class.write(path, "x", mode: described_class.parse_mode("0640"))
    expect(File.stat(path).mode & 0o777).to eq(0o640)
  end

  it "refuses to overwrite without force" do
    File.write(path, "old")
    expect { described_class.write(path, "new") }.to raise_error(OpAgent::Error, /cannot prompt.*--force/)
    expect([File.read(path), leftovers]).to eq(["old", []])
  end

  it "asks before overwriting and follows the answer" do
    File.write(path, "old")
    asked = []
    expect { described_class.write(path, "new", confirm: ->(p) { (asked << p) && false }) }
      .to raise_error(OpAgent::SecureFileWriter::Declined)
    expect(File.read(path)).to eq("old")
    described_class.write(path, "new", confirm: ->(_) { true })
    expect([File.read(path), asked]).to eq(["new", [path]])
  end

  it "refuses to overwrite when nobody can be asked" do
    File.write(path, "old")
    expect { described_class.write(path, "new", confirm: ->(_) {}) }.to raise_error(OpAgent::Error, /cannot prompt/)
  end

  it "replaces an existing file with force and keeps its mode" do
    File.write(path, "old")
    File.chmod(0o640, path)
    described_class.write(path, "new", force: true)
    expect([File.read(path), File.stat(path).mode & 0o777]).to eq(["new", 0o640])
  end

  it "never writes through a symbolic link" do
    target = File.join(dir, "target")
    File.write(target, "keep")
    File.symlink(target, path)
    expect { described_class.write(path, "new", force: true) }.to raise_error(OpAgent::UsageError, /regular file/)
    expect(File.read(target)).to eq("keep")
  end

  it "leaves nothing behind when the directory does not exist" do
    expect { described_class.write(File.join(dir, "missing", "x"), "s") }.to raise_error(OpAgent::UsageError)
    expect(leftovers).to be_empty
  end

  it "rejects invalid modes" do
    expect { described_class.parse_mode("rw") }.to raise_error(OpAgent::UsageError)
  end
end
