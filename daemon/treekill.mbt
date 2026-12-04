///|
/// Killing a process tree, without `ps`.
///
/// PM2 builds the tree with one `ps -e -o pid=,ppid=` call and kills it
/// bottom-up; when `ps` is missing (slim Docker images) it can only signal the
/// root pid. pm3 already reads `/proc` for its resource monitor, so the tree
/// is available on Linux without spawning anything, and the `ps`-less case
/// degrades the same way PM2 does: signal the root, warn once, leave the
/// children to whatever reparents them.
///
/// Every entry is recorded with the kernel's `starttime` as well as its pid.
/// A pid alone is not an identity — the kernel recycles them — and signalling
/// a recycled pid kills a stranger. PM2 learned this the hard way (`stale
/// _tree_pids`, 7.0.0-7.0.4), so an entry is only signalled while `starttime`
/// still matches the snapshot.

///|
/// One process's identity, as `/proc/<pid>/stat` describes it.
///
/// `start` is field 22, `starttime`, in clock ticks since boot: together with
/// the pid it names one process for the lifetime of the machine.
#derive(Eq, Debug)
pub(all) struct ProcStat {
  pid : Int32
  ppid : Int32
  /// Field 3, the scheduler state. `Z` is a zombie: it has exited and only
  /// waits to be reaped, so it holds no port, descriptor or memory worth
  /// killing.
  state : Char
  start : Int64
  /// Field 5, the process group. With `setsid` in use this is the app's own pid,
  /// which is what lets a stop name a group whose leader has already exited.
  pgrp : Int32
  /// Field 6, the session. Also the app's pid under `setsid`, and the only proof
  /// left that a group with no leader is still the one pm3 started: a session id
  /// is not reused while the session has a live member.
  session : Int32
}

///|
pub extend ProcStat with Eq::{not_equal, equal}

///|
pub extend ProcStat with Debug::{to_repr}

///|
/// Parse `/proc/<pid>/stat`.
///
/// The second field is the executable name in parentheses and may itself
/// contain spaces and parentheses, so the fields are counted from the last
/// `)`. Field N of the record is index N - 3 of what follows, because the
/// remainder starts at field 3 (`state`).
pub fn parse_proc_stat(text : String, pid : Int32) -> ProcStat? {
  let close = match text.rev_find(")") {
    Some(index) => index
    None => return None
  }
  let rest = text.exact_view(start=close + 1, end=text.length())
  let tokens : Array[String] = []
  for token in rest.split(" ") {
    if token.length() > 0 {
      tokens.push(token.to_owned())
    }
  }
  // ppid is field 4, starttime field 22: 18 tokens between them.
  if tokens.length() < 20 {
    return None
  }
  let state = match tokens[0].get_char(0) {
    Some(state) => state
    None => return None
  }
  let ppid = match first_integer(tokens[1]) {
    Some(value) => value.to_int()
    None => return None
  }
  let start = match first_integer(tokens[19]) {
    Some(value) => value
    None => return None
  }
  let pgrp = match first_integer(tokens[2]) {
    Some(value) => value.to_int()
    None => return None
  }
  let session = match first_integer(tokens[3]) {
    Some(value) => value.to_int()
    None => return None
  }
  Some({ pid, ppid, state, start, pgrp, session, })
}

///|
/// Read the identity of `pid`, or `None` when it is gone or `/proc` is not
/// mounted.
async fn read_proc_stat(pid : Int32) -> ProcStat? {
  if pid <= 0 {
    return None
  }
  let text = @fs.read_file("/proc/\{pid}/stat").text() catch {
    _ => return None
  }
  parse_proc_stat(text, pid)
}

///|
/// Whether `pid` still has a process able to run behind it. A zombie has
/// exited: it holds no port, descriptor or memory, and signalling it does
/// nothing. `/proc/<pid>/stat` keeps listing it until its parent reaps it,
/// which in a container whose PID 1 does not reap can be forever.
pub async fn pid_is_running(pid : Int32) -> Bool {
  match read_proc_stat(pid) {
    Some(stat) => stat.state != 'Z'
    None => false
  }
}

///|
/// Whether the process at `pid` is still the one whose `starttime` was
/// `start`. An entry recorded without a start time (an old dump, or a host
/// with no `/proc`) cannot be verified and answers `false`: never signal a pid
/// whose owner cannot be proven.
async fn pid_is(pid : Int32, start : Int64) -> Bool {
  if pid <= 0 || start <= 0L {
    return false
  }
  match read_proc_stat(pid) {
    Some(stat) => stat.start == start
    None => false
  }
}

///|
/// Whether the process group of `app` still exists and is ours to signal.
///
/// A live root is the direct evidence — same pid, same start time. The case this
/// exists for is the root that is already gone: measured, an app that forks a
/// worker and exits leaves the worker reparented to pid 1, where `snapshot_tree`
/// cannot reach it, and `pm3 stop` then answers `stopped 1 process(es)` about a
/// process it did not stop. PM2 7.1.3 answers `✓` and leaks it the same way.
///
/// With `setsid` the app led a session whose id is its pid at launch, and a session
/// id is not handed out again while that session still has a member. So a live,
/// non-zombie process carrying that session id, started no earlier than the leader,
/// is proof the group is the one pm3 started, and `kill(-group_id)` is safe. Anything else — no `/proc`, no setsid, no
/// member — answers `false` and nothing is signalled, because signalling a group
/// by a recorded number alone would be killing whatever recycled it.
pub async fn group_is_ours(app : @pm3.App) -> Bool {
  if app.group_id <= 0 || app.group_start <= 0L {
    return false
  }
  if pid_is(app.group_id, app.group_start) {
    return true
  }
  // The root is gone, so what is left of the group is an **adopted** worker: the daemon
  // is a subreaper, so a process that loses its parent under it is a direct child. That
  // makes `/proc/<self>/task/<self>/children` the whole list of candidates — measured,
  // this function used to scan all of `/proc` on every 50ms poll and a five-app stop
  // burned 5.93s of CPU over 10.07s of wall clock, 59% of a core, most of it re-reading
  // a thousand pids that were never the app's.
  //
  // Without the children file the scan is the fallback: correct, and costly.
  // The **daemon's** children, not the root's: the root is what is gone, and the
  // worker was reparented to the daemon (the subreaper). Reading the dead root's own
  // children file answers nothing and would fall back to the full scan — measured,
  // that is the difference between 59% of a core and a few millionths of one.
  let candidates = match child_pids(pm3_getpid()) {
    Some(pids) => pids
    None => {
      let all : Array[Int32] = []
      let names = @fs.readdir("/proc") catch { _ => return false }
      for name in names {
        match @pm3.parse_non_negative_int(name.clamped_view()) {
          Some(pid) => all.push(pid)
          None => ()
        }
      }
      all
    }
  }
  for pid in candidates {
    match read_proc_stat(pid) {
      // `start >= group_start` because a descendant of the app cannot predate its
      // leader: this is what keeps a stranger that inherited a recycled session id,
      // if the kernel ever handed one out, from counting as ours.
      Some(stat) =>
        if stat.session == app.group_id &&
          stat.state != 'Z' &&
          stat.start >= app.group_start {
          return true
        }
      None => ()
    }
  }
  false
}

///|
/// Wait until the app's process group has no live member, or `timeout_ms` passes.
/// Answers whether it is gone.
///
/// Wall clock, not a sum of nominal sleeps, for the same reason `wait_members_gone`
/// is: the number the user wrote in `kill_timeout` is the number they get.
pub async fn wait_group_gone(app : @pm3.App, timeout_ms : Int32) -> Bool {
  if app.group_id <= 0 {
    return true
  }
  let deadline = @async.now() + timeout_ms.to_int64()
  while @async.now() < deadline {
    if !group_is_ours(app) {
      return true
    }
    @async.sleep(50)
  }
  !group_is_ours(app)
}

///|
/// Set once, when the tree walk turns out to be impossible: a missing `/proc`
/// would otherwise repeat the warning on every stop.
let no_proc_warned : Ref[Bool] = Ref(false)

///|
/// Report the degraded tree kill, once per daemon.
async fn warn_no_proc() -> Unit {
  if no_proc_warned.val {
    return
  }
  no_proc_warned.val = true
  daemon_log(
    "process tree walk unavailable (/proc is not mounted): only the root pid is signalled, children may be orphaned",
  )
}

///|
/// Snapshot `root` and its live descendants, deepest first — the order to
/// signal in, so a parent cannot respawn a child that is not dead yet.
///
/// `None` means the tree cannot be walked at all (no `/proc`). A root that has
/// already exited comes back as one entry with no start time: it cannot be
/// verified any more, so nothing signals it.
pub async fn snapshot_tree(root : Int32) -> Array[ProcStat]? {
  if root <= 0 {
    return Some([])
  }
  // The subtree is walked from the root, not found by scanning every process on the
  // machine. Measured on a shell that forked a background child and a `sh -c` with two
  // sleeps of its own — six pids — the two answers were the same tree, and:
  //
  //     scan all of /proc   44.343ms
  //     children-file walk   0.085ms      520 times cheaper
  //
  // and a `stop all` over twenty apps, which walks twenty trees, went from 11.8–22.9s
  // under load to (below) against PM2's measured 3.0–3.6s for the same twenty. The scan
  // cost scaled with the *machine*, not with the app, which is why it read as the app
  // being slow.
  match collect_subtree(root) {
    Some((children, stats)) => Some(walk_tree(root, children, stats))
    // No children file on this kernel, or a pid that vanished mid-walk: the whole of
    // `/proc` still answers the same question, at the price it has always cost.
    None => collect_whole_proc_tree(root)
  }
}

///|
/// The root's subtree as (children, stats), read by descending
/// `/proc/<pid>/task/<pid>/children`. `None` means this kernel has no children file —
/// the caller then scans.
async fn collect_subtree(
  root : Int32,
) -> (Map[Int32, Array[Int32]], Map[Int32, ProcStat])? {
  let children : Map[Int32, Array[Int32]] = Map([])
  let stats : Map[Int32, ProcStat] = Map([])
  let stack : Array[Int32] = [root]
  let mut walked = 0
  while stack.length() > 0 && walked < 65536 {
    let pid = match stack.pop() {
      Some(pid) => pid
      None => break
    }
    walked = walked + 1
    match read_proc_stat(pid) {
      // Gone between being named as a child and being read: there is nothing
      // underneath it to walk.
      None => ()
      Some(stat) => {
        stats.set(pid, stat)
        let kids = match child_pids(pid) {
          Some(kids) => kids
          None =>
            // The pid died between the two reads, or the kernel has no children
            // file. Only the second is a reason to scan, so it is asked for.
            match read_proc_stat(pid) {
              None => []
              Some(_) => return None
            }
        }
        children.set(pid, kids)
        for kid in kids {
          stack.push(kid)
        }
      }
    }
  }
  Some((children, stats))
}

///|
/// The same subtree, found by reading every pid on the machine and grouping by `ppid`.
/// The fallback for a kernel without `/proc/<pid>/task/<pid>/children`.
async fn collect_whole_proc_tree(root : Int32) -> Array[ProcStat]? {
  let names = @fs.readdir("/proc") catch { _ => return None }
  let children : Map[Int32, Array[Int32]] = Map([])
  let stats : Map[Int32, ProcStat] = Map([])
  for name in names {
    let pid = match @pm3.parse_non_negative_int(name.clamped_view()) {
      Some(pid) => pid
      None => continue
    }
    let stat = match read_proc_stat(pid) {
      Some(stat) => stat
      None => continue
    }
    stats.set(pid, stat)
    match children.get(stat.ppid) {
      Some(list) => list.push(pid)
      None => children.set(stat.ppid, [pid])
    }
  }
  Some(walk_tree(root, children, stats))
}

///|
/// Post-order walk of a (children, stats) table: a node is appended only after every
/// child was pushed, so children always come before their parent — the order to signal
/// in, so a parent cannot respawn a child that is not dead yet.
fn walk_tree(
  root : Int32,
  children : Map[Int32, Array[Int32]],
  stats : Map[Int32, ProcStat],
) -> Array[ProcStat] {
  let order : Array[Int32] = []
  let seen : Array[Int32] = []
  let stack : Array[(Int32, Bool)] = [(root, false)]
  while order.length() < 65536 {
    let next = stack.pop()
    match next {
      None => break
      Some((pid, expanded)) =>
        if expanded {
          order.push(pid)
        } else if !seen.contains(pid) {
          seen.push(pid)
          stack.push((pid, true))
          match children.get(pid) {
            Some(list) =>
              for child in list {
                stack.push((child, false))
              }
            None => ()
          }
        }
    }
  }
  let tree : Array[ProcStat] = []
  for pid in order {
    match stats.get(pid) {
      Some(stat) => tree.push(stat)
      // The root may already be gone; a synthetic entry with no start time is
      // then harmless: it cannot be verified, so it is never signalled.
      None =>
        tree.push({ pid, ppid: 0, state: '?', start: 0L, pgrp: 0, session: 0, })
    }
  }
  tree
}

///|
/// Signal the members of `tree` that are still the processes they were
/// snapshotted as. Returns how many were signalled.
pub async fn signal_members(tree : Array[ProcStat], sig : Int32) -> Int32 {
  let mut signalled = 0
  for entry in tree {
    // No recorded identity means the pid may already belong to someone else;
    // a host with no `/proc` sends its graceful signal to the root directly
    // instead of going through a snapshot.
    if entry.pid <= 0 || entry.start <= 0L {
      continue
    }
    if !pid_is(entry.pid, entry.start) {
      // The pid was recycled (or the process exited): not ours to kill.
      continue
    }
    send_signal(entry.pid, sig)
    signalled = signalled + 1
  }
  signalled
}

///|
/// Poll until no entry in `tree` is still running, or `timeout_ms` elapses.
///
/// A shell's asynchronous children can inherit `SIG_IGN` for `SIGINT`, so the
/// root exiting is not the tree exiting: the graceful signal has to be given
/// the same grace period the root gets, and what is left afterwards is what the
/// SIGKILL is for.
pub async fn wait_members_gone(
  tree : Array[ProcStat],
  timeout_ms : Int32,
) -> Bool {
  // The deadline is the wall clock, not a sum of the sleeps asked for. The sum is
  // only right while every `@async.sleep` is exact, and nothing here can check
  // that; the clock makes the number mean what it says either way.
  //
  // This was not the doubling, though: a `kill_timeout = 10000` stop that took
  // 20.3s spent 10s here and then 10s more in `stop_managed`'s second, fresh wait
  // for the supervisor task. `@async.sleep(50)` was accurate — measured,
  // `restart_delay = 2000` paused 2s both before and after this change.
  let deadline = @async.now() + timeout_ms.to_int64()
  while true {
    let mut alive = false
    for entry in tree {
      if entry.pid <= 0 {
        continue
      }
      match read_proc_stat(entry.pid) {
        Some(stat) =>
          if stat.state != 'Z' &&
            (entry.start <= 0L || stat.start == entry.start) {
            alive = true
          }
        None => ()
      }
    }
    if !alive {
      return true
    }
    if @async.now() >= deadline {
      return false
    }
    @async.sleep(50)
  }
  false
}

///|
/// Union of two snapshots, one entry per pid.
///
/// The first snapshot wins: a pid that appears in both is still the process
/// captured there, and the later entry for the same pid may already describe a
/// recycled stranger. Entries that only the second snapshot has are children
/// spawned after the first look, which are still ours to kill.
pub fn merge_trees(
  first : Array[ProcStat],
  second : Array[ProcStat],
) -> Array[ProcStat] {
  let merged = first.copy()
  for entry in second {
    let mut known = false
    for existing in first {
      if existing.pid == entry.pid {
        known = true
        break
      }
    }
    if !known {
      merged.push(entry)
    }
  }
  merged
}

///|
/// Send `sig` to `root` and every descendant. Returns how many processes were
/// signalled; `0` when the root is already gone.
pub async fn kill_tree(root : Int32, sig : Int32) -> Int32 {
  match snapshot_tree(root) {
    None => {
      warn_no_proc()
      if root > 0 {
        send_signal(root, sig)
        1
      } else {
        0
      }
    }
    Some(tree) => signal_members(tree, sig)
  }
}
