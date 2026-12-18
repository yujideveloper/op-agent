# frozen_string_literal: true

require "op_agent/verification/redactor"

RSpec.describe OpAgent::Verification::Redactor do
  let(:redactor) { described_class.new(["myaccount", nil, ""]) }

  it "replaces literal values and identifying patterns" do
    text = "[ERROR] 2026/01/01 00:00:00 account myaccount (someone@example.com, team.1password.com) " \
           "user abcdefghijklmnopqrstuvwxyz item 123e4567-e89b-12d3-a456-426614174000 " \
           "\"op://vault/item/field\" not found\n"
    expect(redactor.redact(text)).to eq(
      "[ERROR] 2026/01/01 00:00:00 account <redacted> (<email>, <sign-in-address>) " \
      "user <id> item <uuid> \"<reference>\" not found\n"
    )
  end

  it "keeps timestamps and ordinary words" do
    text = "[ERROR] 2026/01/01 00:00:00 You are not currently signed in.\n"
    expect(redactor.redact(text)).to eq(text)
  end

  it "replaces longer literals first" do
    expect(described_class.new(%w[acct acct-long]).redact("acct-long acct")).to eq("<redacted> <redacted>")
  end

  it "tolerates invalid UTF-8" do
    expect(described_class.new([]).redact("a\xffb".b)).to eq("a?b")
  end
end
