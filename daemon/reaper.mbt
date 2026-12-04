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
/// The daemon's direct children, from `/proc/<self>/task/<self>/children`, or `None`
/// when this kernel does not have that file.
///
/// Measured: a `/proc` `readdir` plus one `stat` read per pid costs 17.2ms on a box
/// with 1155 pids, which once a second is most of the daemon's idle CPU — measured, the
/// reaper loop took the daemon from 0.05% to 5.5%. The children file is 0.164ms, 105
/// times cheaper, and a daemon has tens of direct children, not a thousand.
async fn child_pids(self_pid : Int32) -> Array[Int32]? {
  let dir = "/proc/\{self_pid}/task"
  let tasks = @fs.readdir(dir) catch { _ => return None }
  // Every thread, not just the main one. Measured on a running daemon: it has four
  // threads and three children, and
  //
  //     task/<daemon>/children     []                 the main thread, empty
  //     task/812062/children       [812093 812115]
  //     task/812092/children       [812100]
  //
  // — `/proc/<pid>/task/<tid>/children` lists the children of *that thread*, and the
  // daemon spawns apps from whatever thread the runtime runs the task on. Reading only
  // the main thread's file found nothing, which left the orphan walk with a root and no
  // children: `pm3 doctor --fix` ended nothing and the next resurrect started a second
  // copy (measured: "copies went from 1 to 2").
  let pids : Array[Int32] = []
  let mut any = false
  for task in tasks {
    let path = "\{dir}/\{task}/children"
    let text = @fs.read_file(path).text() catch { _ => continue }
    any = true
    for token in text.split(" ") {
      match @pm3.parse_non_negative_int(token.clamped_view()) {
        Some(pid) =>
          if !pids.contains(pid) {
            pids.push(pid)
          }
        None => ()
      }
    }
  }
  // No task directory at all means this kernel does not have the file (or the pid is
  // gone); one unreadable task among readable ones is just a thread that exited.
  if !any && tasks.length() == 0 {
    return None
  }
  Some(pids)
}

///|
/// Reap the daemon's zombie children that no supervisor owns. Answers how many were
/// reaped.
///
/// The candidates are the daemon's own children, which is what the subreaper's
/// adoption makes them — an app's forked worker whose root exited.
pub async fn reap_orphans(state : DaemonState) -> Int32 {
  let self_pid = pm3_getpid()
  let candidates = match child_pids(self_pid) {
    Some(pids) => pids
    // No children file on this kernel: fall back to the whole of `/proc`, which is
    // correct and costs what it costs. Reported by `pm3 doctor`, so the slow path is
    // visible rather than a mystery in the CPU column.
    None => {
      let out : Array[Int32] = []
      let names = @fs.readdir("/proc") catch { _ => [] }
      for name in names {
        match @pm3.parse_non_negative_int(name.clamped_view()) {
          Some(pid) => out.push(pid)
          None => ()
        }
      }
      out
    }
  }
  let owned = owned_pids(state)
  let mut reaped = 0
  for pid in candidates {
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
