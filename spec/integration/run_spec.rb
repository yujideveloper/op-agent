# frozen_string_literal: true

RSpec.describe "op run", :integration do
  let(:env) { TestEnv.new }
  let(:env_file) { File.join(env.root, ".env") }
  let(:print_env) { [RbConfig.ruby, "-e", "print ENV.to_h.slice(*ARGV).to_a.inspect"] }

  before do
    output, status = env.op_on_terminal("unlock", bin: TestEnv::BIN_AGENT)
    raise output unless status.success?
  end

  after { env.cleanup }

  def op_run(*options, keys:, extra_env: {})
    env.op("run", *options, "--", *print_env, *keys, extra_env: extra_env)
  end

  it "resolves references from the environment and env files without trimming" do
    File.write(env_file, "PASSWORD=op://vault/item/password\nTOKEN='op://vault/item/token'\nPLAIN=x\n")
    stdout, stderr, status = op_run("--no-masking", "--env-file", env_file,
                                    keys: %w[PASSWORD TOKEN PLAIN FROM_ENV],
                                    extra_env: { "FROM_ENV" => "op://vault/item/password" })
    expect([stderr, status.exitstatus]).to eq(["", 0])
    expect(eval(stdout)).to eq([["PASSWORD", "s3cret value"], ["TOKEN", "tok-123\n"], %w[PLAIN x], # rubocop:disable Security/Eval
                                ["FROM_ENV", "s3cret value"]])
  end

  it "lets env files override the environment and later files override earlier ones" do
    second = "#{env_file}.2"
    File.write(env_file, "A=file1\nB=file1\n")
    File.write(second, "B=file2\n")
    stdout, = op_run("--no-masking", "--env-file", env_file, "--env-file=#{second}", keys: %w[A B],
                                                                                     extra_env: { "A" => "env" })
    expect(eval(stdout)).to eq([%w[A file1], %w[B file2]]) # rubocop:disable Security/Eval
  end

  it "does not pass CLI credentials to the command" do
    stdout, = op_run("--no-masking", keys: %w[OP_SESSION_testaccount OP_SERVICE_ACCOUNT_TOKEN OP_SESSION],
                                     extra_env: { "OP_SESSION_testaccount" => "x", "OP_SERVICE_ACCOUNT_TOKEN" => "y",
                                                  "OP_SESSION" => "z" })
    expect(stdout).to eq("[]")
  end

  it "refuses credentials from env files and does not start the command" do
    File.write(env_file, "OP_SESSION_other=abc\n")
    stdout, stderr, status = op_run("--no-masking", "--env-file", env_file, keys: [])
    expect([stdout, status.exitstatus, stderr]).to match(["", 1, /cannot be set by op run/])
  end

  it "does not start the command when a reference fails" do
    File.write(env_file, "A=op://vault/item/password\nB=op://vault/missing/x\n")
    stdout, stderr, status = op_run("--no-masking", "--env-file", env_file, keys: %w[A])
    expect([stdout, status.exitstatus]).to eq(["", 1])
    expect(stderr).to include("not found").and include("could not resolve B")
  end

  it "exits with 1 when the command cannot be started, as the official CLI does" do
    _, stderr, status = env.op("run", "--no-masking", "--", "op-agent-missing-command")
    expect([status.exitstatus, stderr]).to match([1, /cannot run op-agent-missing-command/])
  end

  it "requires --no-masking" do
    stdout, stderr, status = op_run(keys: [])
    expect([stdout, status.exitstatus, stderr]).to match(["", 1, /--no-masking/])
  end

  it "rejects references embedded in longer values" do
    stdout, stderr, = op_run("--no-masking", keys: [], extra_env: { "URL" => "x op://vault/item/password" })
    expect([stdout, stderr]).to match(["", /inside a longer value/])
  end

  it "keeps the command's exit status and working directory" do
    dir = File.join(env.root, "work")
    Dir.mkdir(dir)
    _, _, status = env.op("run", "--no-masking", "--", RbConfig.ruby, "-e", "exit(Dir.pwd == #{dir.inspect} ? 7 : 1)",
                          chdir: dir)
    expect(status.exitstatus).to eq(7)
  end
end
