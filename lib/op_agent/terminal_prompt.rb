# frozen_string_literal: true

module OpAgent
  # Yes/no questions on the controlling terminal, like the official CLI's
  # confirmation prompts. Without a terminal there is nobody to ask, and
  # the answer is nil.
  module TerminalPrompt
    module_function

    def confirm(question, tty_path: Client::TTY_PATH)
      File.open(tty_path, "r+") do |tty|
        tty.write("#{question} [y/N] ")
        tty.flush
        answer = tty.gets
        tty.write("\n") if answer.nil?
        answer.to_s.strip.match?(/\Ay(?:es)?\z/i)
      end
    rescue SystemCallError
      nil
    end
  end
end
