# frozen_string_literal: true

require "socket"

RSpec.describe OpAgent::Agent do
  let(:dir) { Dir.mktmpdir }
  let(:config) do
    OpAgent::Config.new({ "backend" => "windows", "executable" => "/bin/true", "runtime_dir" => dir,
                          "request_timeout" => 1 })
  end
  let(:runner) { OpAgent::ProcessRunner.new(max_output: 1024) }
  let(:log) { StringIO.new }
  let(:agent) do
    logger = OpAgent::Log.new(log)
    session = OpAgent::AccountSession.new(config: config,
                                          backend: OpAgent::Backends::Windows.new(config: config, runner: runner),
                                          runner: runner, marker: OpAgent::LockMarker.new(dir), logger: logger)
    described_class.new(config: config, session: session, logger: logger)
  end
  let(:pair) { UNIXSocket.pair }

  after do
    pair.each { |s| s.close unless s.closed? }
    FileUtils.rm_rf(dir)
  end

  it "closes connections from another uid without answering" do
    server_side, client_side = pair
    allow(server_side).to receive(:getpeereid).and_return([Process.uid + 1, 0])
    OpAgent::Protocol.write(client_side, { "type" => "status", "id" => "a" }, max_size: 1024, timeout: 1)
    agent.send(:handle_connection, server_side)
    # The unread request makes the close a reset; either way no frame arrives.
    response = begin
      OpAgent::Protocol.read(client_side, max_size: 1024, timeout: 1)
    rescue OpAgent::ProtocolError
      nil
    end
    expect(response).to be_nil
    expect(log.string).to include("rejected connection from uid")
  end

  it "answers status for the same uid" do
    server_side, client_side = pair
    OpAgent::Protocol.write(client_side, { "type" => "status", "id" => "a" }, max_size: 1024, timeout: 1)
    agent.send(:handle_connection, server_side)
    response = OpAgent::Protocol.read(client_side, max_size: 1024, timeout: 1)
    expect(response).to include("type" => "status_result", "state" => "ready", "authorization" => "external")
  end
end
