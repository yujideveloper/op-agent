# frozen_string_literal: true

require "yaml"

module OpAgent
  # Decides whether a failed CLI invocation was an authentication error.
  #
  # Rules are matched on the exact CLI version, the exit code and the whole
  # stderr text. Each rule must come from output observed with that CLI
  # version (see spec/fixtures/cli). Anything that no rule matches is
  # :unknown and is never converted into an authentication error.
  class AuthErrorClassifier
    KINDS = %i[not_signed_in session_expired].freeze
    RULES_PATH = File.expand_path("auth_error_rules.yml", __dir__)

    Rule = Data.define(:cli_version, :exit_code, :stderr, :kind)

    def self.load = parse(Native.auth_error_rules, RULES_PATH)

    # Builds a classifier from rules in YAML; path names them in errors.
    def self.parse(yaml, path)
      data = YAML.safe_load(yaml, permitted_classes: [], aliases: false) || []
      raise ConfigError, "#{path}: rules must be a list" unless data.is_a?(Array)

      new(data.map { |entry| build_rule(entry, path) })
    end

    def self.build_rule(entry, path)
      unless entry.is_a?(Hash) && entry.keys.sort == %w[cli_version exit_code kind stderr]
        raise ConfigError, "#{path}: each rule needs cli_version, exit_code, stderr and kind"
      end

      kind = entry["kind"].to_s.to_sym
      raise ConfigError, "#{path}: unknown kind #{entry["kind"]}" unless KINDS.include?(kind)

      Rule.new(cli_version: entry["cli_version"].to_s, exit_code: Integer(entry["exit_code"]),
               stderr: Regexp.new("\\A(?:#{entry["stderr"]})\\z"), kind: kind)
    end

    def initialize(rules)
      @rules = rules
    end

    # Returns one of KINDS, or :unknown.
    def classify(cli_version:, exit_code:, stderr:)
      return :unknown if exit_code.nil? || exit_code.zero?

      text = stderr.to_s.dup.force_encoding(Encoding::UTF_8)
      return :unknown unless text.valid_encoding?

      rule = @rules.find do |r|
        r.cli_version == cli_version && r.exit_code == exit_code && r.stderr.match?(text)
      end
      rule ? rule.kind : :unknown
    end

    def auth_error?(...)
      classify(...) != :unknown
    end
  end
end
