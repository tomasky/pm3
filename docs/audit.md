# Audit log

The measurements behind the conclusions in the README. Each section is the finding as it
was written while it was being chased — what was measured, on which build, and what the
wrong answer looked like — kept verbatim so the number in the README can be traced to the
run that produced it. The README states the behaviour; this file is the evidence.

## An app that daemonizes is still stopped by `pm3 stop`

A program that forks a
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

## The daemon adopts its orphans, and reaps them

An app's forked worker outlives its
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

## Two clients on the same app: one lifecycle command at a time, per app

Two operators,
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

## The daemon's own restarts do not race a client's commands

The per-app lock covers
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

## `update` does not claim success when the list did not come back

`update` is `save` →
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

## A `resurrect` that cannot start every app says so and exits non-zero

Measured, 20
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

## `kill` arrives while a client is driving the same apps: the daemon it answered dies

**`kill` arrives while a client is driving the same apps: the daemon it answered dies.**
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

## A long stop does not block the other clients

`stop all` of twenty apps is ~2s of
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

## The grace period is paid once per stop, not once per app

**The grace period is paid only when the work refuses to leave, and it is paid per app,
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

## The reaper keeps up under load, and the window is short

Measured while stopping 20
daemonizing apps: at most **1** zombie under the daemon at any sample, and at the moment
`stop all` returned, 1 — drained **211ms** later. A single stop returns with the worker
still a zombie (4 of 5 trials) and it is gone within 100–500ms, ie within one reaper
tick. Measured during a storm — 60 restarts of five daemonizing apps, 1006 samples at
50ms — the peak under the daemon was **1** zombie, 55 of the ~60 workers were reaped
(the rest were killed while still children of a live root, so never adopted), and no
worker script survived `pm3 kill`. A reaper that reaped nothing would have left sixty.

## A stop of many apps signals them all first, then waits once

The graces overlap,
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

## A storm then a kill costs one grace per app, which is what "gone" means

Measured:
60 restarts of five daemonizing apps, then `pm3 kill` → the daemon is gone after
**8589ms**, five workers all `Z`, none running. An earlier reading of this same run said
"4 workers survived" — it had sampled 4s after the kill, while the halt was still
paying its five graces in turn. The measurement was wrong about a shutdown that was
working; the suite waited for the daemon before counting workers, and the wait is
`apps * 2500ms + 10s`, not a fixed 10s.

## A multi-app stop waits for the work it asked for

Measured, one daemonizing app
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

## Cost is measured against the machine's process count, not the app's

The tree walk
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

## Stop is idempotent, and its count is what the action was applied to

Measured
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

## A restart storm leaves one process per app

250 `pm3 restart`s across ten apps,
four trials: ten records, ten copies, no second daemon, and `pm3 kill` converges (all
copies gone in 1.5–3.8s, port closed, the daemon exited). The gap this checks is real
in the code — `supervise` records a pid, then reads `/proc/<pid>/stat` to record the
start time before storing `managed.proc`, and that read is an `async fn` — so a
`restart` landing inside it would find no process handle and a zero start time, signal
nothing, and spawn a second supervisor. The recorded-pid fallback in `stop_managed` is
what covers it. Measured, it does.

## The default log file names are PM2's

Measured, `pm2 logs` prints
`~/.pm2/logs/<name>-out.log` and `~/.pm2/logs/<name>-error.log`; pm3 wrote
`<name>-err.log`. Nothing failed: a script or a log shipper following PM2's name watched a
file nothing wrote, while pm3 created a second, empty one. The default is now
`<name>-error.log`. A record in `dump.json` keeps the path it was started with, so apps
already running are untouched — the name applies to the next start — and an explicit
`--err-file` still wins. `scripts/test-logs-tail.sh` asserts both names.

## Machine output is JSON and nothing else on stdout

**`--json` prints JSON, and nothing else on stdout.** Measured, `pm3 config apps --json` with
no config file printed a prose sentence on **stdout** and exited 0 — `… --json | jq` failed to
parse something pm3 had called success, and a script could not tell "no config file" from
"a config with no apps". That case is now exit 1 with the reason on stderr and nothing on
stdout; the human mode keeps the sentence. Measured across the machine-output commands with a
fresh home, stdout stays parseable or empty: `list --json`, `doctor --json`,
`config apps --json`, `version`, `logrotate`, `describe`. PM2 measured the other way once —
`pm2 jlist` with no daemon does not parse, because its spawn banner goes to stdout.

## A daemon that pm3 starts on its own is announced

`pm3 list` (or `ping`, or any
command) with no daemon starts one, which is what PM2 does — and PM2 says so:
`Spawning PM2 daemon with pm2_home=…`. That line goes to **stdout**, where measured it
corrupts machine output: `pm2 jlist` with no daemon does not parse as JSON. pm3 keeps the
fact and moves the stream — `pm3: spawning the daemon for <home> (no daemon was running);
its log is <path>` on stderr, so `pm3 list --json` stays JSON while a person still sees
the daemon appear. Measured, two clients racing their first command produce one line, not
two: the start lock admits one spawner.

## `kill` is idempotent, and it does not start what it is about to kill

Measured,
`pm3 kill` twice in a row exited 0 then **1**: the second landed while the first was still
tearing down and read `refused: the daemon is shutting down; nothing was done`, which
`pm3 kill && pm3 start` takes as a failure. A second measurement found a worse shape: after
the daemon was gone, `pm3 kill` **booted a daemon just to kill it** (the log gained a second
`New PM3 Daemon started`), so a `kill && start` script created the daemon its own `start`
was about to create. Both are gone: a shutting-down daemon answers `kill` with success
(its goal is already true), and the client never spawns for `kill`. `pm2 kill` measured
three times in a row exits 0 every time and never spawns.

## An interrupted restart leaves the app desired

`pm3 restart` is a stop and a start, and
its stop half used to write `desired_state = stopped` like `pm3 stop` does. Measured under the
kill/restart storm, a `kill` that landed after the batch stop and before the matching starts
left the last two records saying `desired = stopped`; the `resurrect` after the storm then
brought back **18 of 20**, and nothing named the two — the suite saw it as a 20-second timeout,
which is indistinguishable from slowness. A restart is not a decision to stop, so its stop now
keeps the app desired; `pm3 stop`'s stop still clears it (both are asserted in
`daemon/miss_wbtest.mbt`, and the storm suite went 6/6 after the fix where it had failed 1 run
in 3).

## The daemon reaps its own children

Measured after the storm: zero zombies whose
parent is the daemon. Zombies elsewhere in the container are pid 1's business — this
box's pid 1 is `express-agent serve`, which does not reap, and 700 of them had piled
up by the end of the audit. A zombie is not a live process: it holds no descriptor and
no port, `kill -0` still succeeds on it, and its `/proc/<pid>/cmdline` is empty, which
is why `pm3 doctor` does not count one as a daemon. Anything that asks "is it still
running" has to say which question it means.

## What PM2 7.1.4 changed, and why none of it lands here

7.1.4 is a dependency bump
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

## What a writable state directory buys an attacker

Measured with `PM3_HOME` at `0777` owned by root while pm3 ran as `nobody`, and a second
unprivileged account doing the writing. What the directory mode buys is not the directory —
it is the two files inside it, both of them content.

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

Measured after: a `0777` home serves and the app runs; a planted `0600` token owned by another
user starts no daemon; a planted dump starts nothing (`resurrected 0 process(es)`); a `0700` home
owned by the daemon's user is quiet and `doctor` is clean. `scripts/test-state-dir-security.sh`
holds those four, and needs root and the `nobody` user — it says SKIP out loud otherwise.
Against the pre-fix build it fails at the control, because that build served from a `0777` home
without saying anything.

## A managed log path is opened by path after every rotation

Measured with a state directory another user could traverse and a `logs/` they could write —
the shape a shared volume produces, or a `chmod 777` by hand — and a link planted on an app's
log path.

A managed log is opened by path again after every rotation, and `open(2)` follows a symlink.
Measured, with a state directory another user could traverse and a `logs/` they could write — the
shape a shared volume produces, or a `chmod 777` by hand:

```
user `daemon` plants  logs/a-out.log -> <a file of someone else's>
the app writes its banner                  the target file grows: 16 bytes became 38, owned by
                                           root, while the daemon ran as `nobody`
```

## A log path the user chose

Measured with `--out-file` in a world-writable directory: a file or link another account made,
and the same link made by the daemon's own user, which is a decision and not an attack.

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

```
PM3 log: removed a symlink at …/app.log owned by uid 1, not by this daemon's user: a log opened
         by path would follow it into a file another account chose
```

The owner is read with `lstat`, not `stat`: the first version of this asked `file_uid`, which
follows the link and answers the *target's* owner — so a link planted by another user looked like
the daemon's own whenever the target belonged to it, and the attack went through with a warning
saying it would.

## The connection cap and the silent daemon

The numbers behind the cap and the three client cases. Both were measured against a socket
that accepts and never answers, without the kernel being involved at all.

    list exit=1 :  >>>> In-memory pm3 is out-of-date, do:
    kill exit=0 : refused: the daemon is serving 128 connections already

`kill` reported success for having done nothing, `list` blamed the build, and the
daemon went on supervising apps nobody could reach with `SIGKILL` as the only way
back in. With the deadline, control returned after 4s while the flood was still
holding all 128. A refusal now says `refused: …`, exits non-zero, and is never
read as version skew — the client checks the prefix rather than treating every
failure as "old daemon".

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

## Log rotation, memory and the restart budget, measured

Five measurements under one heading: a disk that fills and recovers, memory samples the dump does
not carry, the restart budget a memory restart spends, the `stop_exit_codes` status, and a cron
trigger waited out rather than read back.

**A full disk is survivable, and counted.** The daemon reports
`log write failed for …: No space left on device` once every five seconds, keeps supervising, and
on recovery says `log writes to … work again (2577888 bytes were dropped while the file would not
take them)`. The count is the point: a gap that is counted is a different thing from a gap that is
silent. `scripts/test-disk-full.sh` fills a tmpfs and frees it *under the writer*, because a
measurement with an app that writes a fixed number of lines and sleeps is measuring the app.

**A sample is not state, so it is not saved.** `dump.json` carries `"memory":"0"` for an app
holding 8.1mb; the live number is the daemon's answer — `pm3 list --json` says `8466432` where the
kernel says `VmRSS=8268kB` — and that is what `max_memory_restart` compares against.

**A restart the operator cannot explain is indistinguishable from a crash**, so the limit names
itself: `App [f1:0] memory 73.3mb over max_memory_restart 20.0mb, restarting`. Without that line
an app over a 20M limit restarted six times in twelve seconds and the log said only
`Stopping app:f1 id:0`, as if the app had chosen to stop.
`scripts/test-memory-restart.sh` measures both halves — an app over 20M must restart *and* the log
must name the number, and an app holding ~90MB under a 900M limit (`94072832b`) must be left alone.

**A memory restart also pays for itself.** With `min_uptime = 10000`, `max_restarts = 2` and a
limit the app always crosses, the first version reached `status=online restarts=8 unstable=0`:
`restart_managed` added to `restarts` directly instead of through `record_restart`, so the number
a user watches rose while the number that decides anything stayed at zero. Now the same app reaches
`errored restarts=2 unstable=2` — it stops at the number written — while an app whose runs outlast
`min_uptime` still restarts freely (`online restarts=4 unstable=0`). `scripts/test-memory-budget.sh`
measures both, because each is the other's false pass.

**A listed exit code is an intentional exit.** PM2 folds a `stop_exit_codes` entry into `stopping`
alongside "the user asked" and `autorestart = false`, then sets `STOPPED_STATUS`
(`lib/God.js:447`); measured:

```
exit 0 listed:   restarts=0 unstable=0 status=errored   ← before
exit 0 listed:   restarts=0 unstable=0 status=stopped   ← now
exit 3 unlisted: restarts=5 unstable=5 status=errored
exit 0, no list: restarts=5
```

`errored` is what alerts are built on, so a poller finishing its work would page someone every time
it did exactly what it had been told. `scripts/test-stop-exit-codes.sh` measures all three, because
each is the others' false pass.

**A cron trigger is measured by waiting out a boundary**, not by reading the policy back: a
scheduler that never fires looks exactly like one with nothing due. With
`rotate_interval = "0 * * * * *"` and `max_size` far above what the app writes, a rotation in the
window can only be the schedule: `rotated: r1-out__2026-12-03_23-24-00.log (28501 bytes)`, and the
live log resumes afterwards. The first version used the five-field `"0 * * * *"` and reported the
scheduler silent — that is an *hourly* clock: from 00:00:30 the next five-field fire is 3570s away
against 30s for the six-field form, a factor of sixty in rotation frequency from one character.
`pm3_test.mbt` pins both forms against that clock.

The budget is not a trap either: `pm3 restart` on the errored app gives
`online restarts=1 unstable=0` — a fresh budget, not one already spent — and six seconds later it
has spent that one too (`errored restarts=3 unstable=2`). A limit only `pm3 delete` could clear
would turn an automatic restart cap into manual data loss.

## `--env` at restart replaced the environment instead of adding to it

Measured: `pm3 start e --env A=1 --env B=2`, then `pm3 restart e --env A=9`. The restart answered
`restarted 1 process(es)` and the app came back with `A=9` and **no `B`** — `apply_start_opts` did
`app.env = env`, and the running process confirmed it (`A=9` alone in its environment). Nothing in
the flag's documentation ("set an environment variable") or in PM2 says a restart clears what the
app already had: `pm2 restart --update-env` merges, plain `pm2 restart` keeps the stored one.

`--env` now merges. Measured on the *process*: `A=1 B=2` → `restart --env A=9` → `A=9 B=2`. A new
app's map is empty, so `pm3 start` is unchanged.

`scripts/test-lifecycle-options.sh` holds it, together with the rest of the contract: `--env B=`
sets an empty value rather than deleting, a word without `=` is refused with
`pm3: --env expects KEY=VALUE` and exit 1, and dropping a variable takes a new record (`delete`
then `start`). Reverse-verified against `a911adb`:
`FAIL: --env at restart dropped a variable the app already had: A=9`.

## A log file that is gone was dropped from the answer

Measured on both sides with `--out-file …/t.log` and the file then deleted: `pm2 logs t --nostream`
lists only the remaining `t-error.log` and says nothing, and with both deleted it prints the header
and exits 0. pm3 did the same, so the reader asked for one app's logs and got a smaller set with no
reason.

The path is now named on stderr — `pm3: /…/t.log is gone; the app still writes to the file it
opened, and the path comes back when the log rotates (`pm3 reloadLogs`) and the app writes again`
— and the read still exits 0, because the lines that are there are real and PM2 exits 0. A
separate `print_notice` writes to stderr without setting the CLI's failure flag.

Both halves of the message are measured: `reloadLogs` alone does **not** recreate the path, because
rotation happens on the next write (a writing app: file back with 4 lines and the notice gone; a
silent app: still missing). `scripts/test-logs-tail.sh` checks the notice, that it is not on
stdout, the exit code, and the recovery. Reverse-verified against the previous build:
`FAIL: the missing log file was not named`.

## A log stream whose daemon went away said nothing

Measured, killing the daemon mid-stream: `pm2 logs` 7.1.3 printed nothing more and never exited
(still running at a 15s `timeout`), and pm3 behaved identically — a person watching cannot tell a
quiet app from a daemon that is gone. Silence plus a hang is the two worst answers at once.

The stream now pings once a second (`try_call` with `cmd_ping`, a 1s bound); `Reach::Absent` prints
`pm3: the daemon is gone; still following the log files it left (Ctrl-C to stop)` on stderr, once,
and keeps following — a `SIGKILL`ed daemon leaves its apps running and their files still grow.
`daemon.port` is not the signal: a `SIGKILL`ed daemon never removes it. A quiet daemon prints
nothing extra (measured: empty stderr over a 4s stream).

`scripts/test-logs-tail.sh` requires the notice on stderr within 15s, not on stdout, with the
stream still running. Reverse-verified: `wait_until: still false after 15151ms: grep -q the daemon
is gone …/watch.err`, `FAIL: the stream never said the daemon was gone`.

## Scale knobs that were measured and then removed

`test-kill-under-load` grew a `PM3_TEST_TRIALS` knob, and the obvious next step was
`PM3_TEST_APPS`. Both were dropped after measuring what more scale buys:

| raised to | result |
| --- | --- |
| `PM3_TEST_TRIALS=8`, two runs (16 interleavings) | all pass, nothing the four trials do not find |
| `PM3_TEST_CLIENTS=16` | all pass, still one daemon |
| `PM3_TEST_FLOOD=400` | 128 connections held, 272 refused — the designed cap, not a defect |

Every race in this document appeared at twenty apps, on trials 1 and 3 of 4. The two knobs that
remain (`PM3_TEST_CLIENTS`, `PM3_TEST_FLOOD`) are there because their subject *is* the number. A
suite should pin what is known, not buy insurance against what is not.

## A command that was slow enough to be sent twice

`pm3 delete a` issued while `restart all` held the app lock answered `no such process` for an app
that existed — and deleted it. Instrumented for one command, the daemon log showed two requests:

```
DEBUG delete args=[a] apps=1 missing=[] table=[a, b, c]
DEBUG delete args=[a] apps=0 missing=[a] table=[b, c]
```

The client's no-answer loop (`client/ipc.mbt`) resends every 250ms so a daemon that is *working* is
not called dead. Right for a read, wrong for anything else: the first copy deleted the app, the
queued copies arrived after it was gone, and the client printed whichever answer arrived first
(measured: 4 of 6 runs on the pre-fix binary). A duplicated `restart` pays its grace twice.

- **Only a read is resent** — `ping`, `version`, `list`, `describe`, `get_logrotate`, `get_config`.
  The one mutation that may still be resent is one whose daemon has gone away, which the port file
  answers without a request.
- **The first attempt gets a 30s floor** for a command that changes state: the 5s default is what
  made the delete give up, and with the resend gone a small budget would only turn that wait into
  `accepted the connection and never answered` for work that had been done.

`scripts/test-command-once.sh`: six deletes into a `restart all` of three apps with
`--kill-timeout 3000`, each answering `deleted 1 process(es)` and leaving the app gone, plus a read
during the same restart. Reverse-verified: the pre-fix binary fails on trial 1 or 2 of every run.

## `kill`'s halt wrote `desired=stopped` and restored it in memory only

The storm suite failed again with the same line (`a18 desired= stopped status= stopped`,
`resurrect` restoring 19 of 20), so the generation guard had closed one path and not the firing
one. A temporary trace in the supervisor's exit branch, run over six trials, caught the writer
once: `TRACE a18 gen=1 cur=1 code=-2` — the app's **own current** supervisor (`gen == cur`), on its
child's `SIGINT`, writing because `should_restart` was false, which meant `wants_stop()` was
already true.

The halt did that. `halt_all_managed` snapshotted every `desired_state`, called
`stop_all_managed` (which writes `stopped` for each app), and restored the snapshot afterwards.
Inside a `kill` the code after the batch may never run, and a supervisor waking in the middle
saves `stopped` for itself. One app is exactly what lands between the batch's save and the
daemon's death.

It is now `stop_all_managed(state, apps, keep_desired=true)`: nothing is written that would have
to be undone, and `begin_stop` also sets `restarting`, so the supervisor skips the record. Measured:
the same traced binary passes **8 runs in a row** and the trace never fires again. The shutdown
path (`daemon.mbt:1473`) is its only caller. `daemon/miss_wbtest.mbt` states the invariant — "a
kill's halt never writes desired_state" — with a plain `stop` as the control.

## A restart's old supervisor wrote over the record of the new one

`test-kill-under-load` failed in a full run: `resurrect` answered success and 19 of 20 apps came
back, with the dump showing `a18 desired= stopped status= stopped` — something had written over a
start that had just happened. The sequence in `daemon/supervisor.mbt`: `restart_managed` stops the
app (setting `restarting = true`), the **old** supervisor wakes from `proc.wait()`,
`start_managed` clears `restarting` and spawns the next supervisor, and the old one then reaches
`if managed.restarting` — now false — falls through to `should_restart`, and writes
`desired_state = stopped`.

`restarting` is a flag on the record, so it cannot say *which* supervisor is looking at it.
`Managed.generation` can: `start_managed` bumps it and hands the number to its supervisor, and an
exit whose number is no longer the record's is logged and dropped without touching anything.
Measured: 1 run in 2 failed before, 7 runs in a row pass after (the storm suite's own four
interleavings), and the other eight lifecycle suites pass.

The suite prints the dump's `desired` and `status` for apps that are not online when it fails,
because "left behind because its wish was `stopped`" and "started and died" are different bugs and
the table alone cannot tell them apart. That line is what identified both of the last two findings.

## `doctor` called a corrupt process list `ok`

Measured with `not json` written into `dump.json`, which is the file `resurrect` restores:

```
│ dump.json │ ok │ writable, 9 B │          exit 0
```

while the daemon's own log for the same file said `does not hold a pm3 process list; ignoring it`.
The check measured the mode and the size and never opened the file, so the one tool a user reaches
for when something is wrong was the last place that would have said anything.

`doctor` now reads and parses it (`holds_process_list`, the same `app_records_from_json` the daemon
loads with):

```
│ dump.json │ fail │ it does not hold a pm3 process list (9 B); `resurrect` will restore nothing — remove it, or restore a backup │
```

and exits 1. Measured: healthy `exit 0`, corrupt `exit 1` with the line, `[]` (a valid empty list)
`exit 0`, and after restoring the backup `exit 0` again.

`scripts/test-dump-forward-compat.sh` holds it — the suite is about what a dump may contain, and
"nothing that parses" is one of those things. Reverse-verified against `a911adb`: `FAIL: doctor
exited 0 for a dump that is not a process list`.

## A cron schedule fired once and then stopped

Measured with a six-field pattern, `pm3 start c --cron-restart '*/5 * * * * *'`:

| | t+10s | t+20s | t+30s |
| --- | --- | --- | --- |
| PM2 7.1.3 | 3 restarts | 5 | 7 |
| pm3, before | **1** | 1 | 1 |
| pm3, now | 3 | 5 | 7 |

After a fire the loop cached `-1` — "nothing scheduled" — as the next time for that pattern. That
is a cache *hit* (`cached == expr`), so it was never recomputed, and the only thing that cleared
the entry was the app being `!is_online()` on a later pass — which a restart that finishes within
the same second never is. The feature worked exactly once and then went quiet, which the existing
suite could not see: it used a five-field pattern and fired at minute boundaries, where the app
does happen to be offline on a later pass.

The entry is now removed after a fire, so the next pass computes the next time from the current
clock — what a schedule is. `scripts/test-cron-restart.sh` gained a seconds-level case that
requires three restarts in twenty seconds (`restarts_at_least_three` as a polling predicate, not a
`test "$(field_of …)" -ge 3`, which would expand once and never look again). Reverse-verified
against `a911adb`: `FAIL: the cron schedule fired 1 time(s) and stopped — a schedule is not a
one-shot`.

## A target that is both a name and an id went to the id

An app *named* `1` and an app whose `pm_id` is 1 can both exist — pm3 allows the name, and PM2
does too. Measured with both running:

| | `stop 1` | `describe 1` |
| --- | --- | --- |
| PM2 7.1.3 | stops the app named `1`, leaves the other online | describes the app named `1` |
| pm3, before | stopped the app with `pm_id` 1 — a different app — and answered `stopped 1 process(es)` | `Describing process with id 1 - name other` |

The id was tried first in both `lifecycle_targets` and `app_target`. A name is what someone typed
and it is stable; an id is positional and moves as the list is edited. The order is now name, then
id, then namespace (for lifecycle commands only — `describe` and `flush` take processes).

Measured after the change: `pm3 stop 1` stops `1` and leaves `other` online, `pm3 describe 1` says
`id 0 - name 1`, and an id still resolves when no app has that name (`pm3 restart a 0` from the
lifecycle suite still restarts one process, not two).

`scripts/test-multi-target.sh` gained the case. Reverse-verified against `a911adb`:
`FAIL: describe 1 described the wrong app: pm3: no such process: 1`.

## A process list that could not be written said nothing

`write_file_atomic` swallowed its own failure, and `DaemonState::save` ignored the result. Measured
on a 2 MiB tmpfs filled to the last byte:

```
$ pm3 start b
started b (pm_id 1)        exit 0
$ pm3 list --json          b online
$ json of dump.json        ["a"]      ← the record never reached the disk
$ grep -c "could not write" pm3.log
0                          ← and nothing said so
```

The app really had started, so the answer is not a lie about the process — but the file `pm3
resurrect` reads was a state behind, and a crash or a reboot at that moment would have lost the
record of an app that was running. The same is true of every state change while the disk is full,
and a full disk changes state twice per stop and start.

`write_file_atomic` answers `Bool` now, and `save` says it in the daemon log — **once** per
stretch, with a matching line when writes work again, because a save happens on every state change
and a per-attempt line would be a flood:

```
could not write …/dump.json: the process list on disk is stale, and `resurrect` will restore what it last held
writes to …/dump.json work again; the process list on disk is current
```

Measured: three starts against a full disk produce one line, freeing the space produces one
recovery line and a current dump. `scripts/test-disk-full.sh` gained the phase — it mounts a
second tmpfs for the state directory, because the dump has to sit on the full filesystem for this
to be the question at all — and asserts the report, its once-ness, that the stale copy is stale,
and the recovery. Reverse-verified against `a911adb`: `FAIL: a dump that could not be written was
not reported`.

## A request character on a read boundary was lost in silence

The daemon read a request line in 4096-byte chunks and decoded each chunk as it arrived. Measured
with a raw socket, a `ping` whose three-byte `€` starts at byte 4094, 4095 or 4096 of the line:

| `€` starts at byte | before | now |
| --- | --- | --- |
| 4093 (inside one chunk) | answered `pong` | answered `pong` |
| 4094, 4095 (straddles the boundary) | **nothing** — the client waited out its own timeout | answered `pong` |
| 4096, 4097, 8190 | answered `pong` | answered `pong` |

The daemon kept serving everyone else, so from outside there was nothing to see: one request
vanished. No `pm3` command is likely to build such a line — it takes a request longer than 4 KiB
with a multi-byte character at exactly the wrong offset — which is why this is a socket-level test
rather than a CLI one.

The reader now accumulates raw bytes, searches them for the newline (one byte, never inside a
multi-byte sequence) and decodes the finished line once. The 8 MiB `max_request_bytes` bound is
unchanged and still enforced by name: a 9 MiB request answers
`request too large: the limit is 8388608 bytes`.

`scripts/test-request-encoding.sh` drives the socket directly, at 4093/4094/4095/4096/4097/8190,
then the oversized request, then `pm3 ping` to prove the daemon survived it. Reverse-verified
against `a911adb`: `ConnectionResetError … FAIL: the request reader has a byte boundary`.

## A numeric option that did not parse was replaced with the default

The same sweep as below, done on the *values* rather than the option names. Measured:

| command | pm3, before | PM2 7.1.3 |
| --- | --- | --- |
| `pm3 start a --max-memory-restart 100X` | exit 0, `started a (pm_id 0)`, `max_memory_restart: 0` | exit 1, `Verify "max_memory_restart" with regex failed` |
| `pm3 start a --max-restarts abc` | exit 0, recorded 16 | exit 1, `Expect "max_restarts" to be a typeof [object Number]` |
| `pm3 restart a --restart-delay abc` | exit 0, recorded 0 | exit 1 |
| `pm3 start a --stop-exit-codes 0,abc` | exit 0, recorded `[0]` | exit 1 |
| `pm3 start a --kill-timeout -5` | exit 0, recorded 1600 | exit 0, accepts it |

`max_memory_restart: 0` is the worst of these: the user wrote a limit and got no limit, with a
success message. The helpers `opt_int`/`opt_size` returned the fallback on a parse failure and
`apply_start_opts` — which already returned "why an option could not be applied" — only reported
the cron pattern. Both helpers are gone; every numeric option now pushes a named problem and the
value is not written:

```
pm3: max_memory_restart: 100X is not a size (100K, 100M, 1G, or a number of bytes)
pm3: max_restarts: abc is not a whole number (0 or more, with no suffix)
pm3: stop_exit_codes: abc is not a whole number (a comma-separated list like 0,2)
```

`restart` checks the options **before it stops anything**, through `opts_problem`, which applies
them to a throwaway `App` — the same code path, so there is no second validator to drift. Measured
on a refused restart: exit 1, pid unchanged, `restarts` still 0.

`--kill-timeout -5` is the one place pm3 is stricter than PM2, which accepts it: a negative grace
period would be silently turned into the default, and there is nothing to lose by refusing. It is
in the README's differences table.

`scripts/test-option-effects.sh` holds all of it — five bad values, the refused restart, and the
control that `--max-memory-restart 100M --max-restarts 3 --kill-timeout 2000` is recorded as
`104857600 3 2000`. Reverse-verified: `FAIL: --max-memory-restart 100X: exit 0 (wanted 1) —
started bad-maxmemoryrestart (pm_id 0)`.

## An option that is stored and never read

`compression_level` (refused rather than stored, above) is one instance of a shape, so the whole
`start` option surface was swept for it: every name `pm3 start --help` lists, traced to the field it
sets, and measured by its *effect* rather than by the field being read. All twenty reach one, and
the ten whose effect a person can see are pinned:

| option | effect measured |
| --- | --- |
| `--cwd` | a relative file the app writes lands in the app's directory |
| `--log-date-format` | the out log line carries the rendered date |
| `--time` | the out log line carries an ISO timestamp |
| `--merge-logs` | stderr reaches the *out* file, the error log stays empty; the control keeps them apart |
| `--stop-exit-codes 0` | `exit 0` is a clean stop: `stopped`, restarts 0 |
| `--no-autorestart` | `stopped` and not relaunched, restarts 0 |
| `--interpreter-args` | `sh -x` writes its trace to the error log |
| `--node-args` | the same, by alias |
| `logs --timestamp` | a line written *after* the tail carries `YYYY-MM-DD-HH:mm:ss `, a custom format is honoured |
| `logs --raw` | the `id|name |` prefix is dropped |

`logs --timestamp` decorates the stream and not the tail, exactly as PM2 7.1.3 does:
`printLogs` takes the format and never uses it (`lib/API/LogManagement.js:260`) while the stream
path does use it (`lib/API/Log.js:163`). Two `logs` options PM2 accepts are refused by pm3 with
`unknown option` — `--json`, `--format` (`--highlight` too): loud, not quiet, and in Limitations.

`scripts/test-option-effects.sh` is the guard. Reverse-verified with a binary that parses
`--merge-logs` and drops it: `wait_until: still false after 15347ms: grep -q err-line …/m-out.log`,
`FAIL: --merge-logs: stderr did not reach the out log`.

## A start that cannot work, and a restart of a script that is gone

Three shapes, measured against PM2 7.1.3 first:

| what was run | PM2 7.1.3 | pm3, before |
| --- | --- | --- |
| `pm2 start ./dir` | exit 0, app `errored` | exit 0, `started d (pm_id 0)`, app `errored` |
| `pm2 start ./noexec.sh` (mode 644) | exit 0, app `errored` | exit 0, `started ne (pm_id 1)` |
| script deleted, then `pm2 restart a` | exit 0, app `errored` | exit 0, `restarted 1 process(es)`, `errored` after sixteen restarts |

`daemon/resolve.mbt` `resolve_start_spec` now refuses `Script is a directory: <path>` whatever the
interpreter is (the default for an extension-less path is `node`, so `pm3 start ./dir` was being
run as `node <dir>`), and `Script is not executable: <path> (chmod +x it, or name an interpreter
with --interpreter)` only when the script is exec'd directly. Nothing is recorded for a refused
start.

`restart` resolves every target before it stops anything: what can run is restarted, what cannot is
named, and the exit code is 1.

```
$ pm3 restart all            # three apps, one with its script deleted
pm3: restarted 2 process(es); could not restart b: Script not found: /tmp/…/b.sh
```

The app whose script is gone keeps running on the pid it had — PM2 stops it and restarts into
`errored`, and throwing away a process that is still serving to reach a row that says `errored` is
the loss, not the fix. That part is a deliberate difference, in the README table with the rest.

`scripts/test-start-refusals.sh` holds all five cases. Reverse-verified against the pre-fix
binary: `FAIL: a directory: exit 0 (wanted 1) — started d (pm_id 0)`.

## dump.json is written atomically, and the lock is not

The write rules for the state-directory files are a table in the README. Two of the bugs
behind it were measured here: the process list being torn while a client read it, and the
stretch in which a daemon is running but not yet answering.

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
