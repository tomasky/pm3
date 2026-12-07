///|
/// The process supervisor.
///
/// One coroutine per managed app runs the spawn → wait → (maybe) restart
/// loop. Child stdout/stderr are pipes pumped into the app's `LogSink`s, which
/// is what lets the daemon rotate logs without touching the child.

///|
/// Insert `stamp` before every line of `data`, given whether the first byte
/// of `data` starts a line. Returns the line-start state for the next chunk
/// — true when `data` ends with a newline — and the stamped bytes.
///
/// This is the pump's approximation of PM2's ProcessContainer, which stamps
/// each `write()` call; the pump only sees pipe chunks, so it stamps each
/// line, which is the same thing for one-line-per-write logging.
fn stamp_lines(
  at_line_start : Bool,
  data : Bytes,
  stamp : Bytes,
) -> (Bool, Bytes) {
  let n = data.length()
  if n == 0 {
    return (at_line_start, data)
  }
  let ends_with_newline = data.unsafe_get(n - 1) == b'\n'
  let stamp_len = stamp.length()
  if stamp_len == 0 {
    return (ends_with_newline, data)
  }
  // One stamp per line start: position 0 when the previous chunk ended on a
  // newline, plus one after every newline that is followed by more bytes.
  let mut count = if at_line_start { 1 } else { 0 }
  for i in 1..<n {
    if data.unsafe_get(i - 1) == b'\n' {
      count = count + 1
    }
  }
  let out = FixedArray::make(n + count * stamp_len, b'\x00')
  let mut j = 0
  for i in 0..<n {
    if (i == 0 && at_line_start) || (i > 0 && data.unsafe_get(i - 1) == b'\n') {
      for k in 0..<stamp_len {
        out[j + k] = stamp.unsafe_get(k)
      }
      j = j + stamp_len
    }
    out[j] = data.unsafe_get(i)
    j = j + 1
  }
  (ends_with_newline, out.unsafe_reinterpret_as_bytes())
}

///|
/// Run a per-app background task, reporting a failure on the daemon log
/// instead of failing the daemon's task group: with `allow_failure=false`
/// (the default) a single raise in a child would cancel every other task in
/// the group, taking the whole daemon down with it.
async fn guarded(name : String, body : async () -> Unit) -> Unit {
  body() catch {
    e => daemon_log("\{name} failed: \{e}")
  }
}

///|
/// Copy a child pipe into a log sink until EOF.
///
/// When `log_date_format` is set — PM2's `--time` / `--log-date-format` —
/// every line is written with the formatted wall-clock time in front of it
/// (`2026-10-16T06:07:52: message`), the way PM2's ProcessContainer does.
async fn pump(
  reader : @process.ReadFromProcess,
  sink : LogSink,
  log_date_format : String,
) -> Unit {
  defer reader.close()
  let stamping = log_date_format.length() > 0
  let mut at_line_start = true
  while true {
    match reader.read_some(max_len=65536) {
      None => break
      Some(bytes) => {
        let data = if !stamping {
          bytes
        } else {
          let now = @async.now() / 1000L
          let stamp = @utf8.encode(
            @pm3.format_timestamp(now, pm3_local_offset(now), log_date_format) +
            ": ",
          )
          let (next_start, stamped) = stamp_lines(at_line_start, bytes, stamp)
          at_line_start = next_start
          stamped
        }
        // A log file can refuse the data — a full disk, most likely. Dropping
        // the chunk must never break this drain: if the pump died, the app's
        // stdout would hit a closed pipe and the app would be killed by its
        // own logging. PM2 likewise keeps the app running and loses the
        // lines; the sink reports the failure itself.
        sink.write(data) catch {
          e => sink.note_write_failure(data.length(), "\{e}")
        }
      }
    }
  }
}

///|
/// How long to wait for a process the kernel has already had `SIGKILL` sent to be
/// reaped. It cannot ignore that signal, so this is not a grace period — it is the
/// scheduler and the parent's `wait()` getting to it.
let reap_grace_ms : Int32 = 2000

///|
/// Sleep for `total_ms`, waking early when a stop is requested.
async fn interruptible_sleep(app : @pm3.App, total_ms : Int32) -> Unit {
  // The deadline is the wall clock, not a sum of the sleeps asked for, for the same
  // reason as `wait_members_gone`: a counter is only right while every sleep is
  // exact. Measured after this, `restart_delay = 2000` pauses 2s — and it paused 2s
  // before it too, so this is the shape of the answer rather than a fix for it.
  let deadline = @async.now() + total_ms.to_int64()
  while !app.wants_stop() {
    let left = deadline - @async.now()
    if left <= 0L {
      return
    }
    @async.sleep(if left < 50L { left.to_int() } else { 50 })
  }
}

///|
/// PM2's exit line for `App::exit_code` observation:
/// `App [name:id] exited with code [c] via signal [s]`.
///
/// `code` is what the supervisor's `wait()` returned; negative means the
/// process died to a signal, and PM2 prints `0` for those because the JS
/// exit code is `null`. Natural exits print their code and PM2's
/// `kill_signal || 'SIGINT'` fallback.
fn app_exit_line(app : @pm3.App, code : Int32) -> String {
  let (shown_code, signal) = if code < 0 {
    (0, signal_name(-code))
  } else {
    (code, "SIGINT")
  }
  "App [\{app.name}:\{app.pm_id}] exited with code [\{shown_code}] via signal [\{signal}]"
}

///|
/// The spawn/wait/restart loop for one app. Returns when the app is stopped,
/// deleted, or has exhausted its restart budget.
async fn supervise(
  group : @async.TaskGroup[Unit],
  state : DaemonState,
  id : Int32,
  generation : Int32,
) -> Unit {
  while state.running {
    let managed = match state.get(id) {
      None => break
      Some(m) => m
    }
    let app = managed.app
    // `restarting` is the restart's own stop: this supervisor is the one being replaced, so it
    // neither relaunches the app nor touches `desired_state` — `restart_all_managed` starts the
    // next one.
    if app.wants_stop() || managed.restarting {
      break
    }
    let out_sink = state.sink_for(app.out_log)
    let err_sink = if app.merge_logs {
      out_sink
    } else {
      state.sink_for(app.err_log)
    }
    let (read_out, write_out) = @process.read_from_process()
    let (read_err, write_err) = @process.read_from_process()
    // PM2 recomputes `version` from the app's package.json on every launch,
    // so a redeploy that bumps the version is reflected on the next restart.
    let base = if app.cwd.length() > 0 {
      app.cwd
    } else {
      match @env.current_dir() {
        Some(dir) => dir
        None => ""
      }
    }
    app.version = @pm3.find_package_version(app.script, base)
    app.username = @pm3.current_username()
    let (cmd, argv) = app.command_line()
    let cwd : StringView? = if app.cwd.length() > 0 {
      Some(app.cwd)
    } else {
      None
    }
    daemon_log("App [\{app.name}:\{app.pm_id}] starting in -fork mode-")
    // Through `setsid(1)` when the machine has one: the app then leads its own
    // session and process group, and `stop_managed` can name a group the root's
    // death does not dissolve. `arg(0)` of the new process is the app's own
    // command, because `setsid` execs in place — measured, the app reports its
    // own pid as both pgid and sid, so `app.pid` is still the app.
    let (spawn_cmd, spawn_argv) = if state.setsid_path.length() > 0 {
      let argv2 : Array[String] = [cmd]
      argv2.push_iter(argv.iter())
      (state.setsid_path, argv2)
    } else {
      (cmd, argv)
    }
    let proc = @process.spawn(
      group,
      spawn_cmd,
      spawn_argv,
      extra_env=app.env,
      stdout=write_out,
      stderr=write_err,
      cwd?,
      cancel_handler=@process.graceful_cancel(timeout=app.kill_timeout),
      no_wait=true,
    ) catch {
      e => {
        read_out.close()
        read_err.close()
        // A launch that never got a process: the record is dead from birth, the way an app
        // that execs-and-fails lands in PM2. Measured under a loaded box, this is what a
        // `resurrect` that reported twenty processes and left nineteen running looked like, and
        // it left nothing in the log to say why — a fork that fails is worth a line even when
        // the table already says `stopped`.
        daemon_log("App [\{app.name}:\{app.pm_id}] could not be launched: \{e}")
        app.mark_exited(-1)
        break
      }
    }
    app.mark_started(proc.pid)
    // The group the app leads, recorded at launch and kept past its death: this is
    // what a daemonizing app leaves behind for a stop to find.
    if state.setsid_path.length() > 0 {
      app.group_id = proc.pid
    }
    // Record the identity that goes with the pid: a later `resurrect` can
    // only clear an orphan of ours if it can show the pid is still the
    // process started here, and not one that recycled the number.
    app.pid_start = match read_proc_stat(proc.pid) {
      Some(stat) => stat.start
      None => 0L
    }
    app.group_start = app.pid_start
    managed.proc = Some(proc)
    // Persist the pid and its identity right away: a daemon killed with
    // SIGKILL leaves no chance to save it later, and without it `resurrect`
    // cannot tell its own orphan from the next app that starts on the same
    // port.
    state.save()
    daemon_log("App [\{app.name}:\{app.pm_id}] online")
    // Reset the CPU sample baseline: a new pid has a fresh tick counter.
    managed.last_cpu_ticks = 0L
    managed.last_cpu_at = 0L
    // The pumps are per-app plumbing: whatever happens to them (a broken
    // pipe, a log file the daemon cannot write) must not fail the daemon's
    // task group — that would cancel every other task in it — so each runs
    // under `guarded` and only reports.
    group.spawn_bg(() => {
      guarded("log pump for \{app.name}", () => {
        pump(read_out, out_sink, app.log_date_format)
      })
    })
    group.spawn_bg(() => {
      guarded("log pump for \{app.name}", () => {
        pump(read_err, err_sink, app.log_date_format)
      })
    })
    let code = proc.wait()
    // A restart has replaced this supervisor: its child's exit says nothing about the app the
    // new supervisor is starting, and writing the record here is what turned a restart into
    // `desired=stopped` under a kill (see `Managed.generation`).
    if managed.generation != generation {
      daemon_log(app_exit_line(app, code))
      break
    }
    app.mark_exited(code)
    managed.proc = None
    daemon_log(app_exit_line(app, code))
    if managed.restarting {
      // The stop half of a restart: the exit is not a crash, and the start that follows is not
      // this supervisor's job.
      break
    }
    if app.should_restart(code) {
      app.record_restart()
      state.save()
      if app.restart_delay > 0 {
        interruptible_sleep(app, app.restart_delay)
      }
      continue
    }
    // The process will not be restarted, either because the user asked for a
    // stop or because the restart budget is exhausted. Either way it is no
    // longer *desired* to be online, so a later `pm3 resurrect` leaves it be.
    app.desired_state = @pm3.status_stopped
    state.save()
    break
  }
}

///|
/// Begin supervising `managed`. Idempotent in the sense that it replaces any
/// previous supervisor task.
pub fn start_managed(
  group : @async.TaskGroup[Unit],
  state : DaemonState,
  managed : Managed,
) -> Unit {
  let app = managed.app
  // No process starts after `kill` has said it is shutting the daemon down.
  //
  // Measured: `pm3 kill` and a `pm3 restart all` of twenty apps issued 50ms apart both
  // exited 0, the log said `PM3 successfully stopped`, the pid file was removed — and the
  // daemon was still alive 80s later with all twenty apps running, the last log lines being
  // the restart's `App [a18:17] starting` and `a19`, `a20`. `kill` only flips `running` and
  // the main loop tears down within 200ms; a restart that is already paying its shared
  // grace keeps going, and its `start_managed` calls run *after* the teardown. 3 of 4
  // trials; the clean trial was the one where the restart finished first.
  //
  // `desired_state` is still written online, because a `kill` is not a decision about the
  // app: `resurrect` brings the list back after a kill, and an app the restart reached
  // after the teardown has to come back with the others. What changes is that the record
  // cannot say online, because nothing was started — and this has to be the *second*
  // thing written, or a `kill` during a restart silently drops those apps from resurrect
  // (measured: the test below read `desired=stopped` when the guard returned early).
  if !state.running {
    app.desired_state = @pm3.status_online
    app.status = @pm3.status_stopped
    managed.restarting = false
    // The generation is bumped here too, and this is the difference between 19 and 20: the
    // supervisor of the child this restart just stopped still had the current number, woke on
    // its exit, found `restarting` cleared by the lines above, and wrote `desired_state =
    // stopped` over the `online` this block had just set — measured in a full run as
    // `a18 desired= stopped status= stopped` after the storm, with `resurrect` then restoring
    // 19. A guard that refuses the start has to take ownership of the record as well.
    managed.generation = managed.generation + 1
    return
  }
  app.desired_state = @pm3.status_online
  managed.restarting = false
  managed.generation = managed.generation + 1
  let generation = managed.generation
  app.status = @pm3.status_launching
  let task = group.spawn(no_wait=true, () => {
    guarded("supervisor for \{app.name}", () => {
      supervise(group, state, app.pm_id, generation)
    })
  })
  managed.task = Some(task)
}

///|
/// Signal the app's own process group, when it has one and it is still the one pm3
/// started.
///
/// `kill(2)` reads a negative pid as "the group with this id". The group id
/// outlives its leader: measured, a worker whose root exited — and was reparented
/// to pid 1 — dies to `kill -TERM -- -<pgid>` even though a signal sent to the
/// root reaches nobody. The gate is `group_is_ours`, which is what keeps a
/// recorded number from naming a stranger's group.
async fn signal_group(state : DaemonState, app : @pm3.App, sig : Int32) -> Unit {
  // Without `setsid` the app shares the daemon's group, and this would signal the
  // daemon along with every other app.
  if state.setsid_path.length() == 0 {
    return
  }
  if group_is_ours(app) {
    ignore(pm3_kill(-app.group_id, sig))
  }
}

///|
/// One app's stop, up to the point of signalling: the root that is verified, the tree
/// as it was before anything died, and the group.
///
/// The tree is captured here and not in the wait, because it cannot be captured later:
/// once the root exits, its children are reparented and are no longer findable from the
/// pid. One snapshot drives both phases, and every entry carries its `starttime`, so a
/// pid the kernel recycled between the two signals is skipped instead of killed.
pub struct HaltPlan {
  managed : Managed
  /// The verified root, or `None` when it is already gone.
  pid : Int32?
  members : Array[ProcStat]
  /// `false` when `/proc` could not be read at all: the root is then all there is.
  known : Bool
  was_online : Bool
  /// Set by `wait_stop` when the app outlived its grace and has to be escalated.
  mut escalate : Bool
  /// How many pids the escalation was sent to, for the log line.
  mut killed : Int32
}

///|
/// Take every selected app's lifecycle lock, in `pm_id` order.
///
/// `select_lifecycle_apps` walks `state.ordered()`, so the array is already in that order
/// and two batches take them in the same order — which is what keeps this from deadlocking
/// when two clients ask for `all` at once.
pub async fn lock_apps(apps : Array[Managed]) -> Unit {
  // In `pm_id` order, never in the caller's order. `select_lifecycle_apps` keeps the argument
  // order, so `pm3 stop a b` and `pm3 stop b a` used to take the two locks in opposite orders —
  // the textbook way for two clients to deadlock. Measurement did not produce one (on this
  // single-threaded scheduler a task runs its whole loop before it yields unless a lock is
  // contended), which is why this is a construction argument rather than a fix for an observed
  // hang: with one global order no interleaving of the two can cycle. `unlock_apps` releases in
  // the array's order, which is fine for a mutex.
  let ordered = apps.copy()
  ordered.sort_by(fn(a, b) { a.app.pm_id - b.app.pm_id })
  for managed in ordered {
    managed.lock.acquire()
  }
}

///|
/// Give them back. Callers pair this with `lock_apps` through `defer`, so a failed request
/// cannot leave an app locked.
pub fn unlock_apps(apps : Array[Managed]) -> Unit {
  for managed in apps {
    managed.lock.release()
  }
}

///|
/// The budget a shared stop has left, in milliseconds.
fn left_ms(deadline : Int64) -> Int32 {
  let left = deadline - @async.now()
  if left <= 0L {
    0
  } else {
    left.to_int()
  }
}

///|
/// Signal one app — tree and group — and record what the wait will need.
///
/// Separate from the wait so that a stop of many apps can signal them all before it
/// waits for any: the graces then overlap. Measured, `pm3 stop all` over eight apps whose
/// workers ignore `SIGINT` took 13 381ms that way, 1675ms per app in turn — while
/// signalling all eight groups at once and waiting cost **276ms**. One app's stop is
/// still `begin_stop` then `finish_stop` on its own deadline, unchanged.
pub async fn begin_stop(
  state : DaemonState,
  managed : Managed,
  keep_desired~ : Bool = false,
) -> HaltPlan {
  let app = managed.app
  let was_online = app.is_online()
  if was_online {
    daemon_log("Stopping app:\{app.name} id:\{app.pm_id}")
  }
  // A stop that is the first half of a restart does not change what the user wants — see
  // `restart_all_managed`. Writing `stopped` here for those is what let a `kill` landing between
  // the stop and the start drop the apps it had not reached from `resurrect`.
  if keep_desired {
    managed.restarting = true
  } else {
    app.desired_state = @pm3.status_stopped
  }
  if app.status == @pm3.status_online || app.status == @pm3.status_launching {
    app.status = @pm3.status_stopping
  }
  // The supervisor reads `/proc/<pid>/stat` between recording the pid and
  // storing the process, so a stop can land with `app.pid` set and
  // `managed.proc` still empty. Matching only on `managed.proc` made that stop
  // kill nothing and leave the app running as `online` — the user's stop lost
  // to a boot that had already happened. The recorded pid is used when its
  // start time still matches, so a recycled number is not signalled.
  let pid = match managed.proc {
    Some(proc) => Some(proc.pid)
    None =>
      if app.pid > 0 && pid_is(app.pid, app.pid_start) {
        Some(app.pid)
      } else {
        None
      }
  }
  let signalled = signal_number(app.kill_signal)
  let mut members : Array[ProcStat] = []
  let mut known = true
  match pid {
    None => ()
    Some(root) => {
      let tree = snapshot_tree(root)
      match tree {
        Some(tree) => {
          members = tree
          ignore(signal_members(members, signalled))
        }
        // No `/proc` to verify against: the root is all there is to signal.
        None => {
          known = false
          send_signal(root, signalled)
        }
      }
    }
  }
  // And the group, whether or not the root survived: a program that daemonizes
  // leaves its worker where `snapshot_tree` cannot see it — the root is gone, so
  // there is no tree to walk from. Measured, `pm3 stop` on such an app answered
  // `stopped 1 process(es)` while the forked child kept running, and PM2 7.1.3
  // answers `✓` and leaks it the same way. The group is what survives.
  signal_group(state, app, signalled)
  { managed, pid, members, known, was_online, escalate: false, killed: 0, }
}

///|
/// Wait until `deadline` for the app to be gone. Answers whether it is, and sets
/// `plan.escalate` when it is not — the escalation itself is `escalate_stop`, so that a
/// batch of apps can be escalated together instead of one wait at a time.
pub async fn wait_stop(plan : HaltPlan, deadline : Int64) -> Bool {
  let app = plan.managed.app
  let has_group = app.group_id > 0 && plan.managed.app.group_start > 0L
  match plan.pid {
    // No root to signal. The group is the only handle left, and it has to be
    // carried through the same three steps the root gets — signal, wait, escalate
    // — or a worker that ignores `kill_signal` outlives the stop. Measured: this
    // arm signalled and returned, and a batch of `sleep 300` workers kept running
    // after `pm3 stop` answered `stopped 1 process(es)`.
    None => {
      let gone = if has_group {
        wait_group_gone(app, left_ms(deadline))
      } else {
        true
      }
      plan.escalate = !gone
      gone
    }
    Some(_) => {
      let members = plan.members
      let gone = wait_members_gone(members, left_ms(deadline))
      // The group is waited for on its own account, because the tree wait cannot
      // stand in for it: with a daemonizing app the root is already gone, so
      // `members` is empty, `gone` is true at once, and a worker that ignored
      // `kill_signal` — a background child of a non-interactive shell inherits
      // SIGINT as ignored — was never escalated to. Measured, that is exactly how
      // the group survived a `stop` that answered `stopped 1 process(es)`.
      let mut group_left = has_group && group_is_ours(app)
      if group_left {
        group_left = !wait_group_gone(app, left_ms(deadline))
      }
      let finished = if !gone {
        // Nothing to wait for: the tree outlived its grace, so the supervisor task
        // is still watching it.
        false
      } else {
        match plan.managed.task {
          None => true
          Some(task) => {
            // With no tree to poll (no `/proc`) this wait is the whole grace
            // period, so it gets what is left of it rather than a fresh copy.
            let waited = if left_ms(deadline) <= 0 {
              // The tree went only just now; give the reaping a moment, which is
              // not the user's grace period being spent twice.
              @async.with_timeout_opt(reap_grace_ms, () => task.wait()) catch {
                _ => Some(())
              }
            } else {
              @async.with_timeout_opt(left_ms(deadline), () => task.wait()) catch {
                _ => Some(())
              }
            }
            match waited {
              Some(_) => true
              None => false
            }
          }
        }
      }
      plan.escalate = !gone || !finished || group_left
      !plan.escalate
    }
  }
}

///|
/// SIGKILL what outlived its grace: the tree as it is now, merged with the snapshot, and
/// the group.
///
/// A separate step from `wait_stop` so a batch can escalate every app first and then wait
/// once for the batch: measured, escalating and waiting one app at a time cost ~46ms per
/// app — twenty apps that ignore `SIGINT` with `kill_timeout = 0` took **923ms** of
/// nothing but that — while the killing itself is only a signal.
pub async fn escalate_stop(state : DaemonState, plan : HaltPlan) -> Unit {
  let app = plan.managed.app
  let members = plan.members
  match plan.pid {
    None => signal_group(state, app, sig_kill)
    Some(pid) => {
      // Anything spawned between the snapshot and now is still ours to
      // kill, even though the first pass did not see it.
      let remaining = merge_trees(
        members,
        match snapshot_tree(pid) {
          Some(more) => more
          None => []
        },
      )
      // An empty list means there was no `/proc` to snapshot at all: the
      // root is the only thing that can be signalled. Otherwise the count
      // reported is what actually still belonged to this app — members that
      // exited during the grace period are not "remaining".
      plan.killed = if remaining.length() == 0 {
        send_signal(pid, sig_kill)
        1
      } else {
        signal_members(remaining, sig_kill)
      }
      if plan.killed < remaining.length() {
        plan.killed = remaining.length()
      }
      // The same group, at SIGKILL: a worker that ignored `kill_signal` is not
      // in `remaining` when its root is already dead, and escalating only what
      // the snapshot found is how a stop that had already lost the worker would
      // lose it again.
      signal_group(state, app, sig_kill)
      daemon_log(
        "Process with pid \{pid} still alive after \{app.kill_timeout}ms, sending SIGKILL to \{plan.killed} remaining pids...",
      )
    }
  }
}

///|
/// Wait for what was escalated to go, and record the app stopped.
pub async fn finalize_stop(
  state : DaemonState,
  plan : HaltPlan,
  reap_deadline : Int64,
  save~ : Bool = true,
) -> Unit {
  let app = plan.managed.app
  match plan.pid {
    None => ()
    Some(pid) =>
      if plan.escalate {
        if app.group_id > 0 && plan.managed.app.group_start > 0L {
          ignore(wait_group_gone(app, left_ms(reap_deadline)))
        }
        match plan.managed.task {
          None => ()
          Some(task) =>
            ignore(@async.with_timeout_opt(2000, () => task.wait())) catch {
              _ => ()
            }
        }
        if plan.was_online {
          let tree_size = if plan.known { plan.members.length() } else { 1 }
          daemon_log("pid=\{pid} msg=process tree killed (\{tree_size} pids)")
        }
      }
  }
  app.status = @pm3.status_stopped
  app.pid = 0
  app.pid_start = 0L
  plan.managed.proc = None
  if save {
    state.save()
  }
}

///|
/// Stop `managed` gracefully (`kill_signal`, then SIGKILL after `kill_timeout`) and wait
/// for the supervisor to observe the exit.
pub async fn stop_managed(state : DaemonState, managed : Managed) -> Unit {
  let plan = begin_stop(state, managed)
  let deadline = @async.now() + managed.app.kill_timeout.to_int64()
  if wait_stop(plan, deadline) {
    finalize_stop(state, plan, deadline)
  } else {
    escalate_stop(state, plan)
    finalize_stop(state, plan, @async.now() + reap_grace_ms.to_int64())
  }
}

///|
/// Stop every app in `apps`, with the graces overlapping and the escalations overlapping.
///
/// Every app is signalled first and only then waited for, against one deadline. Measured,
/// the old shape — signal and wait, one app at a time — cost 1675ms per app, so twenty
/// apps whose workers ignore the signal took 33 747ms; signalling all the groups at once
/// and waiting drained eight of them in 276ms. The escalation is the same story one step
/// later: escalating and waiting one app at a time cost ~46ms per app, twenty of them
/// **923ms** of nothing but that. So the batch is signal all, wait all once, escalate all,
/// wait all once.
///
/// `kill_timeout` is still each app's own number: the batch's deadline is the largest one
/// any app asked for, and an app with a smaller budget escalates sooner when the shared
/// wait hands it what is left of its own.
pub async fn stop_all_managed(
  state : DaemonState,
  apps : Array[Managed],
  keep_desired~ : Bool = false,
) -> Unit {
  let plans : Array[HaltPlan] = []
  for managed in apps {
    plans.push(begin_stop(state, managed, keep_desired~))
  }
  let mut budget = 0
  for managed in apps {
    if managed.app.kill_timeout > budget {
      budget = managed.app.kill_timeout
    }
  }
  // One deadline for the batch: the graces started together, so they end together.
  let deadline = @async.now() + budget.to_int64()
  let escalating : Array[HaltPlan] = []
  for plan in plans {
    if !wait_stop(plan, deadline) {
      escalating.push(plan)
    }
  }
  for plan in escalating {
    escalate_stop(state, plan)
  }
  let reap_deadline = @async.now() + reap_grace_ms.to_int64()
  for plan in plans {
    // `save=false`, then one write for the batch: every save is a temp file, a rename and
    // a whole process list, and a stop of twenty apps was writing the same list twenty
    // times. Measured, this loop with `kill_timeout = 0` took 245ms for twenty apps; the
    // saves were most of it. One save is also all a reader needs: the batch is one state
    // change.
    finalize_stop(
      state,
      plan,
      if plan.escalate {
        reap_deadline
      } else {
        deadline
      },
      save=false,
    )
  }
  state.save()
}

///|
/// Restart every app in `apps`, with the stops overlapping: signal all, wait all, then
/// bring each back up. A `restart` of ten apps whose workers ignore the signal paid ten
/// graces in turn before this; it now pays one.
pub async fn restart_all_managed(
  group : @async.TaskGroup[Unit],
  state : DaemonState,
  apps : Array[Managed],
) -> Unit {
  // The stop half of a restart keeps `desired_state = online`: a restart is not a decision to
  // stop. Measured under a kill/restart storm, clearing it here lost apps — `kill` landed after
  // the batch stop and before the matching start for the last two, their records said
  // `desired = stopped`, and `resurrect` then brought back 18 of 20 with nothing naming the
  // missing two. PM2's table has no such field, so there is nothing to copy: the answer is that
  // an interrupted restart leaves the app desired, which is what the user asked for.
  stop_all_managed(state, apps, keep_desired=true)
  for managed in apps {
    // A manual restart resets the restart budget, like PM2.
    managed.app.restarts = 0
    managed.app.unstable_restarts = 0
    restart_managed(group, state, managed)
  }
}

///|
/// Halt every app, keeping each one's `desired_state`: the stops overlap, and what the
/// daemon's own shutdown waits for is one grace period, not one per app.
///
/// `keep_desired=true` rather than a snapshot-and-restore, which is what this used to do: a
/// snapshot survives only if the code after the batch runs, and during a `kill` it may not.
/// Measured in a full run, a `kill` landing on a `restart all` left one app with
/// `desired= stopped`: the batch had written `stopped`, that app's supervisor woke on its
/// child's `SIGINT` before the restore, saw `wants_stop()` true, saved, and the daemon was
/// gone before the restore could save `online` again. `resurrect` then restored 19 of 20.
/// With `keep_desired`, nothing is ever written that would have to be undone — and
/// `begin_stop` also marks the app `restarting`, so its supervisor skips the record entirely.
pub async fn halt_all_managed(
  state : DaemonState,
  apps : Array[Managed],
) -> Unit {
  stop_all_managed(state, apps, keep_desired=true)
}

///|
/// Stop and start again, counting a restart.
pub async fn restart_managed(
  group : @async.TaskGroup[Unit],
  state : DaemonState,
  managed : Managed,
) -> Unit {
  stop_managed(state, managed)
  // `record_restart`, not `restarts + 1`: the counter is not the only thing a restart
  // spends. Measured before this, `min_uptime = 10000`, `max_restarts = 2` and a
  // `max_memory_restart` limit the app always crosses:
  //
  //     status=online restarts=8 unstable=0
  //
  // Eight restarts and the budget untouched, so `max_restarts` was not a limit at
  // all for the memory path — a hungry app restarted for as long as it kept growing.
  // In PM2 the increment lives in `HandleExit`, so that a reload has no separate door
  // out of the budget; here the exit is what spends it, and what caused the exit is
  // not its business. Same rule in `supervise`: a crash and a limit are both exits.
  managed.app.record_restart()
  start_managed(group, state, managed)
}

///|
/// Stop, then drop the app from the table.
pub async fn delete_managed(state : DaemonState, managed : Managed) -> Unit {
  stop_managed(state, managed)
  managed.task = None
  state.remove(managed.app.pm_id)
  state.save()
}
