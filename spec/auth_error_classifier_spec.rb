# frozen_string_literal: true

RSpec.describe OpAgent::AuthErrorClassifier do
  fixtures = Dir[File.expand_path("fixtures/cli/**/*.yml", __dir__)]

  it "ships rules that load" do
    expect { described_class.load }.not_to raise_error
  end

  context "with rules built from fixtures" do
    fixtures.each do |path|
      it "classifies every sample in #{File.basename(path)}" do
        fixture = YAML.safe_load_file(path)
        rules = fixture.fetch("rules")
        Dir.mktmpdir do |dir|
          rules_file = File.join(dir, "rules.yml")
          File.write(rules_file, YAML.dump(rules))
          classifier = described_class.load(rules_file)
          fixture.fetch("samples").each do |sample|
            kind = classifier.classify(cli_version: fixture.fetch("cli_version"),
                                       exit_code: sample.fetch("exit_code"), stderr: sample.fetch("stderr"))
            expect(kind.to_s).to eq(sample.fetch("expected")), sample.fetch("name")
          end
        end
      end
    end
  end

  context "with the shipped rules" do
    fixtures.reject { |path| path.include?("/synthetic/") }.each do |path|
      it "classifies every sample in #{File.basename(path)}" do
        fixture = YAML.safe_load_file(path)
        classifier = described_class.load
        fixture.fetch("samples").each do |sample|
          kind = classifier.classify(cli_version: fixture.fetch("cli_version"),
                                     exit_code: sample.fetch("exit_code"), stderr: sample.fetch("stderr"))
          expect(kind.to_s).to eq(sample.fetch("expected")), sample.fetch("name")
        end
      end
    end
  end

  it "never classifies output of another CLI version" do
    rule = described_class::Rule.new(cli_version: "1.0.0", exit_code: 1, stderr: /\Aexpired\n\z/,
                                     kind: :session_expired)
    classifier = described_class.new([rule])
    expect(classifier.classify(cli_version: "1.0.1", exit_code: 1, stderr: "expired\n")).to eq(:unknown)
    expect(classifier.classify(cli_version: "1.0.0", exit_code: 1, stderr: "expired\n")).to eq(:session_expired)
  end

  it "does not match on a partial message" do
    rule = described_class::Rule.new(cli_version: "1.0.0", exit_code: 1, stderr: /\A(?:expired)\z/,
                                     kind: :session_expired)
    classifier = described_class.new([rule])
    expect(classifier.classify(cli_version: "1.0.0", exit_code: 1, stderr: "item expired\n")).to eq(:unknown)
  end

  it "rejects rules with unknown kinds" do
    expect do
      described_class.build_rule({ "cli_version" => "1", "exit_code" => 1, "stderr" => "x", "kind" => "x" }, "p")
    end
      .to raise_error(OpAgent::ConfigError, /unknown kind/)
  end
end
