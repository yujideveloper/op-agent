# frozen_string_literal: true

module OpAgent
  # The allowlist of official CLI operations that the agent runs.
  #
  # Requests name an operation and pass its arguments; the agent parses
  # them against the allowlist and builds a fresh argv. Raw argv from a
  # client is never executed.
  module CommandPolicy
    FORMATS = %w[json human-readable].freeze

    # Flags that every listed command accepts.
    GLOBAL_FLAGS = {
      "--format" => :format,
      "--iso-timestamps" => :switch,
      "--no-color" => :switch
    }.freeze

    Spec = Data.define(:name, :path, :flags, :aliases, :positionals, :auth, :read_only, :stdin)

    # A validated operation, ready for a backend.
    Operation = Data.define(:name, :argv, :stdin, :auth, :read_only) do
      def auth? = auth
      def read_only? = read_only
    end

    SPECS = [
      Spec.new(name: "read", path: %w[read], flags: { "--no-newline" => :switch },
               aliases: { "-n" => "--no-newline" }, positionals: [:secret_reference],
               auth: true, read_only: true, stdin: false),
      Spec.new(name: "item get", path: %w[item get],
               flags: { "--vault" => :value, "--fields" => :value, "--include-archive" => :switch,
                        "--otp" => :switch },
               aliases: {}, positionals: [:name], auth: true, read_only: true, stdin: false),
      Spec.new(name: "item list", path: %w[item list],
               flags: { "--vault" => :value, "--categories" => :value, "--tags" => :value,
                        "--include-archive" => :switch, "--long" => :switch },
               aliases: {}, positionals: [], auth: true, read_only: true, stdin: false),
      Spec.new(name: "vault get", path: %w[vault get], flags: {}, aliases: {}, positionals: [:name],
               auth: true, read_only: true, stdin: false),
      Spec.new(name: "vault list", path: %w[vault list], flags: {}, aliases: {}, positionals: [],
               auth: true, read_only: true, stdin: false),
      Spec.new(name: "inject", path: %w[inject], flags: {}, aliases: {}, positionals: [],
               auth: true, read_only: true, stdin: true),
      Spec.new(name: "version", path: %w[--version], flags: {}, aliases: {}, positionals: [],
               auth: false, read_only: true, stdin: false)
    ].to_h { |spec| [spec.name, spec] }.freeze

    module_function

    def names
      SPECS.keys
    end

    def supported?(name)
      SPECS.key?(name)
    end

    # Validates +args+ for the operation +name+ and returns an Operation.
    # Raises AgentError with code UNSUPPORTED or INVALID_REQUEST.
    def build(name, args, stdin: nil)
      spec = SPECS[name] or raise AgentError.new("UNSUPPORTED", "unsupported command: #{name}")
      raise AgentError.new("INVALID_REQUEST", "arguments must be a list of strings") unless string_list?(args)
      if spec.stdin != !stdin.nil?
        raise AgentError.new("INVALID_REQUEST", spec.stdin ? "#{name} requires input" : "#{name} takes no input")
      end

      flags, positionals = parse(spec, args)
      Operation.new(name: name, argv: [*spec.path, *flags, *positionals].freeze, stdin: stdin,
                    auth: spec.auth, read_only: spec.read_only)
    end

    def string_list?(args)
      args.is_a?(Array) && args.all? { |a| a.is_a?(String) && !a.include?("\0") }
    end

    def parse(spec, args)
      flags = []
      positionals = []
      queue = args.dup
      until queue.empty?
        arg = queue.shift
        if arg.start_with?("-")
          flags.concat(parse_flag(spec, arg, queue))
        else
          positionals << arg
        end
      end
      validate_positionals!(spec, positionals)
      [flags, positionals]
    end

    def parse_flag(spec, arg, queue)
      name, inline = arg.start_with?("--") ? arg.split("=", 2) : [arg, nil]
      name = spec.aliases.fetch(name, name)
      kind = spec.flags[name] || GLOBAL_FLAGS[name]
      raise AgentError.new("UNSUPPORTED", "unsupported option for #{spec.name}: #{name}") if kind.nil?

      if kind == :switch
        raise AgentError.new("INVALID_REQUEST", "#{name} does not take a value") unless inline.nil?

        return [name]
      end

      value = inline || queue.shift
      raise AgentError.new("INVALID_REQUEST", "#{name} requires a value") if value.nil?
      if kind == :format && !FORMATS.include?(value)
        raise AgentError.new("INVALID_REQUEST", "--format must be one of: #{FORMATS.join(", ")}")
      end

      ["#{name}=#{value}"]
    end

    def validate_positionals!(spec, positionals)
      unless positionals.size == spec.positionals.size
        raise AgentError.new("INVALID_REQUEST",
                             "#{spec.name} expects #{spec.positionals.size} argument(s), got #{positionals.size}")
      end

      spec.positionals.zip(positionals).each do |kind, value|
        raise AgentError.new("INVALID_REQUEST", "empty argument") if value.empty?
        next unless kind == :secret_reference

        validate_reference!(value)
      end
    end

    def validate_reference!(value)
      return if value.start_with?("op://") && !value.match?(/[\x00-\x1f]/)

      raise AgentError.new("INVALID_REQUEST", "secret references must start with op://")
    end
  end
end
