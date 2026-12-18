# frozen_string_literal: true

RSpec.describe OpAgent::LockMarker do
  let(:dir) { Dir.mktmpdir }
  let(:marker) { described_class.new(dir) }

  after { FileUtils.rm_rf(dir) }

  it "is unlocked when the file does not exist" do
    expect(marker.state).to eq(:unlocked)
  end

  it "creates an empty private file and removes it" do
    marker.create!
    stat = File.lstat(marker.path)
    expect([marker.state, stat.size, stat.mode & 0o777]).to eq([:locked, 0, 0o600])
    marker.remove!
    expect(marker.state).to eq(:unlocked)
  end

  it "accepts an existing valid marker when creating" do
    marker.create!
    expect { marker.create! }.not_to raise_error
  end

  it "treats a symbolic link as invalid" do
    File.symlink("/etc/hostname", marker.path)
    expect { marker.state }.to raise_error(OpAgent::InsecurePathError, /symbolic link/)
  end

  it "treats a directory as invalid" do
    Dir.mkdir(marker.path)
    expect { marker.state }.to raise_error(OpAgent::InsecurePathError, /regular file/)
  end

  it "treats a file readable by others as invalid" do
    File.write(marker.path, "")
    File.chmod(0o644, marker.path)
    expect { marker.state }.to raise_error(OpAgent::InsecurePathError, /other users/)
  end

  it "treats a non-empty file as invalid" do
    File.open(marker.path, "w", 0o600) { |f| f.write("x") }
    expect { marker.state }.to raise_error(OpAgent::InsecurePathError, /not empty/)
  end

  it "does not follow a symbolic link when creating" do
    target = File.join(dir, "target")
    File.symlink(target, marker.path)
    expect { marker.create! }.to raise_error(OpAgent::InsecurePathError)
    expect(File.exist?(target)).to be(false)
  end
end
