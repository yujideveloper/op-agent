# frozen_string_literal: true

module OpAgent
  module Commands
    # `op inject`: the template is read here and passed to the official
    # `op inject` through stdin; the output is written here. File paths are
    # never passed to the official CLI.
    class Inject
      Options = Struct.new(:in_file, :out_file, :file_mode, :force, keyword_init: true)

      def initialize(client:, output:, stdin:, max_input:)
        @client = client
        @output = output
        @stdin = stdin
        @max_input = max_input
      end

      def call(args)
        options = parse(args)
        template = read_template(options)
        frame = @client.execute("inject", [], stdin: template)
        return @output.emit(frame) unless options.out_file && @output.success?(frame)

        @output.emit(frame, write_stdout: false)
        SecureFileWriter.write(options.out_file, Protocol.decode_bytes(frame["stdout_b64"]),
                               mode: options.file_mode, force: options.force,
                               confirm: SecureFileWriter.method(:ask_overwrite))
        0
      end

      private

      def parse(args)
        options = Options.new(file_mode: SecureFileWriter::DEFAULT_MODE, force: false)
        queue = args.dup
        until queue.empty?
          arg = queue.shift
          name, inline = arg.start_with?("--") ? arg.split("=", 2) : [arg, nil]
          case name
          when "-i", "--in-file" then options.in_file = value(name, inline, queue)
          when "-o", "--out-file" then options.out_file = value(name, inline, queue)
          when "--file-mode" then options.file_mode = SecureFileWriter.parse_mode(value(name, inline, queue))
          when "-f", "--force" then options.force = true
          else raise UsageError, "unsupported option for inject: #{arg}"
          end
        end
        options
      end

      def value(name, inline, queue)
        inline || queue.shift || raise(UsageError, "#{name} requires a value")
      end

      def read_template(options)
        data = if options.in_file
                 File.binread(options.in_file)
               elsif @stdin.tty?
                 raise UsageError, "provide a template with --in-file or on stdin"
               else
                 @stdin.binmode.read
               end
        raise UsageError, "the template exceeds #{@max_input} bytes" if data.bytesize > @max_input

        data
      rescue SystemCallError => e
        raise UsageError, "cannot read #{options.in_file}: #{e.message}"
      end
    end
  end
end
