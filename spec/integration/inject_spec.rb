# frozen_string_literal: true

RSpec.describe "op inject and op read --out-file", :integration do
  let(:env) { TestEnv.new }
  let(:template) { "password: {{ op://vault/item/password }}\n" }
  let(:out_file) { File.join(env.root, "out.yml") }

  before do
    output, status = env.op_on_terminal("unlock", bin: TestEnv::BIN_AGENT)
    raise output unless status.success?
  end

  after { env.cleanup }

  it "injects from stdin to stdout" do
    expect(env.op("inject", stdin_data: template)[0]).to eq("password: s3cret value\n")
  end

  it "reads --in-file and writes --out-file with mode 0600" do
    in_file = File.join(env.root, "tpl")
    File.write(in_file, template)
    stdout, stderr, status = env.op("inject", "-i", in_file, "-o", out_file)
    expect([stdout, stderr, status.exitstatus]).to eq(["#{out_file}\n", "", 0])
    expect([File.read(out_file), File.stat(out_file).mode & 0o777]).to eq(["password: s3cret value\n", 0o600])
    expect(env.read_fake("calls")).not_to include(in_file)
  end

  it "does not overwrite without --force when there is no terminal to ask" do
    File.write(out_file, "old")
    _, stderr, status = env.op("inject", "-o", out_file, stdin_data: template)
    expect([File.read(out_file), status.exitstatus, stderr]).to match(["old", 1, /cannot prompt.*--force/])
    env.op("inject", "-o", out_file, "--force", stdin_data: template)
    expect(File.read(out_file)).to eq("password: s3cret value\n")
  end

  context "with an existing file on a terminal" do
    let(:in_file) { File.join(env.root, "tpl") }
    let(:prompt) { "File #{out_file} already exists, overwrite it? [Y/n] " }

    before do
      File.write(in_file, template)
      File.write(out_file, "old")
    end

    it "overwrites the file when the user accepts the default" do
      output, status = env.run_on_terminal(TestEnv::BIN_OP, "inject", "-i", in_file, "-o", out_file,
                                           replies: { prompt => "\n" })
      expect([File.read(out_file), status.exitstatus]).to eq(["password: s3cret value\n", 0])
      expect(output).to end_with("#{out_file}\r\n")
    end

    it "keeps the file when the user declines" do
      output, status = env.run_on_terminal(TestEnv::BIN_OP, "read", "op://vault/item/password", "-o", out_file,
                                           replies: { prompt => "n\n" })
      expect([File.read(out_file), status.exitstatus]).to eq(["old", 0])
      expect(output).to include("Aborting.")
      expect(output).not_to include("#{out_file}\r\n")
    end
  end

  it "writes no file when injection fails" do
    _, _, status = env.op("inject", "-o", out_file, stdin_data: "{{ op://vault/missing/x }}")
    expect(status.exitstatus).not_to eq(0)
    expect(Dir.children(env.root)).not_to include("out.yml")
  end

  it "writes op read --out-file locally" do
    stdout, _, status = env.op("read", "op://vault/item/password", "-o", out_file, "--file-mode", "0640")
    expect([stdout, status.exitstatus]).to eq(["#{out_file}\n", 0])
    expect([File.read(out_file), File.stat(out_file).mode & 0o777]).to eq(["s3cret value\n", 0o640])
  end

  it "does not write through a symbolic link" do
    File.symlink(File.join(env.root, "target"), out_file)
    _, stderr, = env.op("read", "op://vault/item/password", "-o", out_file, "-f")
    expect(stderr).to include("not a regular file")
    expect(File.exist?(File.join(env.root, "target"))).to be(false)
  end
end
