# frozen_string_literal: true

# A stand-in for the official CLI used by the test suite.
#
# Tests generate a small launcher (see FakeOp.install) that sets
# FAKE_OP_STATE to a directory and loads this file, because the agent
# starts the CLI with a minimal environment.
#
# State directory files:
#   password        the password `signin --raw` accepts
#   tokens          session tokens currently accepted, one per line
#   secrets.json    reference => value
#   session_env     the variable that carries the token
#   expired_stderr  when present, any token is rejected with this stderr;
#                   a successful sign-in removes it
#   calls           one line per invocation: the argv without values
#   envs            one line per invocation: sorted environment names
#   version         output of --version
#   accounts.json   output of `account list --format=json`
#
# With a file session_env.ACCOUNT, that account has files of its own for
# session_env, tokens, secrets.json and expired_stderr, named the same way.

require "json"
require "io/console"
require "securerandom"

module FakeOpCli
  module_function

  def state(name)
    path = File.join(STATE_DIR, name)
    File.exist?(path) ? File.read(path) : nil
  end

  # The file of the account given with --account, when it has its own.
  def own(name)
    index = ARGV.index("--account")
    index && state("session_env.#{ARGV[index + 1]}") ? "#{name}.#{ARGV[index + 1]}" : name
  end

  def record
    File.open(File.join(STATE_DIR, "calls"), "a") do |f|
      f.puts(ARGV.map do |a|
        a.start_with?("op://") ? "REF" : a
      end.join(" "))
    end
    File.open(File.join(STATE_DIR, "envs"), "a") { |f| f.puts(ENV.keys.sort.join(",")) }
  end

  def session_valid?
    token = ENV.fetch(state(own("session_env")).to_s.strip, nil)
    return false if token.nil?
    return false if state(own("expired_stderr"))

    state(own("tokens")).to_s.split("\n").include?(token)
  end

  def fail_auth
    $stderr.write(state(own("expired_stderr")) || "[ERROR] 2026/01/01 00:00:00 You are not currently signed in.\n")
    exit 1
  end

  def signin
    tty = File.open("/dev/tty", "r+") # rubocop:disable Style/FileOpen
    # Echo is turned off before the prompt is written: a test types the
    # password as soon as it sees the prompt, which may otherwise arrive
    # while echo is still on.
    password = tty.noecho do |io|
      io.write("Enter the password: ")
      io.gets
    end.to_s.chomp
    tty.write("\n")
    unless password == state("password").to_s.strip
      $stderr.write("[ERROR] 2026/01/01 00:00:00 authentication failed\n")
      exit 1
    end
    token = SecureRandom.hex(20)
    File.open(File.join(STATE_DIR, own("tokens")), "a") { |f| f.puts(token) }
    # A new session ends a simulated expiry.
    File.delete(File.join(STATE_DIR, own("expired_stderr"))) if state(own("expired_stderr"))
    $stdout.write("#{token}\n")
    exit 0
  end

  def secrets
    JSON.parse(state(own("secrets.json")) || "{}")
  end

  def main
    record
    args = ARGV.dup
    args.delete_at(args.index("--account") + 1) if args.index("--account")
    args.delete("--account")

    case args
    in ["--version"] then puts(state("version") || "2.0.0-fake")
    in ["signin", "--raw"] then signin
    in ["signout"] then exit 0
    in ["account", "list", "--format=json"] then $stdout.write(state("accounts.json") || "[]\n")
    in ["whoami"] then session_valid? ? puts("fake user") : fail_auth
    in ["read", *rest]
      fail_auth unless session_valid?
      ref = rest.find { |a| a.start_with?("op://") }
      value = secrets[ref]
      if value.nil?
        $stderr.write("[ERROR] 2026/01/01 00:00:00 could not read secret #{ref}: not found\n")
        exit 1
      end
      $stdout.write(rest.include?("--no-newline") ? value : "#{value}\n")
    in ["inject"]
      fail_auth unless session_valid?
      template = $stdin.read
      $stdout.write(template.gsub(/\{\{\s*(op:\/\/[^\s}]+)\s*\}\}/) { secrets.fetch(Regexp.last_match(1)) })
    in ["sleep", seconds] then sleep(Float(seconds))
    in ["item" | "vault", *]
      fail_auth unless session_valid?
      $stdout.write("#{JSON.generate({ "args" => args })}\n")
    else
      $stderr.write("fake op: unsupported #{args.inspect}\n")
      exit 2
    end
  end
end

FakeOpCli.main
