# op-agent

A per-user agent for the [1Password CLI](https://developer.1password.com/docs/cli/), in the spirit of `ssh-agent`.

Sign in once, when a secret is first needed, and use `op` from any terminal, script or tool afterwards without `eval "$(op signin)"` or per-shell session variables.

- The agent starts on first use and stops only when asked; no service manager is needed.
- Authentication and vault access are delegated to the official CLI. op-agent has no cryptography of its own and never stores passwords, tokens or secrets on disk.
- One agent can serve several 1Password accounts, each with its own sign-in and lock.
- The same `op` commands work with two backends: the official Linux CLI with password sign-in, or the official Windows CLI with 1Password app integration from WSL.

> **Status:** pre-release. The Linux backend works with the official Linux CLI 2.5.1 on WSL2; an expired session is recognized from output observed with that version and the agent signs in again (see [docs/verification.md](docs/verification.md)). The Windows backend works with the official Windows CLI 2.43.0 from WSL2; one approval in the 1Password app covers later requests through the agent.

## How it works

```text
op (client) ──Unix socket──> op-agent (daemon) ──> official op / op.exe
```

- `bin/op` is a wrapper that sends allowlisted operations to the agent over a private Unix domain socket.
- When the Linux backend needs a session, the client runs the official `op signin --raw` on your terminal. Its stdout is a pipe handed over by the agent (`UNIXSocket#send_io`), so the session token goes straight to the agent and never passes through the client, your shell or your environment.
- The agent keeps the token in memory and passes it only to the official CLI processes it starts, through the session environment variable. It never appears in a command line.
- `op run` resolves secret references through the agent and then starts your command locally, so it runs in your directory, with your environment and terminal.

## Requirements

- Linux or WSL2
- Ruby 3.3 or later (standard library only)
- The official 1Password CLI, with your account added (`op account add`)

## Installation

op-agent uses only the Ruby standard library, so cloning the repository is all it takes:

```sh
git clone https://github.com/yujideveloper/op-agent.git ~/.local/share/op-agent
```

The wrapper must be found on `PATH` before the official CLI, so that every `op` command, from your shell, scripts and tools, goes through the agent. For example, add the repository's `bin` directory, which holds only `op` and `op-agent`, to the front of `PATH` in your login profile:

```sh
export PATH="$HOME/.local/share/op-agent/bin:$PATH"
```

Check in a new shell that `type -a op` lists the wrapper first. A directory such as `~/.local/bin` is not always searched before the official CLI: on some systems, including WSL distributions that put the inherited `PATH` first, `/usr/bin` comes earlier.

The official CLI itself is not looked up on `PATH`: its absolute path is the `executable` setting (see [Configuration](#configuration); `op-agent init` finds it for you). So the wrapper cannot call itself.

### Updating

Pull the repository, then restart the agent: a running agent keeps the code it started with, while `op` runs the new code.

```sh
git -C ~/.local/share/op-agent pull --ff-only
op-agent restart
```

## Configuration

`~/.config/op-agent/config.yml` (or the path in `OP_AGENT_CONFIG`). The file must not be writable by other users.

`op-agent init` writes it for you:

```sh
op-agent init --backend linux     # or: --backend windows
```

- The official CLI (`op` or `op.exe`) is looked up on `PATH`, skipping the op-agent wrapper; pass `--executable PATH` to choose one.
- For the Linux backend, the account and the session variable come from `op account list`, which needs no sign-in. With several accounts set up, pass `--account` with a shorthand, sign-in address, email or ID, or repeat it to use [several](#several-accounts). The session variable is set to `OP_SESSION_<user ID>`, the name observed with the official Linux CLI 2.5.1.
- An existing file is kept unless you pass `--force`.

Or write it by hand.

Linux backend:

```yaml
backend: linux
executable: /usr/bin/op
account: my
session_env: OP_SESSION_<identifier>
```

Windows backend (from WSL):

```yaml
backend: windows
executable: /mnt/c/path/to/op.exe
account: my  # optional
```

| Key | Default | Description |
| --- | --- | --- |
| `backend` | (required) | `linux` or `windows` |
| `executable` | (required) | Absolute path of the official CLI |
| `account` | (required for `linux`) | Account shorthand, sign-in address or ID, passed as `--account`. The official CLI takes no email here |
| `session_env` | (required for `linux`) | Name of the session variable the official CLI reads; see below |
| `accounts` | | Several accounts, instead of `account` and `session_env`; see below |
| `default_account` | (required with several `accounts`) | Label of the account used when a command chooses none |
| `runtime_dir` | `~/.local/state/op-agent/run` | Socket, process lock and saved lock state. The socket path `<runtime_dir>/agent.sock` must fit the system limit for Unix sockets (108 bytes on Linux) |
| `log_file` | `<runtime_dir>/../agent.log` | Log of the background agent, including why it could not start |
| `command_timeout` | `120` | Seconds per official CLI command |
| `auth_timeout` | `180` | Seconds to finish signing in |
| `request_timeout` | `10` | Seconds to send a request or wait for a busy agent |
| `start_timeout` | `10` | Seconds to wait for a starting agent |
| `max_frame_size` | `16777216` | Largest IPC message in bytes |

Changing the configuration requires `op-agent restart`.

### Several accounts

Give `op-agent init` each account to use, as `NAME` or `LABEL=NAME`, and the default one:

```sh
op-agent init --backend linux --account personal=my --account work=example.1password.com --default-account personal
```

- `NAME` is a shorthand, sign-in address, email or ID from `op account list`. Other accounts set up in the official CLI are left out.
- Without a label, the account's shorthand is used, or the first part of its sign-in address with the Windows CLI, which has no shorthands.
- To change an existing configuration, pass `--force` and every account again; other settings in the file are not kept.

It lists the accounts under `accounts`, in place of `account` and `session_env`:

```yaml
backend: linux
executable: /usr/bin/op
default_account: personal
accounts:
  - label: personal
    account: <user ID>
    session_env: OP_SESSION_<identifier>
  - label: work
    account: <user ID>
    session_env: OP_SESSION_<identifier>
```

- `label` is a name of your choice for `--account` and `OP_ACCOUNT`. It must not be a name of another account set up in the official CLI.
- `account` is any name the official CLI takes for `--account`. `op-agent init` writes the user ID, which no other account shares and which does not change.
- Each account needs its own `session_env` with the Linux backend; the Windows backend takes none.

### Session variable

The official CLI documents both `OP_SESSION` and `OP_SESSION_<identifier>`, and which one applies depends on the CLI version. op-agent sets only the variable you configure. To see the name your CLI uses without printing the token:

```sh
/usr/bin/op signin --account my | sed 's/=.*/=<redacted>/'
```

## Shell completion

Bash completion for `op` and `op-agent`, covering only the commands and options the wrapper accepts. Add this to `~/.bashrc`, after `PATH` is set:

```sh
eval "$(op-agent completion bash)"
```

It replaces the official CLI's completion for `op`. `--account` is completed with the labels in the configuration. Vault and item names are not completed, so pressing Tab never contacts the agent or the official CLI.

## Usage

```sh
op read 'op://Private/example/password'      # starts the agent and signs in if needed
op item get example --format json            # from any other terminal: no prompt
op run --env-file=.env -- bin/rails server

op-agent status    # running? locked?
op-agent unlock    # sign in now / clear an explicit lock
op-agent lock      # sign out of every account and refuse requests until unlocked
op-agent stop      # stop the agent (the next op command starts it again)
op-agent start | restart | serve
op-agent init --backend linux|windows   # write the configuration file
op-agent completion bash                # print the shell completion script
```

### Choosing an account

```sh
op read --account work 'op://Private/example/password'
OP_ACCOUNT=work op run --env-file=.env -- bin/rails server
op-agent unlock --account work
```

A command uses the account given with `--account`, or else `OP_ACCOUNT`, or else the default account (the only one, without `accounts`). The label works, and so does any shorthand, sign-in address, email or ID of the account; a name other than those in the configuration is looked up with `op account list`, which needs no sign-in. An account that is not configured, or a name that fits more than one, is refused. An empty value counts as none, except that `op-agent` refuses an empty `--account`.

| Command | Accounts |
| --- | --- |
| `op ...`, `op signin`, `op signout`, `op-agent unlock` | The one chosen as above |
| `op-agent lock`, `op-agent status` | Every account, whatever `OP_ACCOUNT` says; only one with `--account` |

- Accounts sign in, lock and run apart: one waiting for a sign-in does not hold up another.
- `op run` and `op inject` take every reference from the one account; a reference it does not have is an error and is not looked for elsewhere. `OP_ACCOUNT` in an env file is refused, as it would not choose the account. The command started by `op run` sees `OP_ACCOUNT` as it is in the environment.
- `op --version` does not depend on the account and ignores `OP_ACCOUNT`.

### Without a terminal

Without a terminal (for example from an editor or an AI agent):

- Linux backend: a request that needs a new sign-in fails and asks you to run `op-agent unlock` in a terminal.
- Windows backend: the 1Password app asks for approval on the desktop as usual, so an AI agent can use `op run` and you approve the request. While the app's authorization lasts, requests through the agent need no new approval.

### Supported commands

| Command | Notes |
| --- | --- |
| `op read REF` | `-n`, and `-o FILE [--file-mode MODE] [-f]` written by the wrapper as the official CLI does: it asks before overwriting a file (without a terminal, pass `-f`) and prints the file's path |
| `op item get` / `op item list` (`ls`) | Read-only options: `--vault`, `--fields`, `--otp`, `--include-archive`, `--categories`, `--tags`, `--long` |
| `op vault get` / `op vault list` (`ls`) | |
| `op inject` | Template from `-i FILE` or stdin; output to stdout or `-o FILE` written by the wrapper, as for `op read` |
| `op run [--no-masking] [--env-file FILE]... -- CMD` | See below |
| `op signin` / `op signout` | Unlock / lock the chosen account, as `op-agent unlock` / `op-agent lock --account` do |
| `op --version` | The official CLI's version; `op-agent version` shows op-agent's |

`--format`, `--iso-timestamps` and `--no-color` are accepted by `read`, `item` and `vault`.

`--account` is accepted by every command, before `--` for `op run`; see [Choosing an account](#choosing-an-account).

Everything else, including `--session`, `--config`, `--cache` and `--debug`, is refused. Use the official CLI directly for account setup and other commands.

### `op run`

- Output is masked as in the official CLI: the command's stdout and stderr are pipes, and resolved values are written as `<concealed by 1Password>`. Its stdin is left as it is. INT, QUIT, TERM and HUP are passed on to the command, except INT and QUIT while `op` is in the foreground of a terminal: Ctrl-C reaches the command directly there, and passing it on as well, as the official CLI does, would deliver it twice. If the reader of the output goes away, the command gets a broken pipe as it would without `op`.
- With `--no-masking`, the command replaces `op` and keeps the terminal and signals.
- Values that are exactly a secret reference (`op://...`) are resolved, from the environment and from env files. Env files override the environment and later files override earlier ones, as in the official CLI 2.43. A reference inside a longer value is an error.
- Env files are read as the official CLI 2.43 reads them, without sourcing them: `export`, `#` comments (also after a value), single quotes (`\'` and `\\` are escapes), double quotes (`\n`, `\"`, `\\` and `\$`), quoted values over several lines, and `$NAME`, `${NAME}` and `${NAME:-default}` in unquoted and double-quoted values. Names are looked up among the earlier keys of the same file, then in the environment. Other forms of `${...}` are errors.
- Without references, the account is checked only when `--account` is given. An `OP_ACCOUNT` that is not configured, which may be set for other tools, does not keep such a command from starting.
- The command starts only after every reference is resolved. `OP_SESSION*`, `OP_SERVICE_ACCOUNT_TOKEN`, `OP_CONNECT_TOKEN` and `OP_CONNECT_HOST` are never passed to it.

## Lock and lifecycle

- `op-agent lock` stops running operations, signs out the sessions and refuses requests, for every account or the one given with `--account`; `op signout` does so for the chosen account. The lock is saved in the runtime directory, so it survives `stop`, `restart` and reboots, and only a successful `op-agent unlock` clears it. With a single account it is an empty file `locked`, as in earlier versions. With several, it is `locks.json`, which holds the user IDs from `op account list` of the accounts locked; when the IDs cannot be found, the lock is saved as `locked`, which locks every account.
- With the Windows backend, locking the agent does not lock the 1Password app; lock the app to revoke its authorization.
- With the Windows backend, the app asks for approval again after its idle limit, after the agent restarts and after the terminal that started the agent is closed. Later requests share the new approval.
- The Linux session is not kept across agent restarts; the next request signs in again.

## Re-authentication

The official CLI signals an expired session only through its error message. op-agent recognizes it only when a rule for the exact CLI version, exit code and message exists in [`lib/op_agent/auth_error_rules.yml`](lib/op_agent/auth_error_rules.yml); then it signs in again and retries read operations once. Otherwise the original error is shown with a hint to run `op-agent unlock`. Rules must come from observed output, see [docs/verification.md](docs/verification.md).

## Security model

The trust boundary is your user account, as with `ssh-agent`, but the agent returns secrets, not signatures:

> **Any process running as your user, including AI coding agents and the dependencies of your tools, can read the secrets of the signed-in account through the agent while it is unlocked.**

Use a separate user, a separate environment or a restricted account if that is not acceptable.

- The runtime directory must be owned by you with mode 0700; the socket is 0600 and peers are checked with `getpeereid`. There is no TCP port and no fallback to a shared directory.
- Only allowlisted operations run, with an argv built by the agent and a minimal environment. Clients cannot choose the executable, its path or its environment.
- The log records only operation kinds, outcomes, durations and state changes, never arguments, references, output or tokens.
- Memory cannot be reliably cleared in Ruby, and op-agent does not protect against root, ptrace or swap. Core dumps of the agent are disabled where possible.

## Development

```sh
bundle install
bundle exec rspec      # uses a fake CLI; no real account is needed
bundle exec rubocop
```

Integration tests run the real `bin/op` and `bin/op-agent` against `spec/support/fake_op.rb`, including sign-in on a pseudo terminal.

### Native binaries (experimental)

[Spinel](https://github.com/matz/spinel) can compile `op` and `op-agent` into native binaries that need no Ruby. Keep the two side by side: `op` starts the `op-agent` next to it.

```sh
SPINEL=/path/to/spinel script/build-spinel           # writes tmp/spinel/op and tmp/spinel/op-agent
OP_AGENT_TEST_BIN_DIR=$PWD/tmp/spinel bundle exec rspec spec/integration
```

Or let Docker fetch and build the Spinel release pinned in `spinel.Dockerfile`, as CI does:

```sh
docker build -f spinel.Dockerfile --target test .         # build and test
docker build -f spinel.Dockerfile --output tmp/spinel .   # write the binaries
```

The binaries link against the glibc of the image's Debian release, bookworm: they need glibc 2.35 or later, as in Ubuntu 22.04 and Debian 12.

Each push to main also uploads the binaries built and tested by CI as artifacts of its [Spinel workflow run](https://github.com/yujideveloper/op-agent/actions/workflows/spinel.yml), one tarball for each architecture, with the licenses of op-agent and Spinel. Artifacts expire after 90 days, and downloading one needs a GitHub login. To fetch and check one with the GitHub CLI:

```sh
gh run download RUN_ID -R yujideveloper/op-agent -n op-agent-spinel-linux-x86_64   # or -arm64
gh attestation verify op-agent-spinel-linux-x86_64.tar.gz -R yujideveloper/op-agent
tar -xzf op-agent-spinel-linux-x86_64.tar.gz
```

`script/update-spinel [TAG]` moves `spinel.Dockerfile` to the latest Spinel release, or to the one given.

Known differences from running on CRuby:

- Ctrl-C prints `Interrupt (Interrupt)` instead of a backtrace. The exit status is the same.

## License

MIT. See [LICENSE](LICENSE).
