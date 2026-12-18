# frozen_string_literal: true

module OpAgent
  module Commands
    # `op run --no-masking [--env-file FILE]... -- COMMAND [ARGS...]`
    #
    # References are resolved through the agent and the command is started
    # here, by replacing this process, so it keeps the caller's working
    # directory, environment, terminal and signals. The command is started
    # only after every reference has been resolved.
    #
    # Output masking of the official `op run` is not implemented, which is
    # why --no-masking must be given explicitly.
    class Run
      # CLI credentials are never passed to the command.
      CREDENTIAL_ENV = /\AOP_(?:SESSION(?:_.*)?|SERVICE_ACCOUNT_TOKEN|CONNECT_TOKEN|CONNECT_HOST)\z/m
      REFERENCE_PREFIX = "op://"

      def initialize(client:, output:, env: ENV.to_h, exec: Process.method(:exec))
        @client = client
        @output = output
        @env = env
        @exec = exec
      end

      def call(args)
        env_files, command = parse(args)
        environment = build_environment(env_files)
        references = environment.select { |_, value| value.start_with?(REFERENCE_PREFIX) }
        resolve!(environment, references) unless references.empty?
        start(environment, command)
      end

      private

      def parse(args)
        separator = args.index("--") or raise UsageError, "op run needs `--` before the command"
        options = args[0...separator]
        command = args[(separator + 1)..]
        raise UsageError, "op run needs a command after `--`" if command.empty?

        no_masking = false
        env_files = []
        queue = options.dup
        until queue.empty?
          arg = queue.shift
          case arg
          when "--no-masking" then no_masking = true
          when "--env-file" then env_files << (queue.shift || raise(UsageError, "--env-file requires a value"))
          when /\A--env-file=(.+)\z/m then env_files << Regexp.last_match(1)
          else raise UsageError, "unsupported option for run: #{arg}"
          end
        end
        raise UsageError, "output masking is not supported; pass --no-masking to run without it" unless no_masking

        [env_files, command]
      end

      # The process environment comes first, env files override it, and a
      # later file overrides an earlier one.
      def build_environment(env_files)
        environment = @env.reject { |key, _| key.match?(CREDENTIAL_ENV) }
        env_files.each do |path|
          EnvFile.load(path).each do |key, value|
            raise UsageError, "#{path}: #{key} cannot be set by op run" if key.match?(CREDENTIAL_ENV)

            environment[key] = value
          end
        end
        environment.each do |key, value|
          next if value.start_with?(REFERENCE_PREFIX) || !value.include?(REFERENCE_PREFIX)

          raise UsageError, "#{key}: secret references inside a longer value are not supported"
        end
        environment
      end

      def resolve!(environment, references)
        frame = @client.resolve(references.values)
        if frame["type"] != "resolved"
          key = references.keys[frame["failed_index"]] if frame["failed_index"].is_a?(Integer)
          @output.info("could not resolve #{key}") if key
          raise ResolveFailed, @output.emit(frame)
        end

        values = frame["values_b64"]
        raise ProtocolError, "unexpected resolve response" unless values.is_a?(Array) && values.size == references.size

        references.keys.zip(values).each do |key, encoded|
          value = Protocol.decode_bytes(encoded).force_encoding(Encoding::UTF_8)
          if value.include?("\0")
            raise UsageError,
                  "#{key}: the secret contains NUL and cannot be an environment variable"
          end

          environment[key] = value
        end
      end

      def start(environment, command)
        @exec.call(environment, [command[0], command[0]], *command[1..], unsetenv_others: true)
      rescue SystemCallError => e
        raise CommandNotStarted, "cannot run #{command[0]}: #{e.message}"
      end

      # The agent reported a failure; carries the exit code already emitted.
      class ResolveFailed < Error
        attr_reader :exit_code

        def initialize(exit_code)
          super("resolve failed")
          @exit_code = exit_code
        end
      end

      # The command could not be executed.
      class CommandNotStarted < Error; end
    end
  end
end
