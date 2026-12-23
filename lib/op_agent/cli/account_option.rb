# frozen_string_literal: true

module OpAgent
  module Cli
    # The --account option and OP_ACCOUNT, which choose the account for a
    # command. The agent looks the name up; here it is only read.
    module AccountOption
      module_function

      # Takes --account out of the options, which end at `--`. Returns the
      # name, or nil without one, and the other arguments. An empty value
      # means no account, as in the official CLI.
      def extract(args)
        names = []
        rest = []
        queue = args.dup
        until queue.empty?
          arg = queue.shift
          if arg == "--"
            rest.push(arg, *queue)
            break
          end

          name, inline = arg.split("=", 2)
          if name == "--account"
            names << (inline || queue.shift || raise(UsageError, "--account requires a value"))
          else
            rest << arg
          end
        end
        names.reject!(&:empty?)
        raise UsageError, "--account was given different values" if names.uniq.size > 1

        [names.first, rest]
      end

      # The name in OP_ACCOUNT, or nil when it is unset or empty.
      def from_env(env)
        name = env["OP_ACCOUNT"]
        name unless name.nil? || name.empty?
      end
    end
  end
end
