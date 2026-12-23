# frozen_string_literal: true

RSpec.describe OpAgent::AccountResolver do
  let(:settings) { { "backend" => "windows", "executable" => "/mnt/c/op.exe", "account" => "work" } }
  let(:config) { OpAgent::Config.new(settings) }
  let(:runner) { instance_double(OpAgent::ProcessRunner) }
  let(:resolver) { described_class.new(config: config, runner: runner) }
  let(:work) { { "shorthand" => "work", "email" => "me@example.com", "account_uuid" => "WORK", "user_uuid" => "U1" } }
  let(:home) { { "shorthand" => "home", "email" => "me@example.org", "account_uuid" => "HOME", "user_uuid" => "U2" } }

  def accounts(*list)
    OpAgent::ProcessRunner::Result.new(exit_code: 0, termsig: nil, stdout: JSON.generate(list), stderr: "")
  end

  def error(name)
    resolver.resolve(name)
  rescue OpAgent::AgentError => e
    [e.code, e.message]
  end

  around do |example|
    ENV["WSL_INTEROP"] = "/run/WSL/1_interop"
    example.run
  ensure
    ENV.delete("WSL_INTEROP")
  end

  context "with one account at the top level" do
    it "takes the configured name and the default without asking the official CLI" do
      allow(runner).to receive(:run)
      expect(resolver.resolve("work").label).to eq("work")
      expect(resolver.resolve(nil)).to eq(config.default_account)
      expect(runner).not_to have_received(:run)
    end

    it "finds another name of the account and refuses other accounts" do
      allow(runner).to receive(:run).and_return(accounts(work, home))
      expect(resolver.resolve("me@example.com")).to eq(config.default_account)
      expect(error("home")).to match(["ACCOUNT_MISMATCH", /serves account work, not home/])
      expect(error("unknown")).to match(["ACCOUNT_MISMATCH", /serves account work, not unknown/])
      expect(runner).to have_received(:run).with(["/mnt/c/op.exe", "account", "list", "--format=json"],
                                                 hash_including(env: hash_excluding("WSL_INTEROP"), timeout: 30))
                                           .exactly(3).times
    end

    it "remembers a name that was found and asks again about one that was not" do
      allow(runner).to receive(:run).and_return(accounts(work, home))
      2.times { resolver.resolve("me@example.com") }
      2.times { error("home") }
      expect(runner).to have_received(:run).exactly(3).times
    end

    it "refuses a name that several accounts share" do
      allow(runner).to receive(:run).and_return(accounts(work, home.merge("email" => "me@example.com")))
      expect(error("me@example.com")).to match(["ACCOUNT_AMBIGUOUS", /names 2 accounts/])
    end
  end

  context "with the windows account given without an identifier" do
    let(:settings) { { "backend" => "windows", "executable" => "/mnt/c/op.exe" } }

    it "finds the only account set up, asking every time" do
      allow(runner).to receive(:run).and_return(accounts(work), accounts(work, home))
      expect(resolver.resolve("WORK")).to eq(config.default_account)
      expect(error("WORK")).to match(["ACCOUNT_MISMATCH", /not the only account set up/])
    end

    it "does not take its label for a name" do
      allow(runner).to receive(:run).and_return(accounts(work))
      expect(error("default")).to match(["ACCOUNT_MISMATCH", /default is not the only account/])
    end
  end

  context "with several accounts" do
    let(:settings) do
      { "backend" => "windows", "executable" => "/mnt/c/op.exe", "default_account" => "personal",
        "accounts" => [{ "label" => "personal", "account" => "home" }, { "label" => "job", "account" => "WORK" }] }
    end

    it "takes configured names and nil for the default without asking the official CLI" do
      allow(runner).to receive(:run)
      expect([resolver.resolve("WORK"), resolver.resolve("home"), resolver.resolve(nil)].map(&:label))
        .to eq(%w[job personal personal])
      expect(runner).not_to have_received(:run)
    end

    it "takes a label that names no other account, asking once" do
      allow(runner).to receive(:run).and_return(accounts(work, home.merge("email" => "personal")))
      2.times { expect([resolver.resolve("job"), resolver.resolve("personal")].map(&:label)).to eq(%w[job personal]) }
      expect(runner).to have_received(:run).twice
    end

    it "refuses a label that names another account set up" do
      club = { "shorthand" => "job", "email" => "j@example.net" }
      allow(runner).to receive(:run).and_return(accounts(work, home, club))
      expect(error("job")).to match(["ACCOUNT_AMBIGUOUS", /label job also names another account/])
    end

    it "takes a sign-in address with or without its scheme, however the CLI lists it" do
      listed = [work.merge("url" => "https://job.example.com"), home.merge("url" => "home.example.com")]
      allow(runner).to receive(:run).and_return(accounts(*listed))
      %w[job.example.com https://job.example.com].each { |name| expect(resolver.resolve(name).label).to eq("job") }
      expect(resolver.resolve("https://home.example.com").label).to eq("personal")
    end

    it "finds the account another name identifies" do
      allow(runner).to receive(:run).and_return(accounts(work, home))
      expect(resolver.resolve("me@example.com").label).to eq("job")
      expect(resolver.resolve("U2").label).to eq("personal")
    end

    it "refuses an account set up but not configured" do
      club = { "shorthand" => "club", "email" => "c@example.net" }
      allow(runner).to receive(:run).and_return(accounts(work, home, club))
      expect(error("club")).to match(["ACCOUNT_MISMATCH", /club is not configured; the agent serves personal, job/])
    end

    it "refuses an account configured twice under different names" do
      settings["accounts"] << { "label" => "again", "account" => "me@example.org" }
      allow(runner).to receive(:run).and_return(accounts(work, home))
      expect(error("U2")).to match(["ACCOUNT_AMBIGUOUS", /configured more than once \(personal, again\)/])
    end
  end

  it "reports a run stopped by a lock as cancelled" do
    allow(runner).to receive(:run).and_raise(OpAgent::ProcessRunner::Aborted, "operation cancelled")
    expect(error("home").first).to eq("CANCELLED")
  end

  it "reports an unreadable account list as a backend error" do
    allow(runner).to receive(:run).and_return(
      OpAgent::ProcessRunner::Result.new(exit_code: 1, termsig: nil, stdout: "", stderr: "boom\n")
    )
    expect(error("home")).to eq(["BACKEND_ERROR", "`/mnt/c/op.exe account list` failed: boom"])
  end

  it "refuses an empty name" do
    expect(error("").first).to eq("INVALID_REQUEST")
  end
end
