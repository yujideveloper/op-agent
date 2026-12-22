# frozen_string_literal: true

RSpec.describe OpAgent::AccountSession do
  let(:dir) { Dir.mktmpdir }
  let(:config) do
    OpAgent::Config.new({ "backend" => "windows", "executable" => "/bin/true", "runtime_dir" => dir,
                          "request_timeout" => 1 })
  end
  let(:runner) { OpAgent::ProcessRunner.new(max_output: 1024) }
  let(:session) do
    described_class.new(config: config, backend: OpAgent::Backends::Windows.new(config: config, runner: runner),
                        runner: runner, marker: OpAgent::LockMarker.new(dir), logger: OpAgent::Log.new(StringIO.new))
  end

  after { FileUtils.rm_rf(dir) }

  it "starts locked when the marker exists" do
    OpAgent::LockMarker.new(dir).create!
    session.restore_lock_state
    expect(session).to be_locked
  end
end
