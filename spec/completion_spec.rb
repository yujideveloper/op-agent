# frozen_string_literal: true

RSpec.describe OpAgent::Completion do
  let(:script) { described_class.script("bash") }

  # Calls a completion function the way bash does after splitting the
  # line into words, with the cursor in the last word.
  def complete(function, *words, chdir: Dir.pwd, env: {})
    stdout, stderr, status = Open3.capture3(
      env, "bash", "--norc", "--noprofile", "-c",
      "#{script}\nCOMP_WORDS=(\"$@\"); COMP_CWORD=$((${#COMP_WORDS[@]} - 1)); #{function}; " \
      'printf "%s\n" "${COMPREPLY[@]}"',
      "bash", *words, chdir: chdir
    )
    raise stderr unless status.success?

    stdout.split("\n")
  end

  it "is valid bash" do
    _, status = Open3.capture2e("bash", "-n", stdin_data: script)
    expect(status).to be_success
  end

  it "refuses other shells" do
    expect { described_class.script("fish") }.to raise_error(OpAgent::UsageError, /supported: bash/)
  end

  it "completes the wrapper's commands and subcommands" do
    expect(complete("_op_agent_op", "op", "")).to match_array(%w[read item vault inject run signin signout
                                                                 --account --version --help])
    expect(complete("_op_agent_op", "op", "vault", "")).to eq(%w[get list ls])
    expect(complete("_op_agent_op", "op", "item", "ls", "--v")).to eq(%w[--vault])
  end

  it "offers only the options each command accepts" do
    expect(complete("_op_agent_op", "op", "item", "get", "--")).to include("--vault", "--otp", "--format")
    expect(complete("_op_agent_op", "op", "inject", "--")).to match_array(%w[--in-file --out-file --file-mode
                                                                             --force --account])
    expect(complete("_op_agent_op", "op", "run", "")).to match_array(%w[--no-masking --env-file --account --])
    expect(complete("_op_agent_op", "op", "signin", "--")).to eq(%w[--account])
  end

  it "skips --account before the command" do
    expect(complete("_op_agent_op", "op", "--account", "me", "va")).to eq(%w[vault])
    expect(complete("_op_agent_op", "op", "--account", "=", "me", "vault", "")).to eq(%w[get list ls])
    expect(complete("_op_agent_op", "op", "--account", "me", "item", "ls", "--v")).to eq(%w[--vault])
    expect(complete("_op_agent_op", "op", "--account", "me", "run", "--no-masking", "--", "bas")).to include("bash")
  end

  it "completes values, including after =" do
    expect(complete("_op_agent_op", "op", "read", "--format", "")).to eq(%w[json human-readable])
    expect(complete("_op_agent_op", "op", "read", "--format", "=", "j")).to eq(%w[json])
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, ".env.test"), "")
      expect(complete("_op_agent_op", "op", "run", "--env-file", ".env", chdir: dir)).to eq([".env.test"])
    end
  end

  context "with configured accounts" do
    let(:dir) { Dir.mktmpdir }
    let(:env) { { "PATH" => "#{dir}:#{ENV.fetch("PATH")}" } }

    before do
      File.write(File.join(dir, "op-agent"), <<~'SH', perm: 0o755)
        #!/bin/sh
        [ "$*" = "completion labels" ] && printf '%s\n' personal work 'w$(touch expanded)'
      SH
    end

    after { FileUtils.rm_rf(dir) }

    it "completes the account's labels, for every command that takes one" do
      expect(complete("_op_agent_op", "op", "--account", "p", env: env)).to eq(%w[personal])
      expect(complete("_op_agent_op", "op", "read", "--account", "=", "wo", env: env)).to eq(%w[work])
      expect(complete("_op_agent_op", "op", "read", "--account", "=", env: env)).to include("personal", "work")
      expect(complete("_op_agent_agent", "op-agent", "lock", "--account", "", env: env)).to include("personal", "work")
      expect(complete("_op_agent_agent", "op-agent", "init", "--account", "", env: env)).to eq([])
    end

    it "quotes labels and runs nothing in them" do
      expect(complete("_op_agent_op", "op", "--account", "w$", chdir: dir, env: env)).to eq(['w\$\(touch\ expanded\)'])
      expect(File.exist?(File.join(dir, "expanded"))).to be(false)
    end
  end

  it "completes the command after -- in op run" do
    expect(complete("_op_agent_op", "op", "run", "--no-masking", "--", "bas")).to include("bash")
  end

  it "completes op-agent commands and init options" do
    expect(complete("_op_agent_agent", "op-agent", "")).to include("unlock", "init", "completion")
    expect(complete("_op_agent_agent", "op-agent", "init", "--backend", "")).to eq(%w[linux windows])
    expect(complete("_op_agent_agent", "op-agent", "init", "--def")).to eq(%w[--default-account])
    expect(complete("_op_agent_agent", "op-agent", "completion", "")).to eq(%w[bash])
    %w[status unlock lock].each { |c| expect(complete("_op_agent_agent", "op-agent", c, "")).to eq(%w[--account]) }
    expect(complete("_op_agent_agent", "op-agent", "stop", "")).to eq([])
  end

  it "lists every option of the allowlist" do
    OpAgent::CommandPolicy::SPECS.each_value do |spec|
      next if spec.name == "version"

      flags = spec.flags.keys + spec.aliases.keys
      expect(described_class.op_options.fetch(spec.name)).to include(*flags) unless flags.empty?
    end
  end
end
