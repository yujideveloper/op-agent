# Real-device verification

op-agent depends on behavior of the official CLI that its tests cannot observe, because the test suite uses a fake CLI. This document lists what has to be checked on a real system, and where the results go.

Never record passwords, session tokens, secret values, account names or item names. When a step involves a session variable, print its name only (`sed 's/=.*/=<redacted>/'`).

Record the versions used: OS, WSL, official Linux CLI, official Windows CLI and 1Password app.

## Linux backend

Checked with the official Linux CLI 2.5.1 on WSL2:

- [x] `op signin --raw --account ACCOUNT` reads the password from the terminal while its stdout is a pipe, and writes exactly one token line to stdout.
- [x] The session variable is `OP_SESSION_<identifier>` and commands authenticate with only that variable set (no `--session`).
- [x] A second terminal uses the session without signing in again.
- [x] `lock`, then `stop`, keeps the agent locked after a lazy restart, and `unlock` asks for the password.
- [x] Exit code and stderr without a session and with an invalid session token, for every command the agent runs, and for missing vaults and items (`spec/fixtures/cli/2.5.1.yml`).
- [x] Exit code and stderr of an expired session (after 35 minutes idle): the same messages as a missing session.
- [x] After 43 minutes idle, `op vault list` on a terminal recognized the expired session, asked for the password and retried the read once.
- [x] After 39 minutes idle, `setsid -w bin/op vault list` (no controlling terminal) failed with `AUTH_REQUIRED` and the `op-agent unlock` hint, without prompting.

Not checked yet, and not needed for the Linux backend to work:

- [ ] Output for permission denied, network failure and cancelled sign-in. Output without a matching rule is never treated as an authentication error: the original error is shown, with the `op-agent unlock` hint. A wrong password and a sign-in cancelled with Ctrl-C are covered by the integration tests.

### Procedure

Run these from the repository root. Replace `my` with your account shorthand.

1. Find the session variable name without printing the token:

   ```sh
   /usr/bin/op signin --account my | sed 's/=.*/=<redacted>/'
   ```

2. Create `~/.config/op-agent/config.yml` with `backend: linux`, `executable`, `account` and the `session_env` found above, then `chmod 600` it.
3. Sign in and use the agent from two terminals:

   ```sh
   bin/op-agent unlock        # terminal 1: password prompt of the official CLI
   bin/op vault list          # terminal 2: no prompt
   ```

4. Check that the lock survives a restart:

   ```sh
   bin/op-agent lock && bin/op-agent stop
   bin/op vault list          # must fail with LOCKED
   bin/op-agent unlock        # must ask for the password
   ```

5. Capture error output. The script stores exit codes and stderr with identifying values replaced, never stdout:

   ```sh
   script/capture-cli-errors                  # writes tmp/cli-capture/<version>.yml
   ```

   Pass `--redact TEXT` for anything else that must not be stored. Review the file before using it.
6. Leave the agent idle for more than 30 minutes, then capture the expired session:

   ```sh
   script/capture-cli-errors --expired        # writes tmp/cli-capture/<version>-expired.yml
   ```

### Adding authentication error rules

1. Merge the reviewed captures into `spec/fixtures/cli/<cli-version>.yml`, in the format of `spec/fixtures/cli/synthetic/example.yml`, and set `expected` for each sample. Keep samples that must *not* be classified as authentication errors.
2. Add the matching rules to `lib/op_agent/auth_error_rules.yml` and to the fixture's `rules`.
3. Run `bundle exec rspec spec/auth_error_classifier_spec.rb`.

Rules apply only to the exact CLI version they were observed with; any other version reports errors as they are.

## Windows backend

Checked with the official Windows CLI 2.43.0 from WSL2:

- [x] `op.exe --version` runs from a process without `WSL_INTEROP`, including one started with `setsid` and from the daemonized agent.
- [x] A request through the background agent makes the 1Password app ask for approval.
- [x] Approvals are shared: after one approval, later requests through the agent, from the same and from another terminal, ran without a prompt, although every request starts a new `op.exe` process.
- [x] Denying the prompt: `[ERROR] ... authorization prompt dismissed, please try again`, exit code 1, after about 2 seconds.
- [x] Leaving the prompt unanswered: `[ERROR] ... authorization timeout`, exit code 1, after about 60 seconds (before the agent's `command_timeout`).
- [x] A request without a controlling terminal (`setsid -w bin/op vault list`) also makes the app ask for approval. This is intended: AI agents and editors can use `op run` and approve on the desktop.
- [x] An approval expires after the app's idle limit: a request after 17 minutes without requests asked for approval again.
- [x] `op run --no-masking` from a process without a controlling terminal (an AI coding agent's shell) injected a value byte for byte identical to `op.exe read --no-newline` run directly (compared by length and SHA-256). No approval was asked: the approval given to `unlock` 7 minutes earlier still applied.
- [x] Closing the terminal that started the agent: the agent and interop keep working, but the next request asks for approval again. After that one approval, requests from the same and from other terminals are shared again.
- [x] `lock` refuses requests, the lock survives `stop` and a lazy restart, and `unlock` runs a read through the app and clears the lock. After the restart, `unlock` asked for approval again.

Not checked yet, and not needed for the Windows backend to work:

- [ ] The absolute limit of an approval (12 hours according to the official documentation). op-agent does not depend on it: when an approval has expired, the app asks again, as observed after the idle limit.

op-agent does not search `/run/WSL/` for interop sockets. That would only be considered if a safe way to identify the expected Windows user and session is confirmed.

## Several accounts

Checked with one account set up in each CLI, without signing in unless noted:

- [x] The Linux CLI 2.5.1 takes the shorthand, the sign-in address with or without `https://`, the account ID and the user ID for `--account`, and refuses the email (`found no accounts for filter`). `op signin --raw` takes the user ID and refuses the email too.
- [x] The Windows CLI 2.44.0 takes the user ID for `--account` (`op.exe vault list`, approved in the app) and refuses the email in the same way.
- [x] `op account list --format=json` needs no sign-in with either CLI. The Linux CLI 2.5.1 reports `shorthand` and an address with `https://`; the Windows CLI 2.44.0 reports no `shorthand` and an address without `https://`.

Not checked yet, as they need two accounts:

- [ ] Linux: each account signs in on its own, with the session variable `OP_SESSION_<user ID>`, and signing out of one leaves the other signed in.
- [ ] Windows: whether the app's approval of one account covers the other.
- [ ] Both: the same reference in two accounts gives each account's own value.
- [ ] Both: `lock`, `unlock`, `stop` and a lazy restart affect only the account they name.

### Procedure

Use a separate configuration and runtime directory, so that the agent in use is left alone. Replace the names with those of your accounts, and use a vault and an item with the same names but different values in both.

1. Write the configuration and add a `runtime_dir` of its own:

   ```sh
   export OP_AGENT_CONFIG=~/.config/op-agent/two-accounts.yml
   bin/op-agent init --backend linux --account a=NAME --account b=NAME --default-account a
   echo 'runtime_dir: ~/.local/state/op-agent-two/run' >> "$OP_AGENT_CONFIG"
   ```

2. Sign in to one account, then the other. `status` must show each on its own:

   ```sh
   bin/op-agent unlock --account a && bin/op-agent status
   bin/op-agent unlock --account b && bin/op-agent status
   ```

3. Compare the values without printing them. The two hashes must differ:

   ```sh
   bin/op read -n --account a op://VAULT/ITEM/password | sha256sum
   bin/op read -n --account b op://VAULT/ITEM/password | sha256sum
   ```

4. Lock one account. Only that one may be refused, also after a restart:

   ```sh
   bin/op-agent lock --account b
   bin/op vault list --account a > /dev/null && echo 'a works'
   bin/op vault list --account b              # must fail with LOCKED
   bin/op-agent restart && bin/op-agent status
   ```

5. Stop the agent, then remove the configuration and the runtime directory:

   ```sh
   bin/op-agent stop
   ```

## Platform behavior

- [x] File descriptor passing, controlling terminal handling, `getpeereid`, daemonizing and `flock` behave on WSL2 as in the integration tests: the whole test suite, including the integration tests, passes on WSL2, and sign-in and lazy start work there with the official Linux CLI.
- [x] The agent keeps running after the terminal that started it is closed, and is reachable from a new terminal (checked with the Windows backend).
