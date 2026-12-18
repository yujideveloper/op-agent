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

### Adding authentication error rules

1. Save the observed output as a fixture in `spec/fixtures/cli/<cli-version>.yml`, in the format of `spec/fixtures/cli/synthetic/example.yml`, with every secret and identifier removed. Include samples that must *not* be classified as authentication errors.
2. Add the matching rules to `lib/op_agent/auth_error_rules.yml`.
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
