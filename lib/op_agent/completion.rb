# frozen_string_literal: true

module OpAgent
  # Shell completion for `op` and `op-agent`, printed by
  # `op-agent completion bash`.
  #
  # The options come from CommandPolicy and the wrapper's own options, so
  # the script offers only what the wrapper accepts. Vault and item names
  # are not completed: that would need the agent and could ask for
  # authorization while typing. The labels of the configured accounts are:
  # the script gets them from `op-agent completion labels`, which only
  # reads the configuration.
  module Completion
    SHELLS = %w[bash].freeze

    # Options handled by the wrapper itself, per command.
    WRAPPER_OPTIONS = {
      "read" => %w[-o --out-file --file-mode -f --force],
      "inject" => %w[-i --in-file -o --out-file --file-mode -f --force],
      "run" => %w[--no-masking --env-file]
    }.freeze

    OP_COMMANDS = %w[read item vault inject run signin signout --account --version --help].freeze
    AGENT_COMMANDS = %w[start serve status unlock lock stop restart version help init completion].freeze
    ACCOUNT_COMMANDS = %w[status unlock lock].freeze
    INIT_OPTIONS = %w[--backend --executable --account --default-account --force].freeze
    FILE_OPTIONS = %w[-o --out-file -i --in-file --env-file --executable].freeze
    VALUE_OPTIONS = %w[--file-mode --vault --fields --categories --tags].freeze

    module_function

    def script(shell)
      raise UsageError, "unsupported shell: #{shell} (supported: #{SHELLS.join(", ")})" unless SHELLS.include?(shell)

      bash
    end

    # The labels to complete --account with, one per line; none while the
    # configuration cannot be used, as an error would land in the command
    # line being typed. The single account configured without a name has a
    # label that names nothing.
    def labels
      Config.load.accounts.select(&:account).map { |account| "#{account.label}\n" }.join
    rescue ConfigError
      ""
    end

    # inject and run parse their own options and refuse the global flags,
    # so they take only the wrapper's options. Every command takes
    # --account, which the wrapper checks itself.
    def op_options
      options = (CommandPolicy.names - %w[version inject]).to_h do |name|
        spec = CommandPolicy::SPECS.fetch(name)
        [name, spec.flags.keys + spec.aliases.keys + CommandPolicy::GLOBAL_FLAGS.keys]
      end
      WRAPPER_OPTIONS.each { |name, flags| options[name] = options.fetch(name, []) + flags }
      %w[signin signout].each { |name| options[name] = [] }
      options.transform_values { |flags| flags + %w[--account] }
    end

    def bash
      cases = op_options.map { |name, flags| "    \"#{name}\") opts=\"#{flags.join(" ")}\" ;;" }.join("\n")
      values = {
        "OP_CASES" => cases, "FORMATS" => CommandPolicy::FORMATS.join(" "),
        "FILE_OPTIONS" => FILE_OPTIONS.join("|"), "VALUE_OPTIONS" => VALUE_OPTIONS.join("|"),
        "OP_COMMANDS" => OP_COMMANDS.join(" "), "AGENT_COMMANDS" => AGENT_COMMANDS.join(" "),
        "ACCOUNT_COMMANDS" => ACCOUNT_COMMANDS.join("|"),
        "BACKENDS" => Config::BACKENDS.join(" "), "INIT_OPTIONS" => INIT_OPTIONS.join(" "), "SHELLS" => SHELLS.join(" ")
      }
      Native.completion_template.gsub(/@@([A-Z_]+)@@/) { values.fetch(Regexp.last_match(1)) }
    end
  end
end
