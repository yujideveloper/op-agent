# frozen_string_literal: true

RSpec.describe OpAgent::SecureFS do
  let(:dir) { Dir.mktmpdir }

  after { FileUtils.rm_rf(dir) }

  it "creates a private directory and its parents" do
    path = File.join(dir, "a", "b", "run")
    described_class.ensure_private_dir(path)
    expect(File.stat(path).mode & 0o777).to eq(0o700)
  end

  it "rejects a directory accessible by others" do
    path = File.join(dir, "run")
    Dir.mkdir(path, 0o755)
    File.chmod(0o755, path)
    expect { described_class.ensure_private_dir(path) }.to raise_error(OpAgent::InsecurePathError, /other users/)
  end

  it "rejects a symbolic link in place of the directory" do
    target = File.join(dir, "target")
    Dir.mkdir(target, 0o700)
    File.symlink(target, File.join(dir, "run"))
    expect { described_class.ensure_private_dir(File.join(dir, "run")) }
      .to raise_error(OpAgent::InsecurePathError, /symbolic link/)
  end

  it "rejects a parent writable by others without the sticky bit" do
    parent = File.join(dir, "shared")
    Dir.mkdir(parent)
    File.chmod(0o777, parent)
    expect { described_class.ensure_private_dir(File.join(parent, "run")) }
      .to raise_error(OpAgent::InsecurePathError, /writable by other users/)
  end

  it "does not fall back to a shared directory" do
    expect { described_class.ensure_private_dir("/proc/op-agent-test/run") }.to raise_error(StandardError)
  end
end
