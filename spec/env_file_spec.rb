# frozen_string_literal: true

# The expected values were taken from the official CLI 2.43 reading the
# same text with `op run --env-file`.
RSpec.describe OpAgent::EnvFile do
  def parse(text, env: { "FOO" => "proc" })
    described_class.parse(text, "test.env", env: env)
  end

  def value(text, key = "A")
    parse(text).reverse.find { |k, _| k == key }&.last
  end

  it "parses keys, comments, blank lines, export and spacing" do
    text = <<~ENV
      # comment

      PLAIN=value
      EMPTY=
        INDENTED = spaced value
      export EXPORTED=yes
      export
      REF=op://vault/item/field
      URL=https://example.com/a?b=c
    ENV
    expect(parse(text)).to eq([
                                %w[PLAIN value], ["EMPTY", ""], ["INDENTED", "spaced value"], %w[EXPORTED yes],
                                %w[REF op://vault/item/field], %w[URL https://example.com/a?b=c]
                              ])
  end

  it "keeps the order so later entries can win" do
    expect(parse("A=1\nA=2\n")).to eq([%w[A 1], %w[A 2]])
  end

  it "accepts CRLF line endings" do
    expect(parse("A=1\r\nB=2\r\n")).to eq([%w[A 1], %w[B 2]])
  end

  {
    # Values, comments and quoting
    "A='single' # pragma: allowlist secret" => "single",
    "A=plain # trailing" => "plain",
    "A=a#b" => "a",
    "A='x'#c" => "x",
    "A=a b c" => "a b c",
    "A=a'b" => "a'b",
    "A=`echo hi`" => "`echo hi`",
    "A=\"line1\nline2\" # c" => "line1\nline2",
    "A='l1\nl2'" => "l1\nl2",
    # Escapes
    'A="a\\nb\\tc\\"d\\\\e\\$f\\#g"' => "a\nb\\tc\"d\\e$f\\#g",
    "A='a\\nb\\'c\\\\d\\$e'" => "a\\nb'c\\d\\$e",
    "A=a\\nb\\\\c\\$d\\#e" => "a\\nb\\c$d#e",
    # Expansion
    "V=hash\nA=x${V}y$V" => "xhashyhash",
    "V=hash\nA=\"x${V}y\"" => "xhashy",
    "V=hash\nA='x${V}y'" => "x${V}y",
    "A=$FOO" => "proc",
    "FOO=file\nA=$FOO" => "file",
    "A=$FOO\nFOO=file" => "proc",
    "A=${LATER}z\nLATER=x" => "z",
    "A=${UNDEF:-http://x:8080}" => "http://x:8080",
    "EMPTYV=\nA=${EMPTYV:-def}" => "",
    "A=x${UNDEF:-$FOO}y" => "xprocy",
    "A=${UNDEF:-a#b}" => "a#b",
    'A="${UNDEF:-a\\"b}"' => 'a"b',
    "A=a$$b" => "a$",
    "A=$" => "$",
    "A=${}" => ""
  }.each do |text, expected|
    it "reads #{text.inspect} as #{expected.inspect}" do
      expect(value(text)).to eq(expected)
    end
  end

  {
    "unsupported expansion" => "A=${UNDEF-def}",
    "other operators" => "A=${UNDEF:+alt}",
    "whitespace in a default" => 'A="${UNDEF:-a b}"',
    "an unterminated brace" => "A=${FOO",
    "trailing text after quotes" => "A='x' y",
    "unterminated quotes" => "A=\"x\nB=1",
    "invalid names" => "key.dot=1",
    "export as a name" => "export=1",
    "lines without =" => "JUSTKEY"
  }.each do |description, text|
    it "rejects #{description}" do
      expect { parse(text) }.to raise_error(OpAgent::UsageError, /test\.env:\d/)
    end
  end

  it "reports the line where an unterminated quote starts" do
    expect { parse("A=1\nB=\"x\n\n") }.to raise_error(OpAgent::UsageError, /test\.env:2: missing closing "/)
  end

  it "rejects NUL bytes" do
    expect { parse("A=\0") }.to raise_error(OpAgent::UsageError, /NUL/)
  end
end
