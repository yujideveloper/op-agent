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
    registry = OpAgent::AccountRegistry.build(config: config, logger: logger)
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
    OpAgent::Protocol.write(client_side, { "type" => "status", "scope" => "all", "id" => "a" },
                            max_size: 1024, timeout: 1)
    agent.send(:handle_connection, server_side)
    response = OpAgent::Protocol.read(client_side, max_size: 1024, timeout: 1)
    expect(response).to include("type" => "status_result")
    expect(response["accounts"]).to contain_exactly(include("state" => "ready", "authorization" => "external",
                                                            "default" => true))
  end

  it "stops for a client of the first protocol version, in that version" do
    server_side, client_side = pair
    OpAgent::Protocol.write(client_side, { "type" => "stop", "id" => "a" }, max_size: 1024, timeout: 1, version: 1)
    agent.send(:handle_connection, server_side)
    expect(OpAgent::Protocol.read(client_side, max_size: 1024, timeout: 1, version: 1)).to include("type" => "ok")
  end

  it "answers nothing else to a client of the first protocol version" do
    server_side, client_side = pair
    OpAgent::Protocol.write(client_side, { "type" => "lock", "id" => "a" }, max_size: 1024, timeout: 1, version: 1)
    agent.send(:handle_connection, server_side)
    expect(OpAgent::Protocol.read(client_side, max_size: 1024, timeout: 1)).to be_nil
    expect(log.string).to include("unsupported protocol version")
  end

  context "with several accounts" do
    let(:config) do
      OpAgent::Config.new({ "backend" => "windows", "executable" => "/bin/true", "runtime_dir" => dir,
                            "request_timeout" => 1, "default_account" => "personal",
                            "accounts" => [{ "label" => "personal", "account" => "home" },
                                           { "label" => "job", "account" => "work" }] })
    end
    let(:operation) { { "command" => "vault list", "args" => [] } }

    def call(request, version: OpAgent::Protocol::VERSION)
      server_side, client_side = UNIXSocket.pair
      OpAgent::Protocol.write(client_side, request.merge("id" => "a"), max_size: 1024, timeout: 1, version: version)
      agent.send(:handle_connection, server_side)
      OpAgent::Protocol.read(client_side, max_size: 1024 * 1024, timeout: 1, version: version)
    ensure
      client_side&.close
    end

    def locked = agent.instance_variable_get(:@registry).each.map(&:locked?)

    it "runs an operation only for an account it names" do
      expect(call({ "type" => "execute", "operation" => operation, "account" => "work" })).to include("exit_code" => 0)
      expect(call({ "type" => "execute", "operation" => operation, "account" => nil })).to include("exit_code" => 0)
      call({ "type" => "lock", "scope" => "account", "account" => "work" })
      expect(call({ "type" => "execute", "operation" => operation, "account" => "work" }))
        .to include("code" => "LOCKED", "message" => /account job is locked; run `op-agent unlock --account job`/)
      expect(call({ "type" => "execute", "operation" => operation, "account" => nil })).to include("exit_code" => 0)
    end

    it "locks every account, or the one in its scope" do
      expect(call({ "type" => "lock", "scope" => "account", "account" => nil }))
        .to include("type" => "ok", "accounts" => ["personal"])
      expect(locked).to eq([true, false])
      expect(call({ "type" => "lock", "scope" => "all" })).to include("accounts" => %w[personal job])
      expect(locked).to eq([true, true])
    end

    it "shows every account, or the one in its scope" do
      expect(call({ "type" => "status", "scope" => "all" })["accounts"].map { |a| a.values_at("label", "default") })
        .to eq([["personal", true], ["job", false]])
      expect(call({ "type" => "status", "scope" => "account", "account" => "work" })["accounts"])
        .to contain_exactly(include("label" => "job", "default" => false))
    end

    it "checks the account of a resolve without references" do
      expect(call({ "type" => "resolve", "references" => [], "account" => "work" })).to include("values_b64" => [])
      expect(call({ "type" => "resolve", "references" => [] })).to include("code" => "INVALID_REQUEST")
    end

    [
      { "type" => "execute", "operation" => { "command" => "vault list", "args" => [] } },
      { "type" => "execute", "operation" => { "command" => "vault list", "args" => [] }, "account" => "" },
      { "type" => "execute", "operation" => { "command" => "vault list", "args" => [] }, "account" => ["work"] },
      { "type" => "execute", "operation" => { "command" => "vault list", "args" => [] }, "account" => nil,
        "scope" => "all" },
      { "type" => "unlock" },
      { "type" => "unlock", "scope" => "all" },
      { "type" => "lock" },
      { "type" => "lock", "account" => "work" },
      { "type" => "lock", "scope" => "account" },
      { "type" => "lock", "scope" => "all", "account" => "work" },
      { "type" => "status", "scope" => "some" }
    ].each do |request|
      it "refuses #{request.except("operation")}" do
        expect(call(request)).to include("code" => "INVALID_REQUEST")
        expect(locked).to eq([false, false])
      end
    end

    it "refuses to stop one account" do
      expect(call({ "type" => "stop", "account" => "work" }, version: 1)).to include("code" => "INVALID_REQUEST")
    end
  end
end
