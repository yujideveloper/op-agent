# frozen_string_literal: true

module OpAgent
  module Commands
    # `op run [--no-masking] [--env-file FILE]... -- COMMAND [ARGS...]`
    #
    # References are resolved through the agent and the command is started
    # here, so it keeps the caller's working directory, environment and
    # terminal. The command is started only after every reference has been
    # resolved.
    #
    # As in the official `op run`, the command's stdout and stderr are pipes
    # whose output is written here with the secret values replaced; stdin
    # stays as it is. With --no-masking the command replaces this process
    # and gets the terminal and signals directly.
    class Run
      # CLI credentials are never passed to the command.
      CREDENTIAL_ENV = /\AOP_(?:SESSION(?:_.*)?|SERVICE_ACCOUNT_TOKEN|CONNECT_TOKEN|CONNECT_HOST)\z/m
      REFERENCE_PREFIX = "op://"
      # It would look as if it chose where the references of the file come
      # from, which is settled before the file is read.
      ENV_FILE_ACCOUNT = "OP_ACCOUNT in an env file does not choose the account; " \
                         "pass --account or set it in the environment of op"

      # A lambda rather than Process.method(:exec), which Spinel cannot
      # compile.
      EXEC = ->(*args, **options) { Process.exec(*args, **options) }

      # With +check_account+, the account the client is for is checked even
      # when there is nothing to resolve.
      def initialize(client:, output:, env: ENV.to_h, exec: EXEC, stdout: $stdout, stderr: $stderr,
                     check_account: false)
        @client = client
        @output = output
        @env = env
        @exec = exec
        @stdout = stdout
        @stderr = stderr
        @check_account = check_account
      end

      def call(args)
        env_files, command, masking = parse(args)
        environment = build_environment(env_files)
        references = environment.select { |_, value| value.start_with?(REFERENCE_PREFIX) }
        resolve!(environment, references) if @check_account || !references.empty?
        return start(environment, command) unless masking

        run_masked(environment, command, environment.values_at(*references.keys))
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
        [env_files, command, !no_masking]
      end

      # The process environment comes first, env files override it, and a
      # later file overrides an earlier one, as in the official CLI 2.43.
      # Expansion in an env file sees the process environment, without CLI
      # credentials, and the keys of that file only.
      def build_environment(env_files)
        process_env = @env.reject { |key, _| key.match?(CREDENTIAL_ENV) }
        environment = process_env.dup
        env_files.each do |path|
          EnvFile.load(path, env: process_env).each do |key, value|
            raise UsageError, "#{path}: #{key} cannot be set by op run" if key.match?(CREDENTIAL_ENV)
            raise UsageError, "#{path}: #{ENV_FILE_ACCOUNT}" if key == "OP_ACCOUNT"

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
        flush_output
        @exec.call(environment, [command[0], command[0]], *command[1..], unsetenv_others: true)
      rescue SystemCallError => e
        raise CommandNotStarted, "cannot run #{command[0]}: #{e.message}"
      end

      # exec discards what Ruby still holds in its buffers, so write that
      # out first. A reader that has gone does not keep the command from
      # starting.
      def flush_output
        [@stdout, @stderr].each do |io|
          io.flush
        rescue IOError, SystemCallError
          nil
        end
      end

      def run_masked(environment, command, secrets)
        MaskedProcess.new(stdout: @stdout, stderr: @stderr).run(environment, command, secrets)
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
