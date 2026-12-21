# frozen_string_literal: true

require "pty"

RSpec.describe OpAgent::TerminalPrompt do
  def ask(input)
    PTY.open do |primary, secondary|
      primary.write(input)
      described_class.confirm("Overwrite it?", tty_path: secondary.path)
    end
  end

  it "accepts y and yes" do
    expect(ask("y\n")).to be(true)
    expect(ask("Yes\n")).to be(true)
  end

  it "treats anything else as no" do
    expect(ask("\n")).to be(false)
    expect(ask("n\n")).to be(false)
  end

  it "returns nil without a terminal" do
    expect(described_class.confirm("Overwrite it?", tty_path: "/nonexistent/tty")).to be_nil
  end
end
