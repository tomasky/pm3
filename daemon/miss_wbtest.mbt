// Whitebox: `miss_hint` is a string helper behind the CLI's refusal, not part of the
// package's surface — the test reaches it here rather than widening what `pub` means.

///|
/// A refused name that is a prefix of a real one says where the rest of it is.
///
/// `list` cuts at 38 characters (PM2's `fitColumn`), so the table is not always a
/// place a full name can be read from. Measured, `pm3 stop` with the characters the
/// table shows for a 45-character app answered only `no such process`: true, and
/// useless — the app was one character away from the name on screen.
///
/// Three cases, because the hint must not become a match: nothing (a name that is a
/// prefix of nothing gets no hint), one (the cut case), and many (a prefix shared by
/// several apps names them all rather than picking one).
test "a refused name says where the rest of it is" {
  let state = DaemonState::new(
    @pm3.default_logrotate_config(),
    @pm3.default_config_source(),
  )
  // No `"w" * 45` in this language: the name is built.
  let buf = StringBuilder()
  for _ in 0..<45 {
    buf.write_string("w")
  }
  let long = buf.to_string()
  let managed : Managed = {
    app: @pm3.App::new(long, "/bin/sleep", []),
    proc: None,
    task: None,
    last_cpu_ticks: 0L,
    last_cpu_at: 0L,
    lock: @async.Mutex::Mutex(),
    restarting: false,
    generation: 0,
  }
  // `App::new` hands out `pm_id: -1`, so three apps built here share one key and a
  // `Map` keeps only the last — which made the "many matches" case below report one.
  managed.app.pm_id = 0
  state.apps.set(managed.app.pm_id, managed)
  // The table's cut: the first 38 characters, without the ellipsis.
  let cut = long.exact_view(start=0, end=38).to_owned()
  let hint = miss_hint(state, @pm3.Request::with_args("stop", [cut]))
  assert_true(hint.contains("the full one is"))
  assert_true(hint.contains(long))

  // A name that is a prefix of nothing gets nothing added.
  assert_eq(miss_hint(state, @pm3.Request::with_args("stop", ["ghost"])), "")

  // Two apps sharing a prefix: both are named, neither is chosen.
  let a : Managed = {
    app: @pm3.App::new("worker", "/bin/sleep", []),
    proc: None,
    task: None,
    last_cpu_ticks: 0L,
    last_cpu_at: 0L,
    lock: @async.Mutex::Mutex(),
    restarting: false,
    generation: 0,
  }
  let b : Managed = {
    app: @pm3.App::new("worker-extra", "/bin/sleep", []),
    proc: None,
    task: None,
    last_cpu_ticks: 0L,
    last_cpu_at: 0L,
    lock: @async.Mutex::Mutex(),
    restarting: false,
    generation: 0,
  }
  a.app.pm_id = 1
  b.app.pm_id = 2
  state.apps.set(a.app.pm_id, a)
  state.apps.set(b.app.pm_id, b)
  let shared = miss_hint(state, @pm3.Request::with_args("stop", ["work"]))
  assert_true(shared.contains("worker"))
  assert_true(shared.contains("worker-extra"))
  assert_true(shared.contains("2"))
  // The exact-name case is deliberately not asserted: `miss_hint` is only reached when
  // selection found nothing, and "worker" selects worker. Asserting it here would pin a
  // behaviour no request can ask for — and the first version of this line did assert
  // it, expecting "", while "worker" is of course a prefix of "worker-extra". A test
  // for an unreachable input is a place to be wrong about a case that cannot happen.
}

///|
/// A start that arrives after the daemon has been told to shut down does not spawn.
///
/// Measured: `pm3 kill` and a `pm3 restart all` of twenty apps issued 50ms apart both
/// exited 0, the pid file was removed and the log said `PM3 successfully stopped` — and
/// twenty app processes were running afterwards. What that turned out to be is the
/// `restart all` *client* finding no daemon and spawning a new one (PM2's `pm2 ping` does
/// the same: "Spawning PM2 daemon"), not the old daemon surviving. But the old daemon's
/// own restart handler is still in flight while the main loop tears down, and its
/// `start_managed` calls run *after* the teardown — so the guard is what says a halted
/// daemon cannot bring a process up, whatever the client later does.
///
/// The `desired_state` stays online on purpose: a `kill` is not a decision about the app,
/// and a `resurrect` after it brings the list back. What must not happen is the record
/// saying online, because nothing was started.
async test "a halted daemon starts nothing" {
  let state = DaemonState::new(
    @pm3.default_logrotate_config(),
    @pm3.default_config_source(),
  )
  let managed : Managed = {
    app: @pm3.App::new("late", "/bin/sleep", ["300"]),
    proc: None,
    task: None,
    last_cpu_ticks: 0L,
    last_cpu_at: 0L,
    lock: @async.Mutex::Mutex(),
    restarting: false,
    generation: 0,
  }
  state.apps.set(managed.app.pm_id, managed)
  state.running = false
  @async.with_task_group(group => {
    start_managed(group, state, managed)
    assert_eq(managed.app.status, @pm3.status_stopped)
    assert_true(managed.proc is None)
    assert_true(managed.task is None)
    assert_eq(managed.app.desired_state, @pm3.status_online)
  })
}

///|
/// A restart's stop half keeps the app *desired* online.
///
/// Measured under the kill/restart storm: `restart all` stopped the batch, `kill` landed before
/// the matching starts, and the last two records said `desired = stopped` — so the resurrect
/// after the storm brought back 18 of 20 and named nothing (the suite's own oracle caught it as
/// a timeout, which is indistinguishable from slowness). PM2 has no such field to copy; the rule
/// is that an interrupted restart leaves the app desired, because that is what the user asked
/// for. The same stop that backs `pm3 stop` still clears it — that is the control.
async test "a restart's stop keeps the app desired online" {
  let state = DaemonState::new(
    @pm3.default_logrotate_config(),
    @pm3.default_config_source(),
  )
  let managed = state.add(@pm3.App::new("a", "/bin/true", []))
  managed.app.desired_state = @pm3.status_online
  // `pm3 restart`'s stop:
  ignore(begin_stop(state, managed, keep_desired=true))
  assert_eq(managed.app.desired_state, "online")
  // `pm3 stop`'s stop, the control:
  ignore(begin_stop(state, managed))
  assert_eq(managed.app.desired_state, "stopped")
}

///|
/// `pm3 kill`'s halt leaves `desired_state` alone.
///
/// Measured, this is a real 19-of-20: the halt used to write `stopped` for every app and then
/// restore the snapshot from memory, and inside a `kill` the code after the batch may never run.
/// A supervisor waking in that window wrote and saved `stopped` for itself, the daemon died
/// before the restore could save `online` again, and the resurrect after the storm left that app
/// out. A trace in the exit branch caught it as `TRACE a18 gen=1 cur=1 code=-2` — the app's own
/// current supervisor, on its child's `SIGINT`.
///
/// So the invariant to hold is not "the value is restored afterwards" but "it was never written".
/// The control is a plain `pm3 stop`, which does clear it.
async test "a kill's halt never writes desired_state" {
  let state = DaemonState::new(
    @pm3.default_logrotate_config(),
    @pm3.default_config_source(),
  )
  let online = state.add(@pm3.App::new("up", "/bin/true", []))
  online.app.desired_state = @pm3.status_online
  let stopped = state.add(@pm3.App::new("down", "/bin/true", []))
  stopped.app.desired_state = @pm3.status_stopped
  @async.with_task_group(_group => halt_all_managed(state, [online, stopped]))
  assert_eq(online.app.desired_state, "online")
  assert_eq(stopped.app.desired_state, "stopped")
  // The restart's stop is marked so the supervisor leaves the record alone; nothing else is.
  assert_true(online.restarting)
  // The control: `pm3 stop` does write it.
  ignore(begin_stop(state, online))
  assert_eq(online.app.desired_state, "stopped")
}
