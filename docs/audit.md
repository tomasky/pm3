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
