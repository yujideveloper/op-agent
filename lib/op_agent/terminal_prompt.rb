# frozen_string_literal: true

module OpAgent
  # Yes/no questions on the controlling terminal, worded like the official
  # CLI's: "[Y/n]", where an empty answer means yes. Without a terminal
  # there is nobody to ask, and the answer is nil.
  module TerminalPrompt
    module_function

    def confirm(question, tty_path: Client::TTY_PATH)
      File.open(tty_path, "r+") do |tty|
        tty.write("#{question} [Y/n] ")
        tty.flush
        answer = tty.gets
        tty.write("\n") if answer.nil?
        !answer.nil? && answer.strip.match?(/\A(?:y(?:es)?)?\z/i)
      end
    rescue SystemCallError
      nil
    end
  end
end
