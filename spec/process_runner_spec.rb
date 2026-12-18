# frozen_string_literal: true

RSpec.describe OpAgent::ProcessRunner do
  let(:runner) { described_class.new(max_output: 1024) }
  let(:ruby) { RbConfig.ruby }

  def run(code, *args, **options)
    runner.run([ruby, "-e", code, *args], env: { "PATH" => "/usr/bin:/bin" }, timeout: 5, **options)
  end

  it "passes arguments without a shell" do
    args = ["a b", "$(id)", "'\"", "*", ";rm -rf /"]
    result = run("print ARGV.inspect", *args)
    expect(result.stdout).to eq(args.inspect)
  end

  it "separates stdout and stderr and reports the exit code" do
    result = run("$stdout.write 'out'; $stderr.write 'err'; exit 3")
    expect([result.stdout, result.stderr, result.exit_code, result.success?]).to eq(["out", "err", 3, false])
  end

  it "feeds stdin as bytes" do
    expect(run("print $stdin.binmode.read.bytesize", stdin: "\x00\xff".b).stdout).to eq("2")
  end

  it "passes only the given environment" do
    ENV["OP_AGENT_TEST_LEAK"] = "1"
    expect(run("print ENV.keys.sort.join(',')").stdout).to eq("PATH")
  ensure
    ENV.delete("OP_AGENT_TEST_LEAK")
  end

  it "stops a command that exceeds the timeout" do
    expect { runner.run([ruby, "-e", "sleep 10"], env: {}, timeout: 0.3) }
      .to raise_error(described_class::TimedOut)
    expect(runner.running_count).to eq(0)
  end

  it "fails instead of truncating large output" do
    expect { run("print 'x' * 4096") }.to raise_error(described_class::OutputTooLarge)
  end

  it "reports a missing executable" do
    expect { runner.run(["/nonexistent/op"], env: {}, timeout: 1) }.to raise_error(described_class::SpawnError)
  end

  it "does not start a command when cancelled" do
    expect { run("print 1", cancelled: -> { true }) }.to raise_error(described_class::Aborted)
  end

  it "aborts running commands" do
    thread = Thread.new do
      runner.run([ruby, "-e", "sleep 10"], env: {}, timeout: 10)
    rescue described_class::Aborted => e
      e
    end
    sleep 0.05 until runner.running_count == 1
    expect(runner.abort_all(timeout: 2)).to be(true)
    expect(thread.value).to be_a(described_class::Aborted)
  end
end
