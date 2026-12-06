# pm3

`pm3` is a small, language-agnostic process manager with **built-in log
rotation**, written in [MoonBit](https://www.moonbitlang.com/). It is inspired
by [PM2](https://pm2.keymetrics.io/) and by the
[`pm2-logrotate`](https://github.com/keymetrics/pm2-logrotate) module, but it
manages *any* background service — a shell script, a Python worker, a Go
daemon, a Node app — not just JavaScript runtimes.

```
pm3 start ./worker.sh --name worker
pm3 start ./worker.py --interpreter python3 --name py-worker --cwd /srv/app
pm3 list
pm3 logs worker
pm3 stop worker
```

## Highlights

- **Any executable.** `pm3` supervises an arbitrary command line, and resolves
  interpreters the way PM2 does — `.js` through node, `.py` through python,
  binaries directly — with `--interpreter` and `--interpreter-args` to pin
  either. See [Interpreters](#interpreters).
- **Crash recovery.** Automatic restarts with `min_uptime` / unstable-restart
  tracking, restart budgets, restart delays, `stop_exit_codes`,
  `max_memory_restart` and `--cron-restart` (a five-field pattern that restarts
  the app in place at that time, measured against PM2 7.1.3: the pid changes,
  `restarts` grows, the record stays `online` under the same `pm_id`).
- **PM2's look.** `list`, `describe` and `logs` use PM2's colors, table
  borders, log prefixes and `--help` layout, so the two tools read the same —
  see [Terminal colors](#terminal-colors).
- **Built-in, optimized log rotation.** No external module, no `logrotate`
  cron job. Rotation is an O(1) `rename` + reopen performed by the daemon that
  owns the file descriptors — see [Log rotation](#log-rotation).
- **Background gzip.** Rotated files are compressed asynchronously, so a
  multi-gigabyte log never blocks a worker.
- **A real daemon.** The CLI talks to a detached supervisor over a loopback
  socket; the daemon owns child stdout/stderr pipes and keeps running after the
  terminal closes.
- **Single static binary.** One executable provides both the client and the
  daemon (`pm3 daemon` is the internal entry point).

## Install

```sh
# npm, pnpm, yarn or bun. The launcher downloads the native binary for this
# platform on first run; nothing is downloaded at install time.
npm install -g @tomasko/pm3

# From the MoonBit package registry, if the MoonBit toolchain is already
# installed. Builds from source and installs `pm3` to ~/.moon/bin.
moon install kupas/pm3/cmd/pm3

# Install script, no Node.js required.
curl -LsSf https://raw.githubusercontent.com/tomasky/pm3/master/install.sh | bash

# Or build from source, see below.
```

The Linux builds are linked **statically against musl**, so one binary runs on
any distribution regardless of its glibc version.

| Platform | Release asset |
| --- | --- |
| Linux x86-64 | `pm3-linux-x86_64` (static) |
| Linux arm64 | `pm3-linux-aarch64` (static) |
| macOS Apple silicon | `pm3-darwin-aarch64` |

The npm package ships a launcher rather than the binary, and deliberately
**declares no `postinstall`**. Since npm 12 dependency install scripts are
blocked unless the user opts in, and pnpm 12 fails a *project* install outright
with `ERR_PNPM_IGNORED_BUILDS` when a dependency declares one:

```console
$ pnpm add @tomasko/pm3
Error: ERR_PNPM_IGNORED_BUILDS
  × adding a new package
  ╰─▶ Ignored build scripts: @tomasko/pm3@0.1.1
```

Downloading lazily from the launcher works under npm, pnpm, yarn, bun, `npx`
and `--ignore-scripts`, because it is an ordinary command rather than an
install hook. See [`npmjs/README.md`](npmjs/README.md) for the environment
variables that redirect the download (`PM3_DOWNLOAD_BASE`, `PM3_BINARY`, …).

The install script takes `--version`, `--install-dir` and `--no-verify`, and
verifies the published SHA-256 before installing.

## Build

```sh
moon build --target native --release
# the binary is at _build/native/release/build/cmd/pm3/pm3.exe
```

Copy it somewhere on `$PATH` as `pm3`. During development the debug build
works too:

```sh
moon build --target native
./_build/native/debug/build/cmd/pm3/pm3.exe list
```

### Static Linux build

### Tests

```
moon test --target native            # unit and whitebox tests
./scripts/e2e.sh --build             # every end-to-end suite against one build
```

`scripts/e2e.sh` runs the suites in `scripts/test-*.sh` against a single release
binary and reports which one broke; each script still takes a binary path and
runs on its own while working on it. The suites are the things no in-process
assertion can see: two clients racing to start a daemon, `doctor --fix` ending
the orphan's processes, a flood of connections against the daemon's memory cap,
and the state directory handing the token only to its owner, and an app that forks a
worker and lets its root exit still being stopped by `pm3 stop`.

The suites, by what they hold:

| group | suites |
| --- | --- |
| one daemon, one start | `concurrent-start`, `start-window`, `silent-daemon`, `control-lockout`, `connection-flood` |
| lifecycle under load | `concurrent-lifecycle`, `internal-restart-race`, `kill-under-load`, `restart-storm`, `stop-idempotent`, `stop-exit-codes`, `halt-budget` |
| the daemon's bookkeeping | `orphan-reaping`, `doctor-orphan`, `daemonizing-app`, `resurrect-missing`, `update-partial` |
| supervision settings | `cron-restart`, `lifecycle-options`, `memory-restart`, `memory-budget`, `start-window` |
| more than one target | `multi-target` |
| the state directory | `state-permissions`, `state-dir-security`, `doctor-permissions`, `token-lifetime`, `dump-atomic`, `dump-forward-compat` |
| the process list | `many-apps`, `long-names`, `memory-restart`, `memory-budget` |
| logs | `logs-tail`, `cron-rotate`, `compress-atomicity`, `disk-full`, `out-file-warnings` |

Each script carries, at the top, the measurement that produced it and what each half of it is
for — starting with the number that was wrong before the fix. A suite whose reason is not in
its header is a suite nobody will dare change.

They share `scripts/lib.sh`. Its `wait_until` is what keeps them honest: a fixed
`sleep 1` after an action is wrong in both directions at once — too slow on an
idle machine, a flake on a loaded one. Polling the condition at 50 ms also covers
the case a `sleep` cannot express: `daemon_count` is 2 before the second daemon
has published `daemon.port`, so "started" and "serving" are two different waits.

`scripts/build-linux-static.sh` produces a fully static binary with musl, which
is what the release workflow publishes. A glibc build records the build
machine's symbol versions, so a binary built on a new runner refuses to start
on an older distribution (`GLIBC_2.38 not found`); linking against musl
statically removes that entire class of problem.

```sh
sudo apt-get install musl-tools
./scripts/build-linux-static.sh dist/pm3-linux-x86_64
```

Run the unit tests with:

```sh
moon test --target native
```

## Releases

`.github/workflows/release.yml` builds one binary per target on its own runner
(MoonBit's native backend compiles through the system C compiler, so it is not
cross-compiled), smoke-tests it, and attaches the binary plus a `.sha256` to a
GitHub Release — two assets per target, no archive, because both installers
fetch the bare binary and set the mode themselves. It then publishes
`@tomasko/pm3` to npm, after the release exists, so the asset is there for the
first user to pull. Pushing a tag is the whole trigger:

```sh
git tag v0.1.1 && git push origin v0.1.1
```

The npm job is skipped when `NPM_TOKEN` is not configured, so a fork can still
cut releases.

## Quick start

```sh
# Start a service. The name defaults to the script's basename ("worker").
pm3 start ./worker.sh

# Run a non-executable script through an interpreter.
pm3 start ./jobs/digest.py --interpreter python3 --name digest

# The extension already picks the interpreter (.js -> node); arguments for
# the interpreter itself go before the script, as PM2 places them.
pm3 start ./app.js --interpreter-args "--trace-warnings --max-old-space-size=512"

# Pass arguments to the managed process after `--`.
pm3 start ./server --name api -- --port 8080

# Environment variables.
pm3 start ./server --name api -e PORT=8080 -e LOG_LEVEL=info

# Inspect it. The columns are PM2's — id, name, namespace, version, mode, pid,
# uptime, restarts (↺), status, cpu, mem, user, watching — and the footer
# totals the running processes.
pm3 list
# ┌────┬────────┬───────────┬─────────┬──────┬──────┬────────┬───┬────────┬───────┬────────┬──────┬──────────┐
# │ id │ name   │ namespace │ version │ mode │ pid  │ uptime │ ↺ │ status │ cpu   │ mem    │ user │ watching │
# ├────┼────────┼───────────┼─────────┼──────┼──────┼────────┼───┼────────┼───────┼────────┼──────┼──────────┤
# │ 0  │ digest │ default   │ N/A     │ fork │ 4242 │ 6s     │ 0 │ online │ 86.9% │ 11.3mb │ root │ disabled │
# │ 1  │ worker │ default   │ 2.5.1   │ fork │ 4243 │ 6s     │ 0 │ online │ 0%    │ 2.0mb  │ root │ disabled │
# └────┴────────┴───────────┴─────────┴──────┴──────┴────────┴───┴────────┴───────┴────────┴──────┴──────────┘
#
# 2/2 online   total cpu 86.9%   total mem 13.3mb

pm3 describe api
#  Describing process with id 0 - name digest
# ┌────────────────────┬───────────────────────────────────┐
# │ pm_id              │ 0                                 │
# │ name               │ digest                            │
# │ status             │ online                            │
# │ pid                │ 21557                             │
# │ command            │ python3 ./digest.py               │
# │ cwd                │ <inherited>                       │
# │ out log            │ /root/.pm3/logs/digest-out.log    │
# │ memory             │ 11.3mb                            │
# │ cpu                │ 86.9%                             │
# └────────────────────┴───────────────────────────────────┘

pm3 logs digest

# Stop it, remove it.
pm3 stop api
pm3 delete api
```

Or declare the services in a `pm3.toml` and bring them all up at once —
see [Application config](#application-config).

```sh
pm3 start                 # reads ./pm3.toml
pm3 config apps           # show what that would start
```

## Configuration

pm3 reads **TOML and JSON only**. Anything else — YAML, INI, a `.js` file —
is refused with an error rather than ignored.

There are two things to configure, and they live in the same file format:

| | What it describes | Where pm3 looks |
| --- | --- | --- |
| **Applications** | Which processes to run, and how | `$PM3_CONFIG`, then `./pm3.toml`, `./pm3.json`, then the global file |
| **Log rotation** | The rotation policy, shared by every process | the global file only |

The global file is `$PM3_HOME/config.toml` (or `config.json`) — by default
`~/.pm3/config.toml`. It is global because the daemon is: one supervisor owns
every process on the machine, so one rotation policy applies to all of them.
A legacy `~/.pm3/logrotate.json` is still read.

`pm3 config` prints the global file and its contents, `pm3 config init toml`
(or `json`) creates one seeded with the current policy, and `pm3 config apps`
prints the app list pm3 would start.

### Application config

This is the pm3 equivalent of PM2's `ecosystem.config.js`: a project checks in
`pm3.toml`, and `pm3 start` brings the whole thing up.

```toml
# pm3.toml
[defaults]                    # optional, applied to every app below
max_restarts = 16
max_memory_restart = "200M"

[[app]]
name = "worker"
script = "./worker.py"
interpreter = "python3"
args = ["--verbose"]
env = { PORT = "8080", LOG_LEVEL = "info" }

[[app]]
name = "api"
script = "./bin/server"
max_memory_restart = "1G"        # overrides the default for this app only
stop_exit_codes = [0, 2]
```

The same document in JSON:

```json
{
  "defaults": { "max_restarts": 16 },
  "app": [
    { "name": "worker", "script": "./worker.py", "interpreter": "python3" }
  ]
}
```

Every `start` option has a config key of the same name:

| Key | Type |
| --- | --- |
| `name` | string (default: the script's basename without its extension) |
| `script` | string, required |
| `namespace` | string (default `default`); `pm3 stop\|restart\|delete <namespace>` acts on all of its apps |
| `args` | array of strings |
| `interpreter` | string (`exec_interpreter` is accepted as PM2's alias) |
| `interpreter_args` | string (split on whitespace) or array; PM2's `node_args` and `interpreterArgs` are accepted too |
| `cwd` | string (default: the config file's directory) |
| `env` | table of scalars |
| `autorestart` | bool |
| `max_restarts`, `restart_delay`, `min_uptime`, `kill_timeout` | integer |
| `max_memory_restart` | size (`"200M"`, `"1G"`, or bytes) |
| `kill_signal` | string |
| `stop_exit_codes` | array of integers |
| `cron_restart` | string, a five-field cron pattern (`"0 3 * * *"`); a pattern that cannot fire is an error here and at `--cron-restart`, the way `pm2 start` refuses it |
| `merge_logs` | bool |
| `out_log`, `err_log` | string |
| `log_date_format` | string |

An unknown key is an error, not a shrug — a misspelled `max_memory_restart`
fails immediately instead of silently leaving the limit off.

Two writers were the exceptions, and both wrote a file that carries a secret:
rotated `.gz` logs and the `dump.json.corrupt` copy were `0644` while the files
they were made from were `0600` — the rule held for the file that is thrown away
and not for the one that survives. `scripts/test-state-permissions.sh` now walks
both paths, because it only ever looked at the live files.

That check first failed in the full suite and passed alone, 3 of 3, because it slept
a fixed 2s after `reloadLogs` and then looked for the `.gz` — while compression is
queued in the daemon, so under the suite's load the archive was not there yet and the
mode read as empty. It polls with a bound now. The same mistake as the child count
above, in the harness this time: a fixed wait against work that is queued.

A rotated archive is written the same way: the bytes go to `<log>.log.gz.tmp` and
the `.gz` name appears by rename, so a name on disk is never a promise about bytes
that are still arriving. Measured before this: a daemon frozen mid-stream left a
556KB `.gz` that `gzip -t` rejects — and `prune` counted it as one of `retain`, so
a partial file could push a good archive out of the same window it was born in. A
`.gz.tmp` is swept at the next start, because only a dead daemon leaves one.

`config.toml` is the one file here whose mode pm3 does not own. It carries the
rotation policy and no secret, and it may be a file the user placed somewhere on
purpose (`--config /etc/pm3.toml`, `0640` on a shared host), so a save leaves the
mode it found and only a file pm3 creates is `0600`.

`max_restarts` counts *unstable* restarts: a run longer than `min_uptime` resets
the count, so an app that restarts after a healthy run is never errored by the
budget. `max_restarts = 0` means no restarts at all — the first exit errors the app
out — which is PM2's reading of the same number.

**Paths are resolved against the config file, not the working directory.**
A checked-in `pm3.toml` therefore behaves the same whether pm3 is run from the
repository root, a subdirectory, or a cron job. `cwd` defaults to the config
file's directory for the same reason.

A `script` with a slash in it, or one that names a file next to the config, is
a path. A bare name that is not a file — `sh`, `python3`, `go` — is left alone
and looked up on `PATH`, exactly as `pm3 start sh` would.

```sh
pm3 start                  # ./pm3.toml, or the global file
pm3 start --config prod.toml
pm3 start pm3.json         # a positional .toml/.json is a config file
pm3 config apps            # show what that would start, and validate the file
```

Apps that are already online are left running, so re-running `pm3 start` after
adding one app to the file is not disruptive; everything else is started, and
a failure in one app does not abort the rest of the file.

> `pm3 start <script> ...` is unchanged: a single script is still started
directly, and options after the script are passed to the program, so
`pm3 start sh -c 'echo hi'` works. Use `--config` when the ambiguity matters.

A single script is resolved against the directory the command was run in, the
way PM2 resolves it in the CLI — the daemon's working directory is never
consulted. `pm3 start app.js` therefore records `/here/app.js` and runs in
`/here` whether or not the daemon happens to live there, and the saved record
keeps working after `pm3 update` restarts the daemon from somewhere else.
A bare name that is no file at all is still left for the daemon: it may be a
managed process (`pm3 start worker`) or a command looked up on `PATH`.

## Interpreters

PM2 never runs a script naked unless the file is a real executable, and pm3
makes the same decisions:

1. An explicit `--interpreter <cmd>` (or `interpreter = "..."` in a config
   file) wins.
2. Otherwise the extension picks the interpreter, from PM2's map: `.js` →
   node, `.py` → python, `.sh` → bash, `.rb` → ruby, `.php` → php, `.pl` →
   perl, `.coffee` → coffee, `.ls` → lsc, `.ts` / `.tsx` → bun.
3. Otherwise a **binary** runs directly (shown as `<none>` in
   `pm3 describe`), and any other file — a text file with no extension — is
   handed to `node`, the way PM2 falls back to its own runtime.

A missing interpreter fails the way PM2 reports it, rather than crashing:

```console
$ pm3 start ./worker.rb
Interpreter ruby is NOT AVAILABLE in PATH. (type 'which ruby' to double check.)
```

Arguments meant for the interpreter itself are passed with
`--interpreter-args` (`--node-args` is PM2's alias; both are accepted in
config files, under `interpreter_args`, `node_args` or `interpreterArgs`):

```sh
pm3 start ./app.js --interpreter-args "--trace-warnings --max-old-space-size=512"
```

```toml
interpreter_args = "--trace-warnings --max-old-space-size=512"   # split like a shell
interpreter_args = ["--trace-warnings", "--max-old-space-size=512"]
```

The string form is split on whitespace, with single and double quotes grouping
a run of spaces into one argument; the array form is taken as is. The arguments
are placed before the script — `node --trace-warnings app.js` — so they reach
`process.execArgv`. `pm3 describe` shows them in the command it prints.

Python interpreters additionally get `PYTHONUNBUFFERED=1`, so their output
appears in the logs as it is written instead of at exit, and a machine whose
`python` does not exist falls back to `python3`. PM2's `exec_interpreter` is
accepted as an alias of `interpreter`.

`pm3 start <name>` for a process that is already known brings it back up from
its **saved launch specification**, the way `pm2 start <name>` does: the
interpreter and arguments it was created with are reused, rather than `name`
being taken as a script path. `pm3 start all` does the same for every process
in the list, the way `pm2 start all` does.

## Commands

| Command | Description |
| --- | --- |
| `pm3 start <script> [options] [-- args...]` | Start and supervise a process |
| `pm3 start [--config <file>]` | Start every app a config file declares |
| `pm3 list` (aliases `ls`, `ps`, `status`) | Table of managed processes with PM2's columns, plus running/total counts and total CPU and memory |
| `pm3 describe <name\|id>…` (aliases `desc`, `info`, `show`) | Full configuration and runtime state for every name given; a name that matches nothing is exit 1 and is named |
| `pm3 stop [name\|id\|namespace\|all]` | Stop one process, a whole namespace, or all when `all` (or no name) is given |
| `pm3 restart [targets…] [options]` | Restart one or more processes, a namespace, or all (resets the restart counter). Accepts `start`'s settings — `pm3 restart a --cron-restart '0 3 * * *'` changes the pattern, measured the way `pm2 restart` does — and refuses an option or a target it does not know instead of reporting success (both exit 1) |
| `pm3 delete [name\|id\|namespace\|all]` (alias `del`) | Stop and remove processes; a namespace name removes all of its apps |
| `pm3 logs [name\|id\|namespace]… [--lines N] [--nostream] [--timestamp [fmt]] [--out] [--err] [--raw]` | Tail one or more logs together, then stream new lines (PM2's behaviour); `--nostream` keeps the tail alone, and a name that matches nothing is exit 1 |
| `pm3 flush [name\|id]…` | Truncate the live log(s) of every name given, or all of them; a miss is exit 1 after the work |
| `pm3 reloadLogs` | Rotate every managed log now |
| `pm3 logrotate` | Show the rotation policy |
| `pm3 set logrotate:<key> <value>` | Change the rotation policy |
| `pm3 config` | Show the active config file and its contents |
| `pm3 config init [toml\|json] [--force]` | Create a config file |
| `pm3 config apps [--config <file>] [--json]` | Show what `pm3 start` would start, without starting it |
| `pm3 save` | Persist the process list to `dump.json` |
| `pm3 resurrect` | Start the processes that were desired online |
| `pm3 update` | Restart the daemon with this build, then resurrect what was online |
| `pm3 doctor [--fix] [--json]` | Report daemons that belong to this home but are not the one `daemon.pid` names |
| `pm3 ping` | Print `{ msg: 'pong' }`. Like `pm2 ping` it **starts a daemon when none is running**, so it is not a liveness probe — and the start is announced on stderr (see below) |
| `pm3 kill` | Stop the daemon (and its processes). Idempotent: with no daemon it exits 0 without starting one, and a kill that lands while the previous one is still tearing down also exits 0 (both measured against `pm2 kill`, which exits 0 every time) |
| `pm3 version` | Print the version |

### What `pm3 doctor` reports

The daemon and its two files (`daemon.pid`, `daemon.port`), the token, `dump.json`, the
state and log directories, a leftover start lock, and **the process-group mode**:

```
│ process groups │ ok    │ /usr/bin/setsid; a stop reaches a forked child         │
│ process groups │ warn  │ no setsid; a stop cannot reach a child the app forked and orphaned │
```

That last one is not about this home, it is a fact about the machine, and it is the one
line that says whether a `stop` on a daemonizing app can do what it reports. Measured,
without it a stop answers `stopped 1 process(es)` and the forked worker keeps the port —
which is why the mode is printed at load time too, and not left as a fallback nobody can
see.

The state directory and the token rows also carry their modes, and say so when they are too
open:

```
│ daemon.token │ fail  │ 00644, so another local user may read it; `pm3 doctor --fix` sets 0600  │
│ state dir    │ fail  │ 00777, so another local user could replace daemon.token; `pm3 doctor --fix` sets 0700 │
```

The daemon checks both when it starts — refusing a token that is not `0600` and this user's, and
warning about a home it cannot tighten (see
[What pm3 refuses to trust](#what-pm3-refuses-to-trust)) — but a daemon that is already running
does not look again — measured, `chmod 0777` on the home and `chmod 0644` on the token left
`doctor` answering `ok` twice and exiting 0. `pm3 doctor --fix` now `chmod`s them back
(`0700`, `0600`) *before* it asks, so the table it prints is the repaired state and the exit
status follows from it, the same rule its orphan cleanup follows; it does not restart the
daemon or touch its apps, and the suite checks the pid and the app afterwards. A token owned
by another uid is reported and left alone: `chmod` cannot fix an owner.

### Names, and what the table shows

A name is at most 64 bytes, refused by name rather than cut: `a name is at most 64
bytes`.

The table cuts a longer name at 38 characters plus `…` — PM2's `fitColumn` — so the
table is not always a place a full name can be read from. Measured on a 45-character
app:

```
│ 0 │ wwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwww… │ … │ online │
```

Copying those characters back gives a name one character short of the real one. pm3
answers that with `no such process`, followed by where the rest is:

```
pm3: no such process; the table cuts names at 38 characters — the full one is 'www…www'
```

Measured against PM2 7.1.3 with the same 45-character name, the cell is the same 38
characters including the ellipsis, and `pm2 stop <the cut name>` exits 1 with
`Process or Namespace … not found` while the app stays online — the same refusal, one
detail shorter. The hint is the part PM2 does not say.

The hint never changes what is selected. An exact match is the only match, so a name
that is a prefix of another app (`worker` against `worker-extra`) still selects only
itself, and a prefix shared by several apps is refused by listing them:

```
pm3: no such process; it is a prefix of 2 apps: worker, worker-extra
```

`pm3 list --json` always carries the full name.

### `pm3 doctor`

Everything pm3 writes goes through the state directory, and the failure modes
there are quiet ones: a write to a full disk loses the process list on the next
restart, a stale `daemon.port` sends every command to nothing, and a daemon that
nothing can reach keeps restarting the processes it holds. None of them
announce themselves when they happen, so `pm3 doctor` goes looking.

```
$ pm3 doctor
 PM3 doctor: /root/.pm3
┌─────────────┬───────┬──────────────────────────────────────────┐
│ check       │ state │ detail                                   │
├─────────────┼───────┼──────────────────────────────────────────┤
│ daemon      │ ok    │ pid 22759, reachable through daemon.port │
│ daemon.pid  │ ok    │ matches the running daemon               │
│ daemon.port │ ok    │ present                                  │
│ dump.json   │ ok    │ writable, 752 B                          │
│ state dir   │ ok    │ writable                                 │
│ log dir     │ ok    │ writable                                 │
│ start lock  │ ok    │ free                                     │
└─────────────┴───────┴──────────────────────────────────────────┘
```

What it checks:

| Check | Fails when |
| --- | --- |
| `daemon` | more than one daemon shares this home, so one is unreachable |
| `orphans` | a daemon exists that `daemon.pid` does not name |
| `daemon.pid` | a daemon runs but the file names nothing it can find |
| `daemon.port` | a daemon runs but no port file points at it |
| `dump.json` | the saved process list cannot be opened for writing |
| `state dir` | the directory cannot take a new file |
| `log dir` | it is missing or cannot take a new file |
| `start lock` | a client is starting a daemon right now (`warn`) |

Writability is answered by writing a probe file and removing it, not by reading
permission bits: a full disk leaves the bits intact and still fails the write
that matters, and root ignores the bits entirely. Missing files and directories
that pm3 creates on demand are `warn`, not `fail`.

The exit status is non-zero when any check fails, so it works as a health check;
`--json` makes it parseable. `doctor` never starts a daemon — a read-only check
that spawned the thing it was looking for would defeat the point.

`--fix` ends what the orphan was running and lets the surviving daemon restart
what it still believes should be online:

```
$ pm3 doctor --fix
Signalled orphan daemon 38216.
Ended 2 process(es) the orphan had started.
resurrected 1 process(es)
```

- The orphan is signalled with `SIGKILL`, not `SIGTERM`: its own shutdown would
  save its `dump.json` over the list the live daemon owns.
- A `SIGKILL` to the daemon does not end the processes it started — the kernel
  reparents them, nothing restarts them and `pm3 stop` cannot reach them. Their
  pids are collected from `/proc` before the signal and each tree is ended with
  `SIGTERM`, then `SIGKILL` for whatever survived. Without this an orphan that
  was running the same app as the survivor left a second copy running next to
  the supervised one.
- The survivor is then asked to resurrect, so the apps it believes should be
  online come back under its control. An app that already has a copy of its own
  is left alone, so this cannot produce a second one.
- No survivor means nowhere to hand them to; they are still ended, and the
  command reports what it could not restart on stderr with a non-zero status.
- `--fix` exits on what is left, not on what it found: a repair that worked
  exits 0, so a health check can run it without treating success as failure.

### `start` options

| Option | Meaning |
| --- | --- |
| `--config <file>` | Read the app list from a `pm3.toml` / `pm3.json` instead |
| `-n`, `--name <name>` | Process name (default: script basename) |
| `--namespace <ns>` | Start the app within the given namespace (default `default`) |
| `-i`, `--interpreter <cmd>` | Run `<script>` as an argument to `<cmd>` |
| `--interpreter-args <arguments>` | Arguments for the interpreter, before the script (`--node-args` is PM2's alias) |
| `--cwd <dir>` | Working directory |
| `--merge-logs` | Send stderr into the stdout log |
| `--out-file <path>` | stdout log path |
| `--err-file <path>` | stderr log path |
| `--no-autorestart` | Do not restart the process when it exits |
| `--max-restarts <n>` | Restart budget (`0` = unlimited) |
| `--restart-delay <ms>` | Delay before each restart |
| `--min-uptime <ms>` | Runs shorter than this count as "unstable" |
| `--max-memory-restart <size>` | Restart when RSS exceeds `<size>` |
| `--kill-timeout <ms>` | Grace period before `SIGKILL` |
| `--kill-signal <signal>` | Graceful signal (default `SIGINT`) |
| `--stop-exit-codes <a,b>` | Exit codes that should not trigger a restart |
| `--cron-restart <pattern>` | Restart the app in place when this five-field cron pattern matches (`'0 3 * * *'`) |
| `--time` | Prefix every log line with PM2's default `YYYY-MM-DDTHH:mm:ss` timestamp |
| `--log-date-format <fmt>` | Custom `moment`-style timestamp prefix for log lines (wins over `--time`) |
| `-e`, `--env KEY=VALUE` | Set an environment variable (repeatable) |

## Terminal colors

`pm3 list`, `pm3 describe` and `pm3 logs` use PM2's palette: grey table
borders, bold-cyan headers and ids, green `online`, blue `launching`, yellow
`restarting`, red for anything failed, and the blue `PM3 |` prefix on daemon
log lines. `pm3 help` is laid out the way commander prints PM2's help, and
`pm3 logs` prefixes every line with the same `id|name |` column PM2 uses.

The totals under `pm3 list` follow PM2's footer spec: a bold-cyan label, bold
metric names, and a CPU total that turns green, bold yellow and bold red as it
crosses PM2's 40%/70% thresholds. `pm3 logs` streams new lines the way
`pm2 logs` does — `--nostream` keeps the tail alone — and its
`--timestamp [fmt]` adds PM2's dim-grey current-time prefix to streamed lines.

Colors are emitted only when standard output is a terminal, so piping `pm3
list` into a file or a log collector gives plain text. `FORCE_COLOR=1` forces
them on (a non-empty `FORCE_COLOR=0` forces them off), `NO_COLOR` turns them
off, and `pm3 --no-color <command>` does the same for one invocation.

## Exit status

A command that could not do what it was asked to exits with status `1` — a
`pm3 start` whose script or interpreter is missing, `pm3 describe`, `pm3 stop`
and friends for an unknown process, an unknown option or command, or a config
file whose apps failed to start. Like PM2, `pm3 start` of a config file still
launches the apps that can start and then exits non-zero, and running `pm3`
with no command prints the usage block and exits `1`. Successful commands —
and `--help` / `--version` — exit `0`.

## How it works

```
        pm3 <command>                      pm3 daemon
   ┌────────────────────┐            ┌──────────────────────────┐
   │  client package    │  loopback  │  daemon package          │
   │  parse CLI         │ ─────────► │  accept + dispatch       │
   │  connect to daemon │  newline-  │  supervisor (per app)    │
   │  print results     │  delimited │  log sinks + rotation    │
   └────────────────────┘  JSON      │  gzip + prune workers    │
                                     │  resource monitor        │
                                     └────────────┬─────────────┘
                                                  │ pipes
                                        ┌─────────┴──────────┐
                                        │  managed children  │
                                        └────────────────────┘
```

- The CLI reads the daemon's ephemeral port from `~/.pm3/daemon.port`. If the
  daemon is not running it starts one detached (`spawn_orphan` + `setsid`) and
  waits for the port file.
- Each managed app gets one supervisor coroutine that runs the
  *spawn → wait → maybe restart* loop.
- Child `stdout`/`stderr` are **pipes owned by the daemon**, pumped into
  `LogSink`s. This is what makes safe rotation possible.
- State lives in `~/.pm3`:

```
~/.pm3/
├── dump.json          # serialized process table
├── config.toml        # configuration (or config.json)
├── daemon.port        # ephemeral TCP port (while running)
├── daemon.pid         # daemon pid (while running)
├── pm3.log            # daemon's own stdout/stderr
└── logs/
    ├── <name>-out.log
    ├── <name>-error.log
    └── <name>-out__<stamp>.log[.gz]
```

Set `PM3_HOME` to relocate everything (useful for tests).

`pm3.log` carries the same shape as PM2's daemon log: every line is prefixed
with a local timestamp and a `PM3 log:` tag, and the lifecycle is logged with
PM2's wording — `App [web:0] starting in -fork mode-`, `App [web:0] online`,
`Stopping app:web id:0`, `App [web:0] exited with code [0] via signal
[SIGINT]`, `pid=1234 msg=process tree killed (1 pids)`, `PM3 successfully
stopped`. `PM3_LOG_DATE_FORMAT` (or `PM2_LOG_DATE_FORMAT`) replaces the
timestamp format; an empty value disables the prefix.

The daemon renames its command line the way PM2's God daemon does, so `ps`
shows `PM3 v0.1.6: God Daemon (/home/me/.pm3)` instead of the binary path;
`PM3_DAEMON_TITLE` (or PM2's variable of the same name) overrides the title.

## Log rotation

`pm3` integrates what `pm2-logrotate` does as a separate module, and fixes the
three problems in its rotation strategy.

### Why the rewrite

`pm2-logrotate` rotates a file by **streaming it to a dated copy and then
truncating the original**. That design has three well-known defects:

1. **Data loss.** Anything a worker writes between the copy finishing and the
   truncate completing is silently discarded.
2. **O(size) work.** A multi-gigabyte log has to be copied in full before it
   can be truncated; the rotation worker stalls, and on a busy service the
   window above is large.
3. **Sparse holes.** After `truncate`, the writer's file offset is still at the
   old position, so the next write lands far into the file and leaves a
   NUL-filled gap.

It also matches rotated files with a substring test (`file.indexOf(base) >= 0`),
which happily matches unrelated files, and it assumes every log ends in `.log`.

`pm3` avoids all of this because **the daemon owns every log descriptor**:

- Rotation is `rename(live, live__<stamp>.log)` followed by opening a fresh
  live file. That is **O(1)**, **atomic** on POSIX, loses nothing (the writer
  immediately switches to the new descriptor), and never produces holes.
- Rotated files are matched by an **exact prefix/suffix** test
  (`<base>__<stamp>.log[.gz]`), so `api-out-backup.log` or a file that merely
  contains the base name is never mistaken for a rotated log. (A file
  deliberately named `<base>__<something>.log` does match the pattern — the
  stamp is not required to be a date — so keep unrelated files out of the log
  directory.)
- Gzip runs on a **background worker** with a configurable level, instead of
  blocking the rotation path.
- Retention is computed from **modification times**, and can additionally cap
  files by age.
- An optional `min_size` prevents rotating near-empty logs.
- If two rotations happen within the same timestamp tick, the second one gets a
  `-1`, `-2`, … suffix instead of overwriting its sibling.
- The daemon's own `pm3.log` rotates under the same policy, as
  `pm2-logrotate` rotates `pm2.log`. Matching PM2's split: the size rule
  applies to it, the cron trigger and `reloadLogs` apply to application logs
  only, and `pm3 flush` truncates it alongside them.

### Policy

Show the current policy:

```sh
pm3 logrotate
```

Change a key:

```sh
pm3 set logrotate:max_size 100M
pm3 set logrotate:compress true
pm3 set logrotate:retain 14
pm3 set logrotate:rotate_interval "0 3 * * *"
```

| Key | Default | Meaning |
| --- | --- | --- |
| `max_size` | `10M` | Rotate at this size (`0` disables size rotation) |
| `min_size` | `0` | Never rotate below this size |
| `retain` | `30` | Number of rotated files to keep per log |
| `max_age_days` | `0` | Also delete rotated files older than this (`0` = off) |
| `compress` | `false` | Gzip rotated files in the background |
| `compression_level` | — | **refused.** The encoder has one fixed level (gzip's best, 9) and `pm2-logrotate` has no such option either, so the key is not a setting; `pm3 set logrotate:compression_level` says so instead of storing it |
| `date_format` | `YYYY-MM-DD_HH-mm-ss` | Timestamp tokens used in rotated names |
| `worker_interval` | `30` | Seconds between size/prune passes (min 1) |
| `rotate_interval` | `0 0 * * *` | Cron expression that forces a rotation; 5 fields is the usual cron (minute hour dom month dow) and 6 adds seconds, so `0 * * * *` is hourly where `0 * * * * *` is every minute |
| `tz` | system | Timezone for file names (`UTC+8`, `+05:30`, or an IANA name) |
| `rotate_module` | `true` | Reserved; kept for `pm2-logrotate` compatibility |

The policy is shared by every sink, so changes take effect immediately without
restarting the daemon. Every key also accepts `pm2-logrotate`'s camelCase
spelling — `dateFormat`, `workerInterval`, `rotateInterval`, `rotateModule`
and `TZ` — so a policy copied over from PM2 keeps working.

### Configuration file

The policy lives in the **global** file, `$PM3_HOME/config.toml` or
`$PM3_HOME/config.json` — by default `~/.pm3/config.toml`. It is global because
the daemon is: one supervisor owns every process on the machine, so one policy
applies to all of them. A project-local `pm3.toml` is read for its
*applications*, never for rotation, and a `[logrotate]` table in one is
rejected rather than quietly ignored.

**Only TOML and JSON are accepted** — a config file that is silently ignored
is worse than a loud error. `logrotate.json` is still read so that an existing
install keeps working.

```toml
# ~/.pm3/config.toml
[logrotate]
max_size = "100M"
retain = 14
compress = true
rotate_interval = "0 3 * * *"
tz = "UTC+8"
```

```json
{
  "logrotate": {
    "max_size": "100M",
    "retain": 14,
    "compress": true
  }
}
```

Both are parsed into the same tree, so they behave identically. `pm3 config`
prints the file in use and its contents; `pm3 config init toml` (or `json`)
creates one seeded with the current policy; `pm3 set logrotate:...` rewrites
whichever file is active, keeping its syntax.

Sizes may be written as `100M`, `1G`, `512K` or a plain byte count, and a value
written back is always **exact**: `min_size = 1000` stays `1000` rather than
rounding to `0.98K`. Unknown keys are an error rather than being ignored, so a
typo fails loudly instead of quietly doing nothing.

`rotate_interval` accepts the usual cron syntax (5 or 6 fields, names,
ranges, steps, lists) plus `@hourly`/`@daily`/`@weekly`/`@monthly`/`@yearly`.
When both day-of-month and day-of-week are restricted, the schedule fires if
*either* matches, as Vixie cron does.

## Process lifecycle

- **Stop** sends `kill_signal` (default `SIGINT`, PM2's `KILL_SIGNAL`), waits
  up to `kill_timeout` milliseconds, then sends `SIGKILL`.
- **Autorestart** restarts the process whenever it exits, unless
  `--no-autorestart` was given, the exit code is listed in
  `--stop-exit-codes`, or the restart budget (`--max-restarts`) is exhausted.
- A run shorter than `--min-uptime` increments the *unstable restarts* counter.
- **An app that daemonizes is still stopped by `pm3 stop`.** A program that forks a
  worker and lets its root exit puts that worker outside every tree pm3 can walk — the
  root is gone, so `snapshot_tree` finds nothing, and the worker is reparented to pid 1.
  Measured, on both pm3 and PM2 7.1.3:

  ```
  pm3 stop dz   → stopped 1 process(es)        pm2 stop dz → [PM2] [dz](0) ✓
  after stop:   worker STILL ALIVE (ppid=1)    after stop: worker STILL ALIVE (ppid=1)
  ```

  So pm3 spawns each app through `setsid(1)` when the machine has one: the app leads its
  own session and process group, the group id survives its root, and `stop` signals
  `kill(-pgid)` — which reaches a worker that is already reparented to pid 1 (measured,
  `state=S` → `Z`). The app's own pid is unaffected, because `setsid` execs in place
  when the caller is not a group leader (measured: `pid=pgid=sid`), so `pm3 list` and
  `pm3 describe` still name the real process. A worker that ignores the graceful signal
  is escalated on the group, on the same one `kill_timeout` budget.

  Two limits are worth stating rather than implying. Without `setsid` on the machine the
  old behaviour stands, and the daemon's log and `pm3 doctor` say which mode is in use —
  a fallback nobody can see is how "stop did nothing" reads as "stop succeeded". And a
  program that calls `setsid()` itself escapes the group; holding that needs cgroups,
  which pm3 does not use.
- **The daemon adopts its orphans, and reaps them.** An app's forked worker outlives its
  root, and after a stop kills the group what is left is a pid nobody waits for. When the
  daemon is not pid 1 the kernel reparents it to pid 1, which is not pm3's problem; when
  the daemon *is* pid 1 — a container, which is how this is deployed — it reparents to the
  daemon and an unreaped child stays in the process table until the daemon dies. Measured
  before this, stopping five daemonizing apps:

  ```
  zombies before: total=1059 pid1=1059
  zombies after:  total=1063 pid1=1063      delta: 4, all of them pid 1's
  ```

  So the daemon makes itself a subreaper (`prctl(PR_SET_CHILD_SUBREAPER, 1)` — measured,
  the worker's `ppid` then became the subreaper's pid) and reaps **by pid**. By pid and
  never `waitpid(-1)`: measured, a blind reaper collected a child that exited 42 and left
  its own waiter with `ECHILD`, which in the daemon is a supervisor reporting a crash it
  never saw. Only a pid `/proc` says is *our* zombie and *no supervisor owns* is reaped.

  Measured after: the same five apps, the count flat at 1085 for eight seconds, zero
  zombies under the daemon, five `reaped orphan pid` lines, and five apps that exit with
  `42 7 3 1 99` still reporting exactly those codes — the half that would catch a reaper
  that took what it should not. The mode is logged at load and shown by `pm3 doctor`:

  ```
  Orphan reaping     : subreaper, orphans are adopted and reaped by this daemon
  ```

  A kernel that refuses the flag is reported, not papered over.
- **Two clients on the same app: one lifecycle command at a time, per app.** Two operators,
  or a deploy script and a person, is not an exotic case. Measured before this, three apps,
  two concurrent `restart all` — the table ended:

  ```
  a1 status= online pid= 930785 desired= online restarts= 2 exit= 0
  a2 status= online pid= 930787 desired= online restarts= 2 exit= 0
  a3 status= online pid= 930789 desired= online restarts= 2 exit= 0
  ```

  with **no process running at all**, and the log said why: `App [a1:0] online` twice. Both
  clients stopped, both started, the second `start_managed` replaced the first supervisor's
  task, and both children were gone while the record still said online. 3 of 3 trials. With
  ten apps the same race left **20 live children for 10 apps** — the other direction, two
  copies of each.

  PM2 7.1.3 measured the same way keeps it: 5 records, 5 online, **5/5 with a live pid**.

  So each `Managed` carries an `@async.Mutex`, and `stop`, `restart` and `delete` take every
  selected app's lock before acting and give it back with `defer`. The second command
  **waits** rather than being refused: PM2's answer to the race is a consistent table, and a
  refusal would break a script that works there. Both clients take the locks in `pm_id`
  order — the order `state.ordered()` already returns — so two `all` batches cannot deadlock
  on each other. Measured after: 10 records, 10 online, **10 with a live pid**, 10 daemon
  children, 3 of 3 trials; and a concurrent `stop all` with a `restart all` leaves a table
  in which every record's status matches whether its pid is alive.

  The check does not count copies with `pgrep -f <script>`: these apps `exec`, so the script's
  path is not in the cmdline afterwards and the count reads 0 while ten are running —
  measured, that is my own instrument being wrong about a working daemon twice in this
  audit. It reads the pids out of `pm3 list --json` and looks them up in `/proc`.
- **The daemon's own restarts do not race a client's commands.** The per-app lock covers
  two clients; the monitor's `max_memory_restart` and the supervisor's crash restart call
  `restart_managed` from inside the app's own task and cooperate through `wants_stop()`, not
  the lock. Measured: an app over 20M every monitor tick, with 3 clients interleaving 120
  `stop`/`restart` commands → **at most one root process** at any 50ms sample, final
  `status=stopped pid=0 alive=False`; a crash loop with 2 clients and 60 commands → one root,
  final `status=errored(1) pid=0 desired=stopped`, which is the documented rule for a spent
  budget.

  Counting this is the part that took measuring: "children of the daemon" read **7** and
  **11** for one app running one copy, because the app runs a pipeline
  (`head -c 90000000 | tr …`) and a restart reparents those members to the daemon, which is
  a subreaper. The same binaries read 1 at rest. The count is now the app's *root*
  processes — children whose cmdline names the app's script. Measured against the pre-lock
  build, that count is **7 for one app**: the suite has teeth for the bug the lock fixed.
- **`update` does not claim success when the list did not come back.** `update` is `save` →
  `kill` → rotate the token → start a daemon → `resurrect`, and the apps are all stopped at
  the moment the last step runs, so it is the one command where a quiet failure costs the
  whole list. Measured before the resurrect fix, with one script deleted: `update` printed
  `>>>>>>>>>> pm3 updated` and exited **0** with an app gone, because the `resurrect` under
  it answered `resurrected 4 process(es)` for four that came up, successfully.

  Measured now, 5 apps, `a3.sh` deleted before the update:

  ```
  exit=1  pm3: resurrected 4 process(es); could not start a3: Script not found: …
          5 records, 4 online, 4 live — a3 stopped, 0 launches against the missing file
          "pm3 updated" printed 0 times
  ```

  and the happy path: exit 0, daemon pid **changed**, token **rotated** (update is where a
  leaked token is supposed to die), 5 of 5 back with new pids. `scripts/test-update-partial.sh`
  holds all three — happy, partial, and the control where the script comes back. Against the
  pre-fix build it fails with `update exited 0 with a3 gone: the list is not back and the
  report says it is`.
- **A `resurrect` that cannot start every app says so and exits non-zero.** Measured, 20
  apps with one script deleted while the daemon was down:

  ```
  exit=0   resurrected 20 process(es)
  20 records, 19 online, 19 live
  a7: status=errored exit=127 restarts=16
  ```

  The count was of the apps it *tried*, the sixteenth launch of a file that is not there was
  in the log, and the script that read `pm3 resurrect && …` went on. In the other half of the
  same case the daemon knew: a deleted *interpreter* printed `could not resolve via-interp:
  Interpreter … is NOT AVAILABLE in PATH` and still exited 0.

  PM2 7.1.3 measured the same way is worse, not better: `pm2 resurrect` exits **0**, prints
  `Process … restored`, and the app is listed `online` **with a pid** for about a second —
  sampled twice, the pid changed each time (`639491`, then `639573`) because each was already
  dead — before it settles to `errored` with no pid. A record claiming a process that does not
  exist is running, and an exit code saying it worked. So this is not a case of matching the
  model.

  Now `resolve_start_spec` also checks that the script resolves — a persisted record keeps the
  interpreter it was started with, so the old code only ever asked `which bash` and never
  looked at the file — and the handler answers `Response::failure` when anything could not be
  started. Measured after:

  ```
  exit=1  pm3: resurrected 19 process(es); could not start a7: Script not found: …
          19 of 20 came up; a7 is stopped, restarts=0
  ```

  `scripts/test-resurrect-missing.sh` holds the script case, the interpreter case and the
  control (nothing missing → exit 0, all 21 up). The crash loop is gone because the record is
  refused instead of launched.
- **`kill` arrives while a client is driving the same apps: the daemon it answered dies.**
  Measured, 20 apps: `pm3 kill` alone → daemon gone in **283–500ms**, pid file removed, 0 app
  processes. `kill` 50ms into a `restart all` → both exit 0, and the end state was **one new
  daemon owning twenty live apps**, 4 of 4 trials: the `restart all` client found no daemon,
  spawned one, and restarted the list `kill` keeps.

  PM2 7.1.3 measured the same way: the restart exits **1**, the kill 0, and 0 apps are left.
  (`pm2 ping` afterwards prints `Spawning PM2 daemon with pm2_home=…`: it spawns one too.) The
  reason it has nothing to start is that this run never saved — PM2 writes the list only on
  `pm2 save`; measured separately, with a save, `pm2 kill` then `pm2 resurrect` restores 3 of
  3. pm3 writes it on every change, so "the restart won" is the later client speaking rather
  than a leftover the kill missed.

  What the check asks, whatever order the two commands landed in:

  | | |
  | --- | --- |
  | nothing outlives its daemon | every app process is a child of a live daemon; with no daemon, no app process |
  | the table names what runs | `status=online` iff its pid is alive |
  | the list survives | `resurrect` after the storm brings back **20**, not 19 |

  That last row is a bug the first version had: the guard returned before writing
  `desired_state`, so an app the restart reached after the teardown came back
  `desired=stopped` and `resurrect` skipped it. The unit test read
  `"stopped" != "online"` and said so.

  The guard itself — `start_managed` does nothing when `state.running` is false, because the
  main loop tears the daemon down within 200ms while an in-flight handler can still be paying
  a grace — has teeth in the unit test only: without it, `"a halted daemon starts nothing"`
  fails with `"launching" != "stopped"`. The end-to-end check cannot tell, because a new
  daemon owns the apps either way. Said out loud rather than implied by a passing suite.

  Two instruments to read this needed, both wrong first. `pm3 list` with no daemon **spawns
  one**, so a poll loop built on it resurrects the daemon it is checking for — measured, that
  read "still alive after 80s" three times about a daemon that was gone, and the check reads
  `/proc` now. And the daemon's `argv[0]` is the whole `PM3 v<version>: God Daemon (<home>)`
  string, not a name plus an argument: matching `argv[1]` found 0 daemons and the suite
  failed `the 20 apps never came up` while twenty were running.
- **A long stop does not block the other clients.** `stop all` of twenty apps is ~2s of
  awaited work in a single-threaded async daemon, so the question is whether anything else
  gets served meanwhile. Measured during such a stop, 20 apps that ignore `SIGINT`, the stop
  taking 1996ms: **256 `pm3 ping`s, min 3ms, p50 7ms, p95 16ms, max 33ms**, and 120 real
  `pm3 list --json` calls (17KB answer), **p50 18ms, p95 37ms, max 89ms**, every one a whole
  table of 20 records. Nothing queued behind the stop.

  PM2 7.1.3 measured the same way, 10 apps that ignore `SIGINT`: its `stop all` took
  **17380ms** — it pays the 1600ms grace per app, in turn — and 95 `pm2 ping`s answered
  min 120ms, p50 162ms, p95 302ms, max 885ms. Slower on both counts, and the pings are
  slower because each one starts a node process.

  `pm3 ping` is a command of its own now. The daemon had answered `ping` since the answer
  started carrying its pid, but the client never asked, so `pm3 ping` printed
  `pm3: unknown command 'ping'` — and an earlier version of this bullet reported "233
  pings, p50 0.9ms" from measuring exactly that: the CLI refusing an unknown command
  without ever contacting the daemon. A sub-millisecond number for a round trip to another
  process was the tell. Like `pm2 ping`, it **starts the daemon if none is running**, which
  is the other half of why it is not a liveness probe: a poll loop built on it resurrects
  the daemon it is checking for.
- **The grace period is paid only when the work refuses to leave, and it is paid per app,
  in turn.** Measured, a daemonizing app's worker in two shapes, same `kill_timeout` of
  1600ms:

  | worker | `pm3 stop` |
  | --- | --- |
  | takes the graceful signal and exits | **48 ms** |
  | ignores it (`sleep 300 &` from a non-interactive shell inherits SIGINT as ignored) | **1689 ms** — 1600ms grace, SIGKILL, then the reaping |

  so the delay is not a fixed tax on every stop: it is what a process that will not leave
  costs, and `kill_timeout` is the number that decides it. Twenty such apps:

  ```
  pm3 stop all   → 33 747ms, 20 graces paid
  pm3 kill       → 33 517ms, 20 graces paid, worker processes left: 0
  ```

  95% of that is the grace itself — 20 × 1600ms against 20 × ~89ms of real work — because
  the daemon stops the selected apps one at a time. Overlapping the graces would make it
  ~3.4s; the current shape is the same one PM2 has, and PM2 answers in 3.0–3.6s only
  because it leaves all twenty workers running (measured: `pm2 stop dz` answers `✓` and
  the forked child stays alive). The knob that matters is `kill_timeout`, and it belongs
  to the app.
- **The reaper keeps up under load, and the window is short.** Measured while stopping 20
  daemonizing apps: at most **1** zombie under the daemon at any sample, and at the moment
  `stop all` returned, 1 — drained **211ms** later. A single stop returns with the worker
  still a zombie (4 of 5 trials) and it is gone within 100–500ms, ie within one reaper
  tick. Measured during a storm — 60 restarts of five daemonizing apps, 1006 samples at
  50ms — the peak under the daemon was **1** zombie, 55 of the ~60 workers were reaped
  (the rest were killed while still children of a live root, so never adopted), and no
  worker script survived `pm3 kill`. A reaper that reaped nothing would have left sixty.
- **A stop of many apps signals them all first, then waits once.** The graces overlap,
  because they started together. Measured, `pm3 stop all` over apps whose workers ignore
  `SIGINT` — 1675ms each when stopped in turn:

  | apps | one at a time | signalled together |
  | --- | --- | --- |
  | 1 | 1732ms | 1792ms |
  | 2 | 3464ms | 1686ms |
  | 4 | 6928ms | 1740ms |
  | 8 | 13 856ms | 2083ms |
  | 20 | 34 640ms | **2652ms** |

  and `pm3 kill` over twenty of them: **33 517ms → 2020–2596ms**, with no app process left
  either way. `restart all` takes the same shape — signal every app, wait once, then
  bring each back.

  The escalation overlaps for the same reason, one step later. Measured with
  `kill_timeout = 0` so there is no grace to confound it, twenty apps that ignore `SIGINT`:
  escalating and waiting one app at a time cost **923ms** of nothing but that (~46ms per
  app — a pooled `wait_group_gone` at 50ms a poll, and a `state.save` each). Now it is
  signal all, wait all once, escalate all, wait all once, and **one** save for the batch —
  the same twenty app's `stop all` went from 2155–2222ms to **1848–1984ms**, which is the
  grace (1600ms) plus ~300ms of bookkeeping. The remaining cost is the number the user
  wrote, and there is nothing left to overlap.

  The one deadline for the batch is the largest `kill_timeout` any app asked for, and an
  app with a smaller budget still escalates sooner, because it is handed what is left of
  its own. Making this safe is what the previous round's work bought: the stops now save
  `dump.json` from several tasks at once, which is only sound because each writer has its
  own temp name.
- **A storm then a kill costs one grace per app, which is what "gone" means.** Measured:
  60 restarts of five daemonizing apps, then `pm3 kill` → the daemon is gone after
  **8589ms**, five workers all `Z`, none running. An earlier reading of this same run said
  "4 workers survived" — it had sampled 4s after the kill, while the halt was still
  paying its five graces in turn. The measurement was wrong about a shutdown that was
  working; the suite waited for the daemon before counting workers, and the wait is
  `apps * 2500ms + 10s`, not a fixed 10s.
- **A multi-app stop waits for the work it asked for.** Measured, one daemonizing app
  costs 2178ms to stop — `kill_timeout` 1600ms, SIGKILL, then the reaping — so `pm3 stop
  all` over five of them is ~10.5s. The client's budget used to be `max(kill_timeout) +
  slack`, and it matched the literal name `all` as an app name, found nothing, and fell
  back to 5s:

  ```
  pm3 stop all → exit=1 in 11641ms: pm3: the daemon ... accepted the connection and never
                 answered; not starting a second one
  ```

  at a daemon that was stopping apps exactly as asked. The budget is now the **sum** over
  the apps the daemon will select (`all`, a `pm_id`, a name, or a namespace — the same
  selection `select_lifecycle_apps` makes), and the same command answers `stopped 5
  process(es)` with exit 0 in 10516ms.
- **Cost is measured against the machine's process count, not the app's.** The tree walk
  and the reaper both used to read every pid on the box to find the few they wanted.
  Measured on a shell that forked a background child and a `sh -c` with two sleeps of its
  own — six pids — `snapshot_tree` answers the same tree either way:

  ```
  scan all of /proc   44.343ms
  children-file walk   0.085ms      520 times cheaper, same pids
  ```

  `/proc/<pid>/task/<tid>/children` is what makes the difference: it names one *thread's*
  direct children, so the walk descends only into the tree it was asked about. Without
  that file the scan is still the answer, so it stays as the fallback.

  **Every thread, not just the main one** — that is the part the first version got wrong,
  and it is measured rather than reasoned. A running daemon with three apps:

  ```
  task/<daemon>/children     []                 the main thread, empty
  task/812062/children       [812093 812115]
  task/812092/children       [812100]
  real children (ppid)       812093 812100 812115
  ```

  The daemon spawns apps from whatever thread the runtime runs the task on, so the main
  thread's file names none of them. Reading only that one returned a tree of one node,
  silently: `pm3 doctor --fix` then ended nothing and the next `resurrect` started a
  second copy — `test-doctor-orphan` said `copies went from 1 to 2`, and the pre-fix
  binary passed the same suite, which is how the regression was found rather than
  shipped. The walk now reads every task's file. The lesson is the one from the socket
  rounds: a walk that returns *fewer* nodes is indistinguishable from a tree that has
  fewer nodes, unless something counts what it expected. Measured, a
  `stop all` over twenty apps under load:

  | | daemon gone after |
  | --- | --- |
  | pm3, scanning all of `/proc` | 11.8–22.9s |
  | pm3, children-file walk | **1.21–1.43s** |
  | PM2 7.1.3, same twenty apps, same load | 3.0–3.6s |

  and the CPU the stop itself spent went from 5.93s over 10.07s of wall clock (59% of a
  core) to 0.17s over 8.25s (2.1%). The same fix took the reaper loop from 5.5% of a
  core at idle to **0.1%** — a scan per second over 1155 pids was most of the idle cost,
  and the reaper now asks only its own children (`/proc/<self>/task/<self>/children`,
  0.164ms).

  The lesson is in the shape of the old measurement: cost scaled with the machine, not
  with the app, which is why a twenty-app stop read as "the app is slow" when it was
  "the box is busy".
- `--max-memory-restart` is enforced by a monitor that samples
  `/proc/<pid>/status` every two seconds.
- **Stop is idempotent, and its count is what the action was applied to.** Measured
  against PM2 7.1.3, which also answers `✓` and exits 0 for an app that was already
  stopped:

  | case | PM2 7.1.3 | pm3 |
  | --- | --- | --- |
  | stop a stopped app | `exit 0`, `[PM2] [probe](0) ✓` | `exit 0`, `stopped 1 process(es)` |
  | stop an unknown name | `exit 1`, `Process or Namespace nosuch not found` | `exit 1`, `no such process` |
  | stop a deleted app | `exit 1`, `… probe not found` | `exit 1`, `no such process` |
  | stop all, all stopped | `exit 0` | `exit 0` |
  | stop all, empty daemon | `exit 1`, `No process found` | `exit 1`, `no process found` |

  A second stop moves nothing: the status stays `stopped` and the restart budget
  stays unspent, so the count is the only thing that looks like a claim. Reporting
  `stopped 0` there would be "more honest" and would break `pm3 stop app && next` in
  scripts that PM2 runs today.
- **A restart storm leaves one process per app.** 250 `pm3 restart`s across ten apps,
  four trials: ten records, ten copies, no second daemon, and `pm3 kill` converges (all
  copies gone in 1.5–3.8s, port closed, the daemon exited). The gap this checks is real
  in the code — `supervise` records a pid, then reads `/proc/<pid>/stat` to record the
  start time before storing `managed.proc`, and that read is an `async fn` — so a
  `restart` landing inside it would find no process handle and a zero start time, signal
  nothing, and spawn a second supervisor. The recorded-pid fallback in `stop_managed` is
  what covers it. Measured, it does.
- **The default log file names are PM2's.** Measured, `pm2 logs` prints
  `~/.pm2/logs/<name>-out.log` and `~/.pm2/logs/<name>-error.log`; pm3 wrote
  `<name>-err.log`. Nothing failed: a script or a log shipper following PM2's name watched a
  file nothing wrote, while pm3 created a second, empty one. The default is now
  `<name>-error.log`. A record in `dump.json` keeps the path it was started with, so apps
  already running are untouched — the name applies to the next start — and an explicit
  `--err-file` still wins. `scripts/test-logs-tail.sh` asserts both names.
- **`--json` prints JSON, and nothing else on stdout.** Measured, `pm3 config apps --json` with
  no config file printed a prose sentence on **stdout** and exited 0 — `… --json | jq` failed to
  parse something pm3 had called success, and a script could not tell "no config file" from
  "a config with no apps". That case is now exit 1 with the reason on stderr and nothing on
  stdout; the human mode keeps the sentence. Measured across the machine-output commands with a
  fresh home, stdout stays parseable or empty: `list --json`, `doctor --json`,
  `config apps --json`, `version`, `logrotate`, `describe`. PM2 measured the other way once —
  `pm2 jlist` with no daemon does not parse, because its spawn banner goes to stdout.
- **A daemon that pm3 starts on its own is announced.** `pm3 list` (or `ping`, or any
  command) with no daemon starts one, which is what PM2 does — and PM2 says so:
  `Spawning PM2 daemon with pm2_home=…`. That line goes to **stdout**, where measured it
  corrupts machine output: `pm2 jlist` with no daemon does not parse as JSON. pm3 keeps the
  fact and moves the stream — `pm3: spawning the daemon for <home> (no daemon was running);
  its log is <path>` on stderr, so `pm3 list --json` stays JSON while a person still sees
  the daemon appear. Measured, two clients racing their first command produce one line, not
  two: the start lock admits one spawner.
- **`kill` is idempotent, and it does not start what it is about to kill.** Measured,
  `pm3 kill` twice in a row exited 0 then **1**: the second landed while the first was still
  tearing down and read `refused: the daemon is shutting down; nothing was done`, which
  `pm3 kill && pm3 start` takes as a failure. A second measurement found a worse shape: after
  the daemon was gone, `pm3 kill` **booted a daemon just to kill it** (the log gained a second
  `New PM3 Daemon started`), so a `kill && start` script created the daemon its own `start`
  was about to create. Both are gone: a shutting-down daemon answers `kill` with success
  (its goal is already true), and the client never spawns for `kill`. `pm2 kill` measured
  three times in a row exits 0 every time and never spawns.
- **An interrupted restart leaves the app desired.** `pm3 restart` is a stop and a start, and
  its stop half used to write `desired_state = stopped` like `pm3 stop` does. Measured under the
  kill/restart storm, a `kill` that landed after the batch stop and before the matching starts
  left the last two records saying `desired = stopped`; the `resurrect` after the storm then
  brought back **18 of 20**, and nothing named the two — the suite saw it as a 20-second timeout,
  which is indistinguishable from slowness. A restart is not a decision to stop, so its stop now
  keeps the app desired; `pm3 stop`'s stop still clears it (both are asserted in
  `daemon/miss_wbtest.mbt`, and the storm suite went 6/6 after the fix where it had failed 1 run
  in 3).
- **The daemon reaps its own children.** Measured after the storm: zero zombies whose
  parent is the daemon. Zombies elsewhere in the container are pid 1's business — this
  box's pid 1 is `express-agent serve`, which does not reap, and 700 of them had piled
  up by the end of the audit. A zombie is not a live process: it holds no descriptor and
  no port, `kill -0` still succeeds on it, and its `/proc/<pid>/cmdline` is empty, which
  is why `pm3 doctor` does not count one as a daemon. Anything that asks "is it still
  running" has to say which question it means.
- **What PM2 7.1.4 changed, and why none of it lands here.** 7.1.4 is a dependency bump
  and nothing else: `ws` 8.21.0 → 8.23.1 for GHSA-37g9-w4hg-h9qr, "memory exhaustion DoS
  via unbounded automatic pong responses". Measured by diffing the two published
  tarballs: `CHANGELOG.md` and `package.json` are the only files that differ — `lib/`
  and `bin/` are byte-identical.

  pm3 has no dependencies at all — `npmjs/package.json` carries no `dependencies` key and
  no `devDependencies` key — and no websocket: its IPC is a line of JSON over a Unix-port
  socket with a token. But the *shape* of that CVE is worth checking against our own
  protocol — a peer that asks and then never reads, forcing replies to buffer — so it was
  measured: 128 connections, each sending `list` against 200 apps (a 170 575-byte answer),
  then never reading. Daemon RSS moved by **1.4MB** over 15s (buffering 128 × 170KB would
  be 22MB), a new client still got an answer in **1ms** while all 128 were held, and the
  RSS came back down when they closed. pm3 does not buffer a reply per connection, so
  there is nothing here to port.
- A process that is no longer desired online (stopped by the user, or out of
  restarts) is left alone by `pm3 resurrect`.
- After a daemon restart nothing can reattach to a dead child's pipes, so the
  loaded table starts out stopped; run `pm3 resurrect` to bring back the
  processes that were desired online. Any orphan from a hard daemon death is
  terminated first, so a service is never started twice.
- `pm3 resurrect` resolves each record the way `pm3 start` does before running
  it — an older pm3 could leave a record without an interpreter, which would
  otherwise be executed directly and fail without explanation — and reports a
  record it cannot resolve instead of dropping it.
- A daemon left over from another build announces itself before the next
  command runs, with PM2's out-of-date warning; `pm3 update` is the fix it
  points at: save the list, kill the daemon, launch this build, resurrect.
- Records written by an older pm3 (including a dump from before a field
  existed) are read with the missing values filled in, so upgrading never
  empties the process list over one missing key.

## The state directory

`PM3_HOME` and its `logs/` subdirectory are `0700`; every file inside them is
`0600`. That is the whole rule — two modes, chosen by whether the entry is a
directory, and no per-file exceptions. The modes are not the thing standing
between a client and its daemon (that is the token, below). What the rule is for
is the copy: `tar`, a backup, an image layer. Modes travel with the copy, the
directory's `0700` does not follow it, and a backup on an object store does not
inherit the permissions of the machine it came from. An app's stdout is where a
startup banner prints its connection string; `dump.json` carries each app's `env`
verbatim. Measured before this rule: `dump.json` `0644` with `DB_PASSWORD` in it,
`logs/*.log` `0644`, `logs/` `0755`, `pm3.log` `0644`.

PM2 7.1.3 measured on the same machine with the same umask (`0022`) is the laxer set:
`PM2_HOME` `0755`, `logs/` `0755`, `logs/<name>-out.log` and `<name>-error.log` `0644`. That is
deliberately not copied — see [Where pm3 differs from PM2 on purpose](#where-pm3-differs-from-pm2-on-purpose).

Each file has a different job, so each one is written a different way. They are
listed together — and in `daemon/statefs.mbt`, next to the code that writes them
— because the write rules are not interchangeable: two of the bugs in this
history came from copying the mechanism of a neighbouring file without the reason
for it.

| File | Written | Why that rule |
| --- | --- | --- |
| `daemon.port` | atomic (temp + rename) | `O_TRUNC` leaves an empty file, and an empty port file reads as "no daemon" — a client that looks then spawns a second one. Measured: three daemons from two starts, about one run in fifteen |
| `daemon.pid` | atomic | same gap, same second daemon |
| `daemon.token` | atomic, adopted if present | it belongs to the directory, not to one daemon process — regenerating it made a survivor refuse every client the moment the other daemon was killed |
| `daemon.lock` | **`CreateNew`**, deliberately not atomic | its job is exclusion: create-temp-then-rename would clobber a live lock instead of losing to it, and the mutex would be gone. Its *content* is judged by mtime age |
| `dump.json` | atomic, **one temp name per writer** | the process list, `env` included; its `memory`/`cpu` are the samples from the last save, not the live ones. This row said "atomic" while `save` still wrote in place with `O_TRUNC` — see below |
| `logs/*.log` | append | the rotation policy's business |

**The `dump.json` row was wrong for a while, and the measurement is the reason this
table is worth having.** It said atomic; `save` wrote with `@fs.write_file(…
create_mode=CreateOrTruncate)`, which truncates and then writes, and a reader landing in
that window found nothing. Measured over 548 000 reads against a daemon saving on a
restart loop:

```
511 278 parsed, 36 709 failed — every failure a 0-byte file (6.7%)
```

Temp-and-rename is the first half of the fix, and not the whole of it. The second
measurement, after only that half:

```
439 949 parsed, 2 121 failed — still 0-byte (0.4%)
```

because `dump.json` has more than one writer in the same daemon (`stop_managed`,
`supervise`, the monitor), every write is a set of awaits, and both writers used the same
`dump.json.tmp`: one truncated the file the other was about to rename, and the rename
published the empty temp. Each writer now gets `dump.json.tmp.<pid>.<seq>`. Measured
after both halves: 531 553 reads, **0 unreadable, 0 short, no temp left behind**.

A parse check alone would not have caught the second half — a *short but valid* list
parses fine and has lost an app, which is the state a `resurrect` reads. So
`scripts/test-dump-atomic.sh` checks both, and against the pre-fix binary it reports
43 520 unreadable reads.

And it is not a test-only concern: the client reads the same file (`dump_apps` in
`client/ipc.mbt`) to budget a `stop`, so a client in the empty window budgets the 5s
default instead of the sum of the graces.

`daemon.lock` is the one file here that is deliberately not atomic. What is
judged instead is its content: the gap between `CreateNew` and the write of the
pid is empty-file time, and an empty lock is judged by the age of the file — the
age is a fact about the lock, while a retry count is a guess about how long
another process needs to perform one write.

The lock is not the whole defence, which took a batch run to show. The daemon
renames itself for `ps` before it publishes `daemon.port` — a title has to be set
before anything can look for the process — and for that stretch
`daemon_already_running` answers "no daemon", because it asks the socket and
nothing else. A client running in that window spawned a second daemon for a home
that already had one, measured ten starts in ten:

    run  1: daemons=2   …   run 10: daemons=2

Neither daemon is harmless about it: both hold the home, the loser never publishes
a port, and nothing can list or stop it. It is the orphan `pm3 doctor --fix` exists
to clean up, created by the supervisor itself — and it surfaced as
`test-doctor-orphan.sh` finding three daemons where it had started two.

The answer is `find_daemons`: under the start lock, a daemon *process* for this
home means wait for its port, not spawn a second one, because reading `/proc` asks
the process and does not go quiet while a daemon loads its dump. A daemon that
never publishes is reported rather than raced — spawning cannot help if the first
one is wedged, and it is what makes the orphan.

## Environment variables

| Variable | Meaning |
| --- | --- |
| `PM3_HOME` | State directory (default `$HOME/.pm3`) |
| `PM3_LOG_DATE_FORMAT` | Date format for `pm3.log` line prefixes (default `YYYY-MM-DDTHH:mm:ss`; empty disables the prefix) |
| `PM2_LOG_DATE_FORMAT` | Fallback for `PM3_LOG_DATE_FORMAT`, so a PM2 environment keeps its format |
| `PM2_KILL_SIGNAL` | Default graceful-stop signal (default `SIGINT`), PM2's variable |
| `PM3_DAEMON_TITLE` | `ps` title for the daemon (default `PM3 v<version>: God Daemon (<PM3_HOME>)`) |
| `PM2_DAEMON_TITLE` | Fallback for `PM3_DAEMON_TITLE`, PM2's variable |

The launcher and installer add their own variables (`PM3_BINARY`,
`PM3_CACHE_DIR`, `PM3_VERSION`, `PM3_DOWNLOAD_BASE`, `PM3_REPO`, …); they are
documented in [`npmjs/README.md`](npmjs/README.md).

## Who may drive the daemon

The daemon listens on `127.0.0.1`, which any local process can reach, and it
spawns its apps with its own privileges — usually root. The credential is
therefore the state directory, not the port:

- the daemon writes `daemon.token` (32 bytes, hex) `0600`, adopting the one
  already there, because the token belongs to the directory and not to one
  daemon process;
- the state directory is set to `0700` at startup, so other users cannot read
  the port file in the first place;
- every request carries the token, and the daemon compares it whole, before it
  looks at the command.

Before this, `pm3` only relied on `daemon.port` being unreadable. It is not,
whenever `PM3_HOME` is world-readable or shared — `/tmp`, a service home, a
group-writable directory — and a measured unprivileged user (`nobody`) drove a
root daemon and had it start a root process. Two things are left open on
purpose: a user who can write the state directory can also replace the token
(that is the same authority), and a client that is pointed at a hostile port
file sends its token to whoever is listening — which needs write access to the
state directory too.

What a state directory other users can write actually buys them was measured, and it is not
the directory — it is the two files in it, both of them content:

```
PM3_HOME 0777, owned by root, pm3 run as `nobody`
  the chmod 0700 fails with EPERM and was swallowed by `catch { _ => () }`
user `daemon` rm's daemon.token (0777, no sticky bit) and writes its own, 0644
  the daemon is restarted → it ADOPTED that token ("long enough to be one of ours")
  → user `daemon` starts a process: {"ok":true,"msg":"started evil (pm_id 1)"}, running as `nobody`
user `daemon` builds a genuine dump in its own home and copies it over the victim's after
the victim's daemon died hard
  → the next daemon started the attacker's script, with the victim's privileges
```

The first attempt at this refused to serve from such a directory, and that was too broad: a
container volume owned by another uid is a normal way to lose a service, and refusing the
directory is not what closes either hole. So the daemon **serves** from it, with a warning in
its log, and refuses the two files on their own terms:

| checked | refused when | what the log says |
| --- | --- | --- |
| `daemon.token`, when adopted | not `0600`, or not owned by this daemon's user | `the token file is 0644, not 0600, so another local user may know it` / `the token file exists but cannot be read …, so it is not this daemon's` |
| `dump.json`, when loaded | owned by another uid (the mode only warns: a private file this user wrote `0644` is lax, not forged) | `ignoring …/dump.json: it is owned by uid 1, not by this daemon's user (uid 65534), so another account wrote it; starting with an empty process list` |
| the directory itself | never — it is a `warning:` line and a `pm3 doctor` failure | `warning: the state directory … is 0777 and cannot be tightened to 0700 …` |

Measured after: a `0777` home serves and the app runs; a planted `0600` token owned by another
user starts no daemon; a planted dump starts nothing (`resurrected 0 process(es)`); a `0700` home
owned by the daemon's user is quiet and `doctor` is clean. `scripts/test-state-dir-security.sh`
holds those four, and needs root and the `nobody` user — it says SKIP out loud otherwise.
Against the pre-fix build it fails at the control, because that build served from a `0777` home
without saying anything.

A managed log is opened by path again after every rotation, and `open(2)` follows a symlink.
Measured, with a state directory another user could traverse and a `logs/` they could write — the
shape a shared volume produces, or a `chmod 777` by hand:

```
user `daemon` plants  logs/a-out.log -> <a file of someone else's>
the app writes its banner                  the target file grows: 16 bytes became 38, owned by
                                           root, while the daemon ran as `nobody`
```

That is a write into a file of the attacker's choosing, with the daemon's privileges. A managed
log path that is a symlink is now **removed** before it is opened, and the removal is named on the
daemon log — a redirect is exactly the kind of quiet failure this is about. A `--out-file` the
user pointed at a link on purpose is a decision and not an attack, so that one is kept and gets a
`warning: … is a symlink` line instead. Measured after: the planted link is gone, the victim's
file is untouched, and the app's output reaches its own log.

The token outlives the daemon, and that is on purpose. Measured: `pm3 kill` leaves
`daemon.token` byte for byte, the next daemon adopts it rather than minting a new one, and a
request carrying the token from **before** the kill is accepted — `scripts/token_probe.py`
exits 1 on that pair where it expects 0. Adoption is what lets `pm3 doctor --fix` kill a
daemon without locking every client out, so the token belonging to the directory is
load-bearing. The invalidation is a step of its own, and it is `pm3 update`: it deletes the
file between the old daemon's exit and the new one's start, so the old token is refused
afterwards (measured: `token_probe.py` exits 0 on the pair, old refused and new accepted).
The consequence has to be said plainly: **`pm3 kill` does not invalidate a leaked token**,
and neither does a reboot. If `daemon.token` was in a backup, `pm3 update` is the command
that makes the copy worthless, not `pm3 kill`.

A log path the user chose (`--out-file`, `--err-file`) is not one pm3 can promise anything
about, and it says so when the promise would not hold. Measured, a file another user had already
created `0666` in a world-writable directory was appended to **unchanged**, so the app's
`SECRET_TOKEN=…` banner landed in a file every local user could read — and `pm3 start` said
nothing but `started b (pm_id 1)`. The daemon log now records it, and the `pm3 start` answer
stays as quiet as PM2's:

```
PM3 log: App [b] warning: /tmp/…/app.log is owned by uid 1, not by this daemon's user, so
         another account controls this app's output
PM3 log: App [c] warning: /tmp/…/mine.log is 00644, so this app's output is readable by other
         local users; chmod 600 it
```

The answer is where this started, and it was the wrong place: it turns into a nag for someone who
set a log path `0644` on purpose, for a finding that does not break the start.

A symlink on that path is split by who made it. Measured, with `--out-file` in a world-writable
directory and a link planted by a second user, the app's output was appended into a root-owned
file of the attacker's choosing while the answer only said the link would be followed
(`TARGET-ORIGINAL` grew a line). A link **this user** made is their decision — `--out-file
/var/log/current` is a real setup — so it is kept and following it is announced; a link owned by
**another account** is removed before the log is opened, and the daemon log says so:

```
PM3 log: removed a symlink at …/app.log owned by uid 1, not by this daemon's user: a log opened
         by path would follow it into a file another account chose
```

The owner is read with `lstat`, not `stat`: the first version of this asked `file_uid`, which
follows the link and answers the *target's* owner — so a link planted by another user looked like
the daemon's own whenever the target belonged to it, and the attack went through with a warning
saying it would.

A fresh path is created `0600` and gets no warning, and so is a `0600` file this user owns — an
answer that warned about every `--out-file` would be noise. The path stays the user's decision;
pm3 reports the cost rather than taking the path over.
`scripts/test-out-file-warnings.sh` holds all four cases (fresh, own `0644`, own `0600`, another
uid's file) and the last one needs root and a second user. Against the pre-fix build it fails
with `a 0644 --out-file was not warned about: started b (pm_id 1)`.

`dump.json` is written `0600` for the same reason: it carries each app's `env`
verbatim, so the file the daemon uses to remember its process list is also a
file of the database passwords those apps were started with. It was `0644`
before. Inside a `0700` directory that changes nothing — it is the copy that
leaves the directory (`tar`, a backup, an image layer) whose mode survives that
has to be right.

A request line is capped at 8 MiB and a daemon serves at most 128 connections
at once, counted where the connection is accepted rather than where its handler
starts. Without the caps, a local process that opened sockets and never sent a
newline grew the daemon's buffer until the OOM killer took it — and with it
every supervised app.

A connection that has not named its request in five seconds gives its slot back.
The deadline is not about slow machines — the client writes its request
immediately after `connect` — it is what keeps the cap from being a lockout. It is
a deadline on the *read*, not an idle timeout: a client that drips a byte every
four seconds and never a newline is cut at 5002ms like any other, measured, and
told why.
Measured before it: 128 connections that sent nothing held every slot, and then

    list exit=1 :  >>>> In-memory pm3 is out-of-date, do:
    kill exit=0 : refused: the daemon is serving 128 connections already

`kill` reported success for having done nothing, `list` blamed the build, and the
daemon went on supervising apps nobody could reach with `SIGKILL` as the only way
back in. With the deadline, control returned after 4s while the flood was still
holding all 128. A refusal now says `refused: …`, exits non-zero, and is never
read as version skew — the client checks the prefix rather than treating every
failure as "old daemon".

A daemon that is *up and will not answer* is a third thing, and the client used to
confuse it with the first. Three cases, and only the first means "spawn one":

| what the client sees | what it does |
| --- | --- |
| no port file, or the connect is refused | nothing is there: spawn a daemon |
| connected, answered | use it |
| connected, said nothing | something is there: say so, on stderr, exit non-zero |

Measured before that third row existed, against a socket that accepts and never
answers — a wedged daemon, without the kernel being involved at all:

    exit=0 after 42s: no processes managed by pm3

    and a second daemon spawned anyway

A supervisor announcing an empty process list about a home it never read, while
every app in it was still running. The second daemon could not reach the first
either, so it became the orphan `pm3 doctor --fix` exists to clean up — the same
orphan the start-window fix above stopped making, made again by the client's
read-only path.

Now:

    exit=1 after 11s: pm3: the daemon answering on port 45827 accepted the
    connection and never answered; not starting a second one — run `pm3 doctor`,
    or read …/pm3.log for a wedged daemon

Eleven seconds, not ten, because the version probe is a diagnostic and gets one
second (`try_call(request, timeout_ms=1000)`) while a real command keeps its ten.
The bound lives *inside* `try_call`, not around it: a `with_timeout_opt` in the
caller cancels the call, and a cancelled call cannot return `Silent` — it returns
nothing, which the caller then reads as "no daemon" and answers by spawning one.
That nesting is what made the first attempt at this fix still spawn a daemon and
still say `no processes managed`, 44s in.

`scripts/test-silent-daemon.sh` points `daemon.port` at a Python listener that
accepts and never writes, and asserts the exit status, the message (it names the
port and is not the build-skew warning), that no daemon was spawned, that the
report arrives in well under 30s, and that a real daemon still works afterwards —
silence is not damage.

The token is rotated by `pm3 update`, which already restarts the daemon: the
old token dies with the process that held it, and the new daemon writes a fresh
one after the old has exited. That is deliberately not a separate subcommand —
the sequence after finding `daemon.token` in a backup is a command the operator
already runs. The update still finishes if the rotation fails, because the apps
are down at that point; it exits non-zero and says so instead.

A full log disk is survivable, and measured to be: the daemon reports
`log write failed for …: No space left on device` once every five seconds, keeps
supervising, and when the space returns says
`log writes to … work again (2577888 bytes were dropped while the file would not take them)`.
The count matters as much as the recovery: a gap in a log that is counted is a
different thing from a gap that is silent.
`scripts/test-disk-full.sh` fills a tmpfs and frees it under the writer — under
the writer, because the first version of that measurement used an app that wrote a
fixed number of lines and then slept, and "no recovery line" was the test not
writing anything to recover, not the daemon.

A sample is not state, so it is not saved: `dump.json` carries `"memory":"0"` for
an app holding 8.1mb, because a sample only reaches the file when something else
saves the dump. The live number is the daemon's answer —
`pm3 list --json` says `8466432` where the kernel says `VmRSS=8268kB`, and that is
the one `max_memory_restart` compares against. Reading the dump to judge memory is
reading a file nobody promised; the first version of `test-memory-restart.sh` did
exactly that and reported the supervisor as blind.

A restart the operator cannot explain is indistinguishable from a crash, so the
memory limit names itself:

    App [f1:0] memory 73.3mb over max_memory_restart 20.0mb, restarting

Measured without that line, an app over a 20M limit restarted six times in twelve
seconds and the log said only `Stopping app:f1 id:0` and
`App [f1:0] exited with code [0] via signal [SIGINT]` — a clean exit, twice over,
as if the app had chosen to stop. The next place anyone looks after that is the
app's own log, where there is nothing, because the limit is the supervisor's.

`scripts/test-memory-restart.sh` measures both halves, because only one of them can
fail in an obvious way: an app over its 20M limit has to restart *and* the log has
to name the number, and an app holding the same ~90MB under a 900M limit has to be
left alone with a real sample (measured `94072832b`). A test that only watched the
first would pass against a supervisor that restarts everything that has a limit.

A memory restart also pays for itself. `max_restarts` is a budget for restarts, and
what spends it is a run that ended — in PM2 the increment lives in `HandleExit`, so
the reload behind `max_memory_restart` has no separate door out of it. Measured,
`min_uptime = 10000`, `max_restarts = 2` and a limit the app always crosses:

    status=online restarts=8 unstable=0

Eight restarts and the budget untouched: `restart_managed` added to `restarts` itself
instead of going through `record_restart`, so the number a user watches went up while
the number that decides anything stayed at zero, and `max_restarts` was not a limit
at all for this path. Now the same app reaches `errored restarts=2 unstable=2` — it
stops exactly at the number written — while an app whose runs outlast `min_uptime`
still restarts freely (`online restarts=4 unstable=0`), which is PM2's rule and the
reason `min_uptime` exists.

A `stop_exit_codes` entry is an intentional exit, and PM2 reports it that way:
`HandleExit` folds a listed code into `stopping` alongside "the user asked" and
`autorestart = false`, then sets `STOPPED_STATUS` (`lib/God.js:447`). Measured, an app
that exited with its own listed code:

    exit 0 listed:   restarts=0 unstable=0 status=errored

— not restarted, so the list was read, and announced as a crash anyway. `errored` is
what alerts are built on, so a poller that finishes its work would page someone every
time it did exactly what it had been told. Now:

    exit 0 listed:   restarts=0 unstable=0 status=stopped
    exit 3 unlisted: restarts=5 unstable=5 status=errored
    exit 0, no list: restarts=5

The cron trigger is measured by waiting out a boundary, not by reading the policy
back: a scheduler that never fires looks exactly like one with nothing due. Measured
with `rotate_interval = "0 * * * * *"` and `max_size` far above anything the app
writes, so a rotation in the window can only be the schedule:

    rotated: r1-out__2026-12-03_23-24-00.log (28501 bytes)

and the live log resumes afterwards, because a rotation that stops the pump is worse
than none. The first version of that suite used `"0 * * * *"` and reported the
scheduler as silent — it was measuring an *hourly* clock: five fields are the usual
cron, six add seconds, and from 00:00:30 the next five-field fire is 3570s away
against 30s for the six-field form. A factor of sixty in how often logs are rotated,
from one character, so `pm3_test.mbt` now pins both forms against that same clock.

`scripts/test-stop-exit-codes.sh` measures all three, because each is the others'
false pass: only watching "listed is not restarted" passes against a supervisor that
restarts nothing; only watching "unlisted is restarted" passes against one that
ignores the list; and dropping the third lets zero be read as a listed code by
accident, which is the one an absent list would hit.

`scripts/test-memory-budget.sh` measures both halves, because each is the other's
false pass: a test that only watches the budget being spent passes against a
supervisor that stops *all* memory restarts, and one that only watches the app keep
going passes against a budget nothing reads. The two apps are the same size and
differ only in `min_uptime`.

The budget is not a trap either, and that is the same measurement. `pm3 restart` on
the errored app gives `online restarts=1 unstable=0` — a fresh budget, not one
already spent — and six seconds later it has spent that one too
(`errored restarts=3 unstable=2`). A limit that only `pm3 delete` could clear would
turn an automatic restart cap into manual data loss.

## What pm3 refuses to trust

Everything the security rounds measure comes down to one rule: **a credential and executable
content are refused when they are not ours; a path is reported when it is not safe.** The
directory is neither, which is why it is a warning and two files inside it are not.

| what | rule | when | outcome |
| --- | --- | --- | --- |
| `daemon.token` (the credential) | `0600` **and** owned by this daemon's user | every start, on the file it finds | refused — `the token file is 0644, not 0600, so another local user may know it`, or `exists but cannot be read …, so it is not this daemon's`; the daemon does not serve |
| `dump.json` (executable content: every record names a script) | owned by this daemon's user | every load | ignored, with both uids named, and the daemon starts with an empty list; a `0644` file this user wrote is only noted, because it is lax and not forged |
| a managed log path | not a symlink | first open and every reopen after rotation | the link is removed and the removal is named — `open(2)` follows links, and a planted one sends the app's output somewhere else |
| `--out-file` / `--err-file` (a path the user chose) | the path is the user's | at `start` | a link **this** user made is kept and following it is noted; a link or a file owned by **another** account is removed or reported; a `0644` file this user owns is reported |
| the state directory | not writable by other accounts | at start, and in `doctor` | a `warning:` line and a `doctor` failure — not a refusal, because a shared volume is a normal deployment and this is not the boundary |

Nothing here is refused for the directory's mode alone. The two refusals exist because their
contents are judged; the last row exists so an operator can see the state without it costing a
running service.

## Where pm3 differs from PM2 on purpose

Every difference here was measured against PM2 7.1.3 first, and each one is a case where copying
the behaviour would hide something or lose something. Everything not in this table is meant to
match, and a difference found outside it is a bug.

| what | PM2 7.1.3, measured | pm3 | why |
| --- | --- | --- | --- |
| state dir, `logs/` and log files | `0755`, `0755`, `0644` | `0700`, `0700`, `0600` | an app's stdout is where a startup banner prints its connection string, and `dump.json` carries `env` verbatim. Measured before the rule: `DB_PASSWORD` in a `0644` dump, `0644` logs |
| when the process list is written | only on `pm2 save`. Measured with 3 apps: after `save`, `kill` leaves `dump.pm2` and `resurrect` restores **3 / 3**; without ever saving, there is no dump and `resurrect` restores **0** | the dump is written on every state change, so `kill` then `resurrect` restores what ran without a `save` (`pm3 save` exists for symmetry) | a `kill` that silently forgets the list is a recovery path that only works if someone remembered to run a second command earlier |
| a leak that a kill should not leave | no token to leak | `pm3 kill` keeps `daemon.token` (the next daemon adopts it); `pm3 update` is what invalidates it | adoption lets `doctor --fix` restart the daemon without locking every client out. Documented in Limitations: a leaked token survives `kill` **and** a reboot, so rotate it with `pm3 update` |
| the "I started a daemon" notice | stdout — which corrupts machine output: `pm2 jlist` with no daemon does not parse as JSON | stderr | `pm3 list --json` stays JSON while a person still sees the daemon appear |
| a partial `resurrect` | measured, one of two scripts deleted before `pm2 resurrect`: exit **0**, the app left `Process … restored`, and it ends `errored` with `pid 0` | exit 1, the app is named, and nothing claims it started | a script that does `pm2 resurrect && …` goes on as if the list were back; the exit code is the only part a script reads |
| targets on `describe` / `logs` / `flush` | the second name is silently dropped (`pm2 describe a b` describes `a`, exit 0) | every name is a target; a name that matches nothing is exit 1 | answering a smaller question than the one asked, silently |
| stopping many apps | `pm2 stop all` over 10 apps that ignore `SIGINT`: **17 380ms**, one grace after another | 20 apps in 1996ms: one shared grace period, escalating together | same end state, and the difference is only how long the operator waits. `scripts/test-halt-budget.sh` holds it |

## Limitations

- Native (`--target native`) only: it needs POSIX process, signal and file
  APIs.
- Linux/macOS: process memory and CPU are read from `/proc`, so resource
  reporting is Linux-specific. Supervision itself is POSIX.
- `kill_signal` accepts `SIGTERM`, `SIGINT`, `SIGHUP` and `SIGKILL`.
- `kill_timeout` is the graceful grace period, spent once. Measured, an app that
  ignores `SIGINT` with `kill_timeout = 3000` made `pm3 stop` take 6203ms and with
  `10000` take 20305ms: the tree wait used the whole budget and then the supervisor
  task was handed a fresh copy — while the tree is alive the task cannot have
  finished, so the second wait could only time out. Now `kill_timeout = 10000`
  answers in 10131ms and `0` in 105ms, and `scripts/test-halt-budget.sh` holds both
  ends: not less than the grace period asked for, and not twice it.
- **`pm3 kill` keeps the process list; `pm2 kill` deletes it.** The daemon writes
  `dump.json` after every state change, so there is nothing to lose by killing it,
  and `pm3 save` exists for a script that wants the write to have happened *now*.
  Measured, 20 apps each with its own `env`: `pm3 kill` → dump present, `pm3
  resurrect` → **20 records, 20 online, 20 live, every app's `env` its own**.
  PM2 7.1.3 the same way, 3 apps: with `pm2 save` first, `pm2 kill` leaves
  `dump.pm2` in place and `pm2 resurrect` brings back **3 / 3**; with **no**
  `pm2 save` there is no `dump.pm2` at all, and `pm2 resurrect` leaves **0
  records** — measured. So the difference is not what `kill` does but when the
  list is written: PM2 only on `pm2 save`, pm3 on every state change, which is why
  `pm3 kill && pm3 resurrect` restores what ran without anyone saving first, and
  why `pm3 kill` is not a way to clear the list (`pm3 delete all` is).
  `scripts/test-many-apps.sh` pins the pm3 side.

  An earlier version of this paragraph said `pm2 kill` *deletes* `dump.pm2`. That
  was wrong: it was read off a run that had never saved, where the file was absent
  before the kill too. The measurement above, with a save, is the one that answers
  the question.
- `compression_level` is refused rather than stored. The encoder in `moonbitlang/async/gzip`
  is a pure-MoonBit deflate with fixed parameters — there is no level to choose — and
  `pm2-logrotate` measured the same way has no such option either, always compressing at
  `zlib.Z_BEST_COMPRESSION`. It used to be accepted, written into the config and printed by
  `pm3 logrotate` while nothing read it, which is a defect in the interface rather than a
  limitation: an option that cannot change anything. A policy file that still carries the key
  keeps loading (dropping it as unknown would reset every other setting in the file), and the
  daemon names the ignored value once on its log.
- A policy file that does not parse is reported, not replaced. Measured, a `config.toml` with
  `retain = "many"` and `max_size = 8K` left the daemon rotating with `retain = 30`, logged
  nothing, and `pm3 config` printed the defaults under that file's own name; the next `pm3 set`
  then rewrote the file from those defaults, so the settings the user meant were gone. Now the
  daemon log, `pm3 logrotate`, `pm3 config` and `pm3 doctor` all name the parse error, and
  `pm3 set logrotate:…` **refuses to rewrite** a file it could not parse until it is fixed.
  `scripts/test-config-honesty.sh` holds both this and the refused key, including the repair.
- A dump written by a newer pm3 is read for the fields this build knows and keeps
  the rest: a save writes its own fields back into the record it loaded, so a
  rollback does not lose the newer build's settings. What it cannot do is *use*
  them — `unknown_app_fields` names them on load precisely so a user learns which
  settings this build is carrying without understanding. A record whose unknown
  field conflicts with what this build computes keeps the newer value, on the
  grounds that the newer build chose it deliberately.

## License

Apache-2.0.
