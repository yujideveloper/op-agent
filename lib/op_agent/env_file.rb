# frozen_string_literal: true

module OpAgent
  # A deliberately small dotenv parser for `op run --env-file`.
  #
  # Supported:
  #
  #   # comment
  #   KEY=value
  #   KEY='single quoted, taken literally'
  #   KEY="double quoted, without escapes or expansion"
  #
  # Anything that other dotenv implementations might interpret differently
  # (expansion, command substitution, escapes, multi-line values, inline
  # comments, `export`) is rejected instead of being guessed. The file is
  # never sourced or evaluated.
  module EnvFile
    KEY_PATTERN = /\A[A-Za-z_][A-Za-z0-9_]*\z/
    UNQUOTED_FORBIDDEN = /[\s"'`$\\]/

    module_function

    def load(path)
      parse(File.binread(path), path)
    rescue SystemCallError => e
      raise UsageError, "cannot read env file #{path}: #{e.message}"
    end

    # Returns an Array of [key, value] pairs in file order.
    def parse(content, path = "env file")
      text = content.dup.force_encoding(Encoding::UTF_8)
      raise UsageError, "#{path}: not valid UTF-8" unless text.valid_encoding?
      raise UsageError, "#{path}: NUL bytes are not allowed" if text.include?("\0")

      text.split("\n", -1).each_with_index.filter_map do |raw, index|
        parse_line(raw.delete_suffix("\r"), "#{path}:#{index + 1}")
      end
    end

    def parse_line(line, location)
      stripped = line.strip
      return nil if stripped.empty? || stripped.start_with?("#")

      key, value = stripped.split("=", 2)
      raise UsageError, "#{location}: expected KEY=VALUE" if value.nil?
      raise UsageError, "#{location}: invalid variable name" unless key.match?(KEY_PATTERN)

      [key, parse_value(value, location)]
    end

    def parse_value(value, location)
      case value[0]
      when "'" then quoted(value, "'", location)
      when '"'
        inner = quoted(value, '"', location)
        raise UsageError, "#{location}: escapes and expansion are not supported" if inner.match?(/[\\$`]/)

        inner
      else
        if value.match?(UNQUOTED_FORBIDDEN)
          raise UsageError, "#{location}: unquoted values must not contain spaces, quotes, '$', '`' or '\\'"
        end

        value
      end
    end

    def quoted(value, quote, location)
      return value[1...-1] if value.length >= 2 && value.end_with?(quote) && !value[1...-1].include?(quote)

      raise UsageError, "#{location}: unsupported quoting (multi-line values and trailing text are not supported)"
    end
  end
end
