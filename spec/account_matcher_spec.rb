# frozen_string_literal: true

RSpec.describe OpAgent::AccountMatcher do
  let(:config) do
    OpAgent::Config.new({ "backend" => "windows", "executable" => "/mnt/c/op.exe", "account" => "work" })
  end
  let(:backend) { instance_double(OpAgent::Backends::Windows) }
  let(:matcher) { described_class.new(config: config, backend: backend) }

  it "remembers a name that matched and asks again about one that did not" do
    allow(backend).to receive(:serves_account?).and_return(true)
    allow(backend).to receive(:serves_account?).with("home").and_return(false)
    2.times { matcher.verify!("me@example.com") }
    2.times do
      expect { matcher.verify!("home") }.to raise_error(OpAgent::AgentError) { |e|
        expect([e.code, e.message]).to match(["ACCOUNT_MISMATCH", /serves account work, not home/])
      }
    end
    expect(backend).to have_received(:serves_account?).with("me@example.com").once
    expect(backend).to have_received(:serves_account?).with("home").twice
  end

  context "without an account in the configuration" do
    let(:config) { OpAgent::Config.new({ "backend" => "windows", "executable" => "/mnt/c/op.exe" }) }

    it "asks every time, as another account may be added" do
      allow(backend).to receive(:serves_account?).and_return(true, false)
      matcher.verify!("work")
      expect { matcher.verify!("work") }.to raise_error(OpAgent::AgentError) { |e|
        expect(e.code).to eq("ACCOUNT_MISMATCH")
      }
    end
  end

  it "reports a run stopped by a lock as cancelled" do
    allow(backend).to receive(:serves_account?).and_raise(OpAgent::ProcessRunner::Aborted, "operation cancelled")
    expect { matcher.verify!("home") }.to raise_error(OpAgent::AgentError) { |e| expect(e.code).to eq("CANCELLED") }
  end

  it "reports an unreadable account list as a backend error" do
    allow(backend).to receive(:serves_account?).and_raise(OpAgent::ConfigError, "`op account list` failed: boom")
    expect { matcher.verify!("home") }.to raise_error(OpAgent::AgentError) { |e|
      expect([e.code, e.message]).to eq(["BACKEND_ERROR", "`op account list` failed: boom"])
    }
  end

  it "refuses an empty name" do
    expect { matcher.verify!("") }.to raise_error(OpAgent::AgentError) { |e| expect(e.code).to eq("INVALID_REQUEST") }
  end
end
