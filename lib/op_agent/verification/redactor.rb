# frozen_string_literal: true

module OpAgent
  module Verification
    # Removes identifying values from CLI output before it is stored as a
    # test fixture.
    #
    # Literal values (account shorthand, sign-in address, any string given
    # on the command line) are replaced first, then common patterns:
    # email addresses, 1Password sign-in domains, 26-character IDs, UUIDs
    # and secret references.
    class Redactor
      PATTERNS = [
        [/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/, "<email>"],
        [/\b[A-Za-z0-9-]+\.1password\.(?:com|eu|ca)\b/, "<sign-in-address>"],
        [/\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/i, "<uuid>"],
        [/\b[a-z0-9]{26}\b/, "<id>"],
        [%r{op://[^\s"'`]+}, "<reference>"]
      ].freeze

      def initialize(literals)
        @literals = literals.compact.map(&:to_s).reject(&:empty?).uniq.sort_by { |s| -s.length }
      end

      def redact(text)
        result = text.dup.force_encoding(Encoding::UTF_8).scrub("?")
        @literals.each { |literal| result = result.gsub(literal, "<redacted>") }
        PATTERNS.each { |pattern, replacement| result = result.gsub(pattern, replacement) }
        result
      end
    end
  end
end
