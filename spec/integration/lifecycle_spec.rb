# frozen_string_literal: true

RSpec.describe "agent lifecycle", :integration do
  let(:env) { TestEnv.new }

  after { env.cleanup }

  def agent_pid
    status, = env.agent("status")
    status[/pid (\d+)/, 1]&.to_i
  end

  it "starts lazily on the first op command and keeps running after the client exits" do
    expect(env.agent("status")[2].exitstatus).to eq(3)
    _, stderr, = env.op("vault", "list")
    expect(stderr).to include("AUTH_REQUIRED")
    stdout, _, status = env.agent("status")
    expect([status.exitstatus, stdout]).to match([0, /running .*\nstate: ready/])
  end

  context "when the detached agent fails to start" do
    let(:env) { TestEnv.new("start_timeout" => 2) }

    it "logs why" do
      FileUtils.mkdir_p(env.runtime_dir, mode: 0o700)
      File.write(File.join(env.runtime_dir, "agent.lock"), "")
      File.chmod(0o644, File.join(env.runtime_dir, "agent.lock"))
      _, stderr, status = env.agent("start")
      expect([status.exitstatus, stderr]).to match([1, /did not start within 2s; see .*agent\.log/])
      log = File.read(File.join(env.root, "state", "agent.log"))
      expect(log).to match(/ERROR .* the agent could not start: .*agent\.lock must not be accessible by other users/)
    end
  end

  context "when the log file cannot be written" do
    let(:env) { TestEnv.new("log_file" => "/nonexistent-op-agent-dir/agent.log") }

    it "reports it before starting the agent" do
      _, stderr, status = env.agent("start")
      message = %r{\Aop-agent: No such file or directory .*/nonexistent-op-agent-dir/agent\.log\n\z}
      expect([status.exitstatus, stderr]).to match([1, message])
    end
  end

  it "creates the runtime directory and socket privately" do
    env.agent("start")
    expect(File.stat(env.runtime_dir).mode & 0o777).to eq(0o700)
    expect(File.lstat(File.join(env.runtime_dir, "agent.sock")).mode & 0o777).to eq(0o600)
  end

  it "starts, stops and restarts explicitly" do
    expect(env.agent("start")[0]).to eq("op-agent started\n")
    expect(env.agent("start")[0]).to eq("op-agent is already running\n")
    first = agent_pid
    expect(env.agent("restart")[0]).to eq("op-agent restarted\n")
    expect(agent_pid).not_to eq(first)
    expect(env.agent("stop")[0]).to eq("op-agent stopped\n")
    expect(env.agent("stop")[0]).to eq("op-agent is not running\n")
    expect(File.exist?(File.join(env.runtime_dir, "agent.sock"))).to be(false)
  end

  it "leaves a single agent when several clients start it at once" do
    threads = Array.new(4) { Thread.new { env.agent("start") } }
    threads.each(&:join)
    # Agents that lost the race give up after Lifecycle::LOCK_RETRY seconds.
    sleep OpAgent::Lifecycle::LOCK_RETRY + 1
    pids = `pgrep -f "op-agent serve --detach"`.split.map(&:to_i)
    running = pids.select { |pid| File.read("/proc/#{pid}/environ").include?(env.config_path) rescue false } # rubocop:disable Style/RescueModifier
    expect(running.size).to eq(1)
  end

  it "replaces a socket left behind by a killed agent" do
    env.agent("start")
    Process.kill(:KILL, agent_pid)
    sleep 0.2
    expect(File.socket?(File.join(env.runtime_dir, "agent.sock"))).to be(true)
    _, stderr, = env.op("vault", "list")
    expect(stderr).to include("AUTH_REQUIRED")
  end

  it "refuses to start with an unsafe runtime directory" do
    FileUtils.mkdir_p(env.runtime_dir)
    File.chmod(0o755, env.runtime_dir)
    _, stderr, status = env.op("vault", "list")
    expect([status.exitstatus, stderr]).to match([1, /must not be accessible by other users/])
  end

  it "does not start the agent for status" do
    env.agent("status")
    expect(File.exist?(File.join(env.runtime_dir, "agent.sock"))).to be(false)
  end
end
