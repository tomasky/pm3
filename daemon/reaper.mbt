// Reaping the orphans the daemon adopts.
//
// An app that forks a worker and lets its root exit leaves that worker behind, and a
// stop kills it through the process group (see `signal_group`). What is left afterwards
// is a pid nobody waits for. When the daemon is not pid 1 the kernel reparents it to
// pid 1, which is not pm3's账; when the daemon *is* pid 1 — a container, which is how
// this is deployed — it reparents to the daemon, and an unreaped child is a process
// table entry that stays until the daemon dies.
//
// Measured, before this: stopping five daemonizing apps grew the box's zombie count by
// four, all of them children of pid 1. Under pm3-as-pid-1 those four are pm3's, forever.
//
// The daemon therefore makes itself a subreaper, which brings the orphans here whether
// or not it is pid 1 (measured: the worker's `ppid` becomes the subreaper's pid), and
// reaps them by pid.
//
// By pid, never `-1`. Measured, a blind `waitpid(-1, WNOHANG)` took a child that exited
// 42 and left the waiter that wanted that status with `ECHILD` — in the daemon, a
// supervisor that would then report a crash it never saw. So the daemon only reaps a pid
// after `/proc` says that pid is its own zombie and no supervisor owns it.

///|
/// The pids a supervisor is waiting on. Their exit status belongs to `proc.wait()`, so
/// the reaper has to leave every one of them alone.
///
/// `managed.proc` is the handle the supervisor will wait on. `app.pid` covers the window
/// before that handle is stored, and is used only while its start time still matches, so
/// a recycled number is not treated as owned.
fn owned_pids(state : DaemonState) -> Array[Int32] {
  let owned : Array[Int32] = []
  for _, managed in state.ordered() {
    match managed.proc {
      Some(proc) => owned.push(proc.pid)
      None =>
        if managed.app.pid > 0 && managed.app.pid_start > 0L {
          owned.push(managed.app.pid)
        }
    }
  }
  owned
}

///|
/// Reap the daemon's zombie children that no supervisor owns. Answers how many were
/// reaped.
pub async fn reap_orphans(state : DaemonState) -> Int32 {
  let self_pid = pm3_getpid()
  let owned = owned_pids(state)
  let names = @fs.readdir("/proc") catch { _ => return 0 }
  let mut reaped = 0
  for name in names {
    let pid = match @pm3.parse_non_negative_int(name.clamped_view()) {
      Some(pid) => pid
      None => continue
    }
    if owned.contains(pid) {
      continue
    }
    // A child of ours, already exited and not yet reaped: the shape the subreaper
    // creates and this loop is for.
    match read_proc_stat(pid) {
      Some(stat) =>
        if stat.ppid == self_pid && stat.state == 'Z' {
          if pm3_reap_pid(pid) == 1 {
            reaped = reaped + 1
            daemon_log("reaped orphan pid \{pid}")
          }
        }
      None => ()
    }
  }
  reaped
}

///|
/// Reap on a timer, because the daemon has no signal handler for `SIGCHLD` and does not
/// want one: an adopted orphan's death is not an event anything needs, only a table
/// entry to clear. The interval is the monitor's, so a zombie lives as long as a memory
/// sample does.
pub async fn run_reaper_loop(state : DaemonState) -> Unit {
  while state.running {
    // Once a second, like the rotation loop: the scan is a `readdir` of `/proc`, cheap
    // enough to run on a fixed beat, and a fixed beat is what keeps a reaped orphan
    // from depending on `worker_interval` meaning something it does not.
    @async.sleep(1000)
    ignore(reap_orphans(state))
  }
}
