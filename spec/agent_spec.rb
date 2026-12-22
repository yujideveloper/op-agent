# frozen_string_literal: true

require "socket"

RSpec.describe OpAgent::Agent do
  let(:dir) { Dir.mktmpdir }
  let(:config) do
    OpAgent::Config.new({ "backend" => "windows", "executable" => "/bin/true", "runtime_dir" => dir,
                          "request_timeout" => 1 })
  end
  let(:log) { StringIO.new }
  let(:agent) do
    logger = OpAgent::Log.new(log)
    registry = OpAgent::AccountRegistry.build(config: config, marker: OpAgent::LockMarker.new(dir), logger: logger)
    described_class.new(config: config, registry: registry, logger: logger)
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

  context "with several accounts" do
    let(:config) do
      OpAgent::Config.new({ "backend" => "windows", "executable" => "/bin/true", "runtime_dir" => dir,
                            "request_timeout" => 1, "default_account" => "personal",
                            "accounts" => [{ "label" => "personal", "account" => "home" },
                                           { "label" => "job", "account" => "work" }] })
    end

    def call(request)
      server_side, client_side = UNIXSocket.pair
      OpAgent::Protocol.write(client_side, request.merge("id" => "a"), max_size: 1024, timeout: 1)
      agent.send(:handle_connection, server_side)
      OpAgent::Protocol.read(client_side, max_size: 1024 * 1024, timeout: 1)
    ensure
      client_side&.close
    end

    it "takes --account only for the default account" do
      expect(call({ "type" => "check_account", "account" => "home" })).to include("type" => "ok")
      expect(call({ "type" => "check_account", "account" => "work" }))
        .to include("code" => "ACCOUNT_MISMATCH",
                    "message" => /configured as job, but only the default account personal/)
    end

    it "locks every account" do
      expect(call({ "type" => "lock" })).to include("type" => "ok")
      expect(agent.instance_variable_get(:@registry).each.map(&:locked?)).to eq([true, true])
    end
  end
end
