# Real-device verification

op-agent depends on behavior of the official CLI that its tests cannot observe, because the test suite uses a fake CLI. This document lists what has to be checked on a real system, and where the results go.

Never record passwords, session tokens, secret values, account names or item names. When a step involves a session variable, print its name only (`sed 's/=.*/=<redacted>/'`).

Record the versions used: OS, WSL, official Linux CLI, official Windows CLI and 1Password app.

## Linux backend

- [ ] `op signin --raw --account ACCOUNT` reads the password from the terminal while its stdout is a pipe, and writes exactly one token line to stdout.
- [ ] The session variable name (`OP_SESSION` or `OP_SESSION_<identifier>`) and the identifier format for the installed version. Set it as `session_env`.
- [ ] A command authenticates with only that variable set (no `--session`).
- [ ] Exit code and stderr for: not signed in, expired session (after 30 minutes idle), signed out, item not found, permission denied, network failure, cancelled sign-in.
- [ ] Behavior after `op signout`.
- [ ] `op read` and `op inject` byte output and exit codes through stdin/stdout.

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

Required before the Windows backend is considered complete:

- [x] `op.exe --version` runs from a process without `WSL_INTEROP`, including one started with `setsid` (checked with CLI 2.43.0).
- [ ] An authorization prompt from the 1Password app appears for a request from the background agent, and how long an approval lasts (per process, per agent, idle and absolute limits).
- [ ] Whether approvals are shared between repeated `op.exe` runs from the same agent. If every request needs a new approval, document that limitation or revisit the design within the official authorization model.
- [ ] Behavior when the approval is denied or times out, and whether a request without a terminal can trigger an approval prompt.
- [ ] Interop after the WSL session that started the agent has ended.

op-agent does not search `/run/WSL/` for interop sockets. That would only be considered if a safe way to identify the expected Windows user and session is confirmed.

## Platform behavior

- [ ] File descriptor passing, controlling terminal handling, `getpeereid`, daemonizing and `flock` behave on WSL2 as in the integration tests.
- [ ] The agent keeps running after the terminal that started it is closed, and is reachable from a new terminal.
