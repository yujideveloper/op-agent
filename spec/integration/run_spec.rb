# frozen_string_literal: true

require "timeout"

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

  it "refuses OP_ACCOUNT from env files, as it would not choose the account" do
    File.write(env_file, "OP_ACCOUNT=other\n")
    stdout, stderr, status = op_run("--no-masking", "--env-file", env_file, keys: [])
    expect([stdout, status.exitstatus, stderr]).to match(["", 1, /OP_ACCOUNT in an env file does not choose/])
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

  describe "masking" do
    let(:script) { 'puts "out " + ENV["A"]; warn "err " + ENV["A"]; print $stdin.read; exit 3' }

    it "replaces secret values on stdout and stderr and keeps the exit status and stdin" do
      stdout, stderr, status = env.op("run", "--", RbConfig.ruby, "-e", script,
                                      stdin_data: "in s3cret value\n",
                                      extra_env: { "A" => "op://vault/item/password" })
      concealed = "<concealed by 1Password>"
      expect([stdout, stderr, status.exitstatus]).to eq(["out #{concealed}\nin #{concealed}\n",
                                                         "err #{concealed}\n", 3])
    end

    it "ends by the signal that ended the command, also one Ruby cannot trap" do
      %w[TERM KILL].each do |signal|
        _, _, status = env.op("run", "--", "sh", "-c", "kill -#{signal} $$")
        expect(status.termsig).to eq(Signal.list.fetch(signal))
      end
      # CRuby reserves SEGV and exits with 128 plus the signal instead.
      _, stderr, status = env.op("run", "--", "sh", "-c", "kill -SEGV $$")
      expect([status.termsig || (status.exitstatus - 128), stderr]).to eq([Signal.list.fetch("SEGV"), ""])
    end

    it "ends the command when the output's reader has gone" do
      reader, writer = IO.pipe
      pid = Process.spawn(env.env, *TestEnv.command(TestEnv::BIN_OP), "run", "--", "yes", out: writer, err: File::NULL)
      writer.close
      expect(reader.gets).to eq("y\n")
      reader.close
      _, status = Timeout.timeout(10) { Process.wait2(pid) }
      expect(status.termsig).to eq(Signal.list.fetch("PIPE"))
    end

    context "with a signal sent to op only" do
      let(:out) { File.join(env.root, "signal") }

      def code(signal)
        "trap('#{signal}') { File.write(#{out.inspect}, 'got'); exit 5 }; puts 'ready'; $stdout.flush; sleep 2; exit 3"
      end

      it "passes TERM and, outside a terminal's foreground, INT on to the command" do
        %w[TERM INT].each do |signal|
          FileUtils.rm_f(out)
          Open3.popen2(env.env, TestEnv::SETSID, *TestEnv.command(TestEnv::BIN_OP), "run", "--",
                       RbConfig.ruby, "-e", code(signal)) do |_, o, thread|
            expect(o.gets).to eq("ready\n")
            Process.kill(signal, thread.pid)
            expect([thread.value.exitstatus, File.read(out)]).to eq([5, "got"])
          end
        end
      end

      it "does not pass INT on in a terminal's foreground, where the command gets it itself" do
        op = TestEnv.command(TestEnv::BIN_OP)
        PTY.spawn(env.env, *op, "run", "--", RbConfig.ruby, "-e", code("INT")) do |r, _, pid|
          r.gets
          Process.kill("INT", pid)
          _, status = Process.wait2(pid)
          expect([status.exitstatus, File.exist?(out)]).to eq([3, false])
        end
      end
    end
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
