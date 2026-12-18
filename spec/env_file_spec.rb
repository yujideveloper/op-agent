# frozen_string_literal: true

RSpec.describe OpAgent::EnvFile do
  def parse(text)
    described_class.parse(text, "test.env")
  end

  it "parses keys, comments, blank lines and quotes" do
    text = <<~ENV
      # comment

      PLAIN=value
      EMPTY=
      SINGLE='with spaces $HOME'
      DOUBLE="with spaces"
      REF=op://vault/item/field
      URL=https://example.com/a?b=c
    ENV
    expect(parse(text)).to eq([
                                %w[PLAIN value], ["EMPTY", ""], ["SINGLE", "with spaces $HOME"],
                                ["DOUBLE", "with spaces"], %w[REF op://vault/item/field],
                                %w[URL https://example.com/a?b=c]
                              ])
  end

  it "keeps the order so later entries can win" do
    expect(parse("A=1\nA=2\n")).to eq([%w[A 1], %w[A 2]])
  end

  it "accepts CRLF line endings" do
    expect(parse("A=1\r\nB=2\r\n")).to eq([%w[A 1], %w[B 2]])
  end

  {
    "expansion" => "A=$HOME",
    "expansion in double quotes" => 'A="${HOME}"',
    "command substitution" => "A=`id`",
    "escapes" => 'A="line\\n"',
    "unquoted spaces" => "A=two words",
    "inline comments" => "A=value # comment",
    "multi-line values" => "A=\"first\nsecond\"",
    "trailing text after quotes" => "A='x' y",
    "export" => "export A=1",
    "invalid names" => "1A=x",
    "lines without =" => "JUSTKEY"
  }.each do |description, text|
    it "rejects #{description}" do
      expect { parse(text) }.to raise_error(OpAgent::UsageError, /test\.env:\d/)
    end
  end

  it "rejects NUL bytes" do
    expect { parse("A=\0") }.to raise_error(OpAgent::UsageError, /NUL/)
  end
end
