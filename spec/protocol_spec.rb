# frozen_string_literal: true

require "socket"

RSpec.describe OpAgent::Protocol do
  let(:max_size) { 1024 }
  let(:pair) { UNIXSocket.pair }
  let(:left) { pair[0] }
  let(:right) { pair[1] }

  after { pair.each(&:close) }

  def read_frame(timeout: 1)
    described_class.read(right, max_size: max_size, timeout: timeout)
  end

  it "round-trips a message" do
    described_class.write(left, { "type" => "status", "id" => "a1" }, max_size: max_size, timeout: 1)
    expect(read_frame).to eq("type" => "status", "id" => "a1", "version" => 2)
  end

  it "carries non-ASCII text in frames whose length has high bytes" do
    text = "\u30C6\u30B9\u30C8" * 100
    described_class.write(left, { "type" => "status", "id" => "a", "text" => text }, max_size: 4096, timeout: 1)
    expect(described_class.read(right, max_size: 4096, timeout: 1)["text"]).to eq(text)
  end

  it "reads several frames from one stream" do
    2.times { |i| described_class.write(left, { "type" => "status", "id" => "r#{i}" }, max_size: max_size, timeout: 1) }
    expect([read_frame["id"], read_frame["id"]]).to eq(%w[r0 r1])
  end

  it "carries arbitrary bytes as Base64" do
    bytes = (0..255).map(&:chr).join.b
    expect(described_class.decode_bytes(described_class.encode_bytes(bytes))).to eq(bytes)
  end

  it "rejects invalid Base64" do
    expect { described_class.decode_bytes("***") }.to raise_error(OpAgent::ProtocolError)
  end

  it "returns nil when the peer closes before a frame" do
    left.close
    expect(read_frame).to be_nil
  end

  it "rejects a frame larger than the limit without reading it" do
    left.write([max_size + 1].pack("N"))
    expect { read_frame }.to raise_error(OpAgent::ProtocolError, /exceeds/)
  end

  it "refuses to write a frame larger than the limit" do
    message = { "type" => "status", "id" => "a", "pad" => "x" * max_size }
    expect { described_class.write(left, message, max_size: max_size, timeout: 1) }
      .to raise_error(OpAgent::ProtocolError, /exceeds/)
  end

  it "rejects a connection closed in the middle of a frame" do
    left.write("#{[10].pack("N")}{}")
    left.close
    expect { read_frame }.to raise_error(OpAgent::ProtocolError, /middle/)
  end

  it "times out on a stalled peer" do
    left.write([10].pack("N"))
    expect { read_frame(timeout: 0.2) }.to raise_error(OpAgent::ProtocolError, /timed out/)
  end

  it "rejects malformed JSON" do
    left.write("#{[3].pack("N")}{x}")
    expect { read_frame }.to raise_error(OpAgent::ProtocolError, /malformed/)
  end

  [
    [{ "version" => 1, "type" => "status", "id" => "a" }, /version/],
    [{ "version" => 2, "type" => "stop", "id" => "a" }, /version/],
    [{ "version" => 2, "type" => "shell", "id" => "a" }, /type/],
    [{ "version" => 2, "type" => "status", "id" => "../x" }, /id/],
    [[1, 2], /object/]
  ].each do |payload, error|
    it "rejects #{payload.inspect}" do
      json = JSON.generate(payload)
      left.write([json.bytesize].pack("N") + json)
      expect { read_frame }.to raise_error(OpAgent::ProtocolError, error)
    end
  end

  it "keeps a descriptor sent after a frame intact" do
    reader, writer = IO.pipe
    described_class.write(left, { "type" => "auth_required", "id" => "a" }, max_size: max_size, timeout: 1)
    left.send_io(writer)
    expect(read_frame["type"]).to eq("auth_required")
    received = right.recv_io
    received.write("ok")
    received.close
    writer.close
    expect(reader.read).to eq("ok")
  end
end
