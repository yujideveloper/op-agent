# frozen_string_literal: true

require "pty"

RSpec.describe OpAgent::TerminalPrompt do
  def ask(input)
    PTY.open do |primary, secondary|
      primary.write(input)
      described_class.confirm("Overwrite it?", tty_path: secondary.path)
    end
  end

  it "takes an empty answer, y and yes as yes" do
    expect([ask("\n"), ask("y\n"), ask("Yes\n")]).to eq([true, true, true])
  end

  it "takes anything else as no" do
    expect([ask("n\n"), ask("x\n")]).to eq([false, false])
  end

  it "returns nil without a terminal" do
    expect(described_class.confirm("Overwrite it?", tty_path: "/nonexistent/tty")).to be_nil
  end
end
