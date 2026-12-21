# frozen_string_literal: true

module OpAgent
  # The dotenv format of `op run --env-file`, as the official CLI 2.43
  # reads it. The file is parsed, never sourced or evaluated.
  #
  #   # comment
  #   export KEY=value          `export` is optional
  #   KEY = value # comment      unquoted: trimmed, ends at `#`;
  #                              \\, \$ and \# are escapes
  #   KEY='literal'              \' and \\ are the only escapes; no expansion
  #   KEY="text"                 \n, \", \\ and \$ are escapes
  #   KEY="first
  #   second"                    quoted values may span lines
  #
  # Unquoted and double-quoted values expand $NAME, ${NAME} and
  # ${NAME:-default}, which takes the default only when NAME is not
  # defined. NAME is looked up among the keys earlier in the same file,
  # then in +env+; anything else is empty. Other escapes are kept as
  # written, and other forms of ${...} are errors.
  module EnvFile
    NAME_CHAR = /[A-Za-z0-9_]/
    BLANK = [" ", "\t"].freeze
    WHITESPACE = [" ", "\t", "\n"].freeze
    SINGLE_QUOTED_ESCAPES = ["'", "\\"].freeze
    UNQUOTED_ESCAPES = ["\\", "$", "#"].freeze
    DOUBLE_QUOTED_ESCAPES = ["n", '"', "\\", "$"].freeze

    module_function

    def load(path, env: {})
      parse(File.binread(path), path, env: env)
    rescue SystemCallError => e
      raise UsageError, "cannot read env file #{path}: #{e.message}"
    end

    # Returns an Array of [key, value] pairs in file order.
    def parse(content, path = "env file", env: {})
      text = content.dup.force_encoding(Encoding::UTF_8)
      raise UsageError, "#{path}: not valid UTF-8" unless text.valid_encoding?
      raise UsageError, "#{path}: NUL bytes are not allowed" if text.include?("\0")

      Parser.new(text.gsub("\r\n", "\n"), path, env).parse
    end

    # A single pass over the text with a cursor.
    class Parser
      def initialize(text, path, env)
        @text = text
        @path = path
        @env = env
        @pos = 0
        @line = 1
        @vars = {}
      end

      def parse
        pairs = []
        while skip_blank_lines
          key = read_key
          next if key.nil?

          value = read_assignment
          @vars[key] = value
          pairs << [key, value]
        end
        pairs
      end

      private

      # Skips whitespace, blank lines and comment lines. Returns false at
      # the end of the text.
      def skip_blank_lines
        loop do
          advance while WHITESPACE.include?(peek)
          return false if peek.nil?
          return true unless peek == "#"

          advance until peek.nil? || peek == "\n"
        end
      end

      # Returns the key, or nil for a line holding only `export`.
      def read_key
        key = read_name
        error("expected a variable name") if key.empty?
        return key unless key == "export"

        error("export cannot be a variable name") if peek == "="

        skip_blank
        return nil if line_end?

        key = read_name
        error("expected a variable name") if key.empty?
        key
      end

      def read_assignment
        skip_blank
        error("expected '='") unless peek == "="
        advance
        skip_blank
        value = case peek
                when "'" then read_single_quoted
                when '"' then read_double_quoted
                else read_unquoted
                end
        finish_line
        value
      end

      def read_single_quoted
        start_line = @line
        advance
        value = +""
        loop do
          char = advance
          error("missing closing '", line: start_line) if char.nil?
          return value if char == "'"

          value << (char == "\\" && SINGLE_QUOTED_ESCAPES.include?(peek) ? advance : char)
        end
      end

      def read_double_quoted
        start_line = @line
        advance
        value = +""
        loop do
          char = peek
          error('missing closing "', line: start_line) if char.nil?
          if char == '"'
            advance
            return value
          end

          value << read_double_quoted_char
        end
      end

      def read_double_quoted_char
        char = advance
        return expand(quoted: true) if char == "$"
        return char unless char == "\\"

        case peek
        when "n" then advance && "\n"
        when '"', "\\", "$" then advance
        else "\\"
        end
      end

      def read_unquoted
        value = +""
        until line_end? || peek == "#"
          char = advance
          value << if char == "$"
                     expand(quoted: false)
                   elsif char == "\\" && UNQUOTED_ESCAPES.include?(peek)
                     advance
                   else
                     char
                   end
        end
        value.sub(/[ \t]+\z/, "")
      end

      # Expands what follows a `$`.
      def expand(quoted:)
        if peek == "{"
          advance
          expand_braced(quoted)
        elsif peek&.match?(NAME_CHAR)
          lookup(read_name).to_s
        else
          "$"
        end
      end

      def expand_braced(quoted)
        name = read_name
        if peek == "}"
          advance
          return lookup(name).to_s
        end
        error("unsupported expansion; only ${NAME} and ${NAME:-default} are read") unless @text[@pos, 2] == ":-"

        @pos += 2
        default = read_default(quoted)
        value = lookup(name)
        value.nil? ? default : value
      end

      def read_default(quoted)
        default = +""
        loop do
          char = advance
          error("missing '}'") if char.nil? || char == "\n"
          return default if char == "}"

          error("whitespace in ${NAME:-default} is not supported") if BLANK.include?(char)

          default << default_char(char, quoted)
        end
      end

      def default_char(char, quoted)
        return expand(quoted: quoted) if char == "$"
        return char unless char == "\\"

        escapes = quoted ? DOUBLE_QUOTED_ESCAPES : UNQUOTED_ESCAPES
        return "\\" unless escapes.include?(peek)

        escaped = advance
        escaped == "n" && quoted ? "\n" : escaped
      end

      def lookup(name)
        return "" if name.empty?

        @vars.fetch(name) { @env[name] }
      end

      def finish_line
        skip_blank
        skip_to_line_end if peek == "#"
        error("unexpected character #{peek.inspect} after the value") unless line_end?
      end

      def skip_to_line_end
        advance until line_end?
      end

      def read_name
        start = @pos
        advance while peek&.match?(NAME_CHAR)
        @text[start...@pos]
      end

      def skip_blank
        advance while BLANK.include?(peek)
      end

      def line_end?
        peek.nil? || peek == "\n"
      end

      def peek
        @text[@pos]
      end

      def advance
        char = @text[@pos]
        return nil if char.nil?

        @pos += 1
        @line += 1 if char == "\n"
        char
      end

      def error(message, line: @line)
        raise UsageError, "#{@path}:#{line}: #{message}"
      end
    end
  end
end
