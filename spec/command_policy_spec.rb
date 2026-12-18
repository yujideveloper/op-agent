# frozen_string_literal: true

RSpec.describe OpAgent::CommandPolicy do
  def build(name, args, stdin: nil)
    described_class.build(name, args, stdin: stdin)
  end

  it "builds argv for read" do
    expect(build("read", ["op://v/i/f", "-n"]).argv).to eq(["read", "--no-newline", "op://v/i/f"])
  end

  it "normalizes value flags into --flag=value" do
    operation = build("item get", ["example", "--vault", "-odd", "--format=json"])
    expect(operation.argv).to eq(["item", "get", "--vault=-odd", "--format=json", "example"])
  end

  it "marks the version operation as not needing authentication" do
    expect(build("version", [])).to have_attributes(argv: ["--version"], auth: false)
  end

  it "requires input for inject" do
    expect(build("inject", [], stdin: "x").stdin).to eq("x")
    expect { build("inject", []) }.to raise_error(OpAgent::AgentError, /requires input/)
  end

  {
    "unknown commands" => ["item delete", ["x"], "UNSUPPORTED"],
    "account switching" => ["read", ["op://v/i/f", "--account", "other"], "UNSUPPORTED"],
    "session tokens" => ["read", ["op://v/i/f", "--session=abc"], "UNSUPPORTED"],
    "config directories" => ["vault list", ["--config", "/tmp"], "UNSUPPORTED"],
    "debug output" => ["vault list", ["--debug"], "UNSUPPORTED"],
    "file output" => ["read", ["op://v/i/f", "--out-file", "/tmp/x"], "UNSUPPORTED"],
    "share links" => ["item get", ["x", "--share-link"], "UNSUPPORTED"],
    "positionals that look like flags" => ["vault get", ["-x"], "UNSUPPORTED"],
    "references without op://" => ["read", ["/etc/passwd"], "INVALID_REQUEST"],
    "references with control characters" => ["read", ["op://v/i\n/f"], "INVALID_REQUEST"],
    "extra positionals" => ["read", ["op://a/b/c", "op://d/e/f"], "INVALID_REQUEST"],
    "values for switches" => ["read", ["op://a/b/c", "--no-newline=1"], "INVALID_REQUEST"],
    "unknown formats" => ["vault list", ["--format", "yaml"], "INVALID_REQUEST"],
    "missing values" => ["item list", ["--vault"], "INVALID_REQUEST"],
    "NUL bytes" => ["vault get", ["a\0b"], "INVALID_REQUEST"],
    "non-string arguments" => ["vault list", [1], "INVALID_REQUEST"]
  }.each do |description, (name, args, code)|
    it "rejects #{description}" do
      expect do
        build(name, args)
      end.to raise_error(an_instance_of(OpAgent::AgentError).and(having_attributes(code: code)))
    end
  end
end
