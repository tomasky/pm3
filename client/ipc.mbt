///|
/// Client side of the pm3 IPC protocol: find (or start) the daemon and send
/// it one request.

///|
/// The port published by a running daemon, if any.
async fn read_port_file() -> Int32? {
  let path = @pm3.pm3_port_path()
  let exists = @fs.exists(path) catch { _ => false }
  if !exists {
    return None
  }
  let text = @fs.read_file(path).text() catch { _ => return None }
  @pm3.parse_non_negative_int(text.trim())
}

///|
/// The secret the daemon published, if this user can read it.
///
/// Failing to read it is not "there is no daemon": the file lives next to the
/// port file, so a state directory this user cannot read is a state directory
/// whose daemon this user is not allowed to drive. The caller says so instead
/// of spawning a second daemon that would fail the same way.
async fn read_token() -> String? {
  let text = @fs.read_file(@pm3.pm3_token_path()).text() catch {
    _ => return None
  }
  let token = text.trim().to_owned()
  if token.length() == 0 {
    return None
  }
  Some(token)
}

///|
/// What happened when a client asked the daemon something.
///
/// `Absent` and `Silent` are the distinction that took a measurement to find, and
/// it is the one that decides whether to spawn. A port that refuses a connection
/// says no daemon is there — the answer to that is to start one. A port that
/// *accepts* and then says nothing says something is there and will not talk — the
/// answer to that is to report it, because a second daemon cannot help and becomes
/// the orphan `pm3 doctor --fix` exists to clean up.
///
/// Measured before this distinction existed, against a socket that accepts and
/// never answers: `pm3 list` sat silent for **42s** and then printed
/// `no processes managed by pm3` with exit 0. Every supervised app was still
/// running; the client had decided an unanswered question was an empty answer.
pub(all) enum Reach {
  /// The daemon answered.
  Answered(@pm3.Response)
  /// Nothing is listening: no port file, or the connect was refused.
  Absent
  /// Something accepted the connection and never finished answering.
  Silent
}

///|
/// One best-effort request/response round trip.
async fn try_call(request : @pm3.Request, timeout_ms~ : Int32 = 5000) -> Reach {
  let port = match read_port_file() {
    Some(p) => p
    None => return Reach::Absent
  }
  let addr = @socket.Addr::parse("127.0.0.1:\{port}") catch {
    _ => return Reach::Absent
  }
  // A refused connect is the only evidence here that nothing is home. Everything
  // past this point is "something is there".
  let conn = @socket.Tcp::connect(addr) catch { _ => return Reach::Absent }
  defer conn.close()
  // Every request carries the token, including `ping`: a daemon that answered
  // without one would still tell an unprivileged local user whether a root
  // daemon is running and on which port.
  match read_token() {
    Some(token) => request.token = token
    None => ()
  }
  let sent = try {
    conn.write(@pm3.encode_request(request))
    true
  } catch {
    _ => false
  }
  if !sent {
    return Reach::Silent
  }
  // The bound is *here*, not around the call: a `with_timeout_opt` in the caller
  // cancels this function, and a cancelled call cannot return `Silent` — it returns
  // nothing, which the caller then reads as "no daemon" and answers by spawning
  // one. Measured before this moved: `pm3 list` against a port that accepted and
  // never answered ran the version probe (10s) and the request (10s), then spawned
  // a daemon anyway and printed `no processes managed by pm3` with exit 0.
  //
  // The `catch` is inside the bound, not around it: a reset while waiting is an
  // answer of a kind — something was there and closed — and it must become
  // `Silent` rather than an exception that reaches the top level as
  // `pm3: unexpected failure`. Measured, in `pm3 update`: the daemon it had just
  // killed still had a listener closing at the moment the client wrote, and the
  // reset took the command down instead of reporting a reachable state.
  //
  // Cancellation is not caught here: `catch` cannot capture it (see the async
  // package's notes on cancellation), so the bound still ends the read on time.
  let attempt = @async.with_timeout_opt(timeout_ms, () => {
    conn.read_until("\n") catch {
      _ => None
    }
  })
  match attempt {
    Some(Some(text)) =>
      match @pm3.decode_response(text) {
        Some(response) => Reach::Answered(response)
        // An answer this build cannot read is still an answer: it names skew, not
        // absence, and spawning would be the wrong move for it too.
        None => Reach::Silent
      }
    // EOF with no line, or the bound: connected and did not answer.
    _ => Reach::Silent
  }
}

///|
/// Whether the process `pid` is still alive, asked without a signal.
async fn is_alive(pid : Int32) -> Bool {
  (@fs.kind("/proc/\{pid}") catch { _ => @fs.Unknown }) == @fs.Directory
}

///|
/// Take the start lock, or report that another client already holds it.
///
/// `CreateNew` is the atomic part: exactly one of two racing clients creates
/// the file and the other fails. A lock left behind by a client that died
/// mid-spawn names a pid; once that pid is gone the lock is stale and is
/// replaced, so a crash cannot wedge every later command.
///
/// `path` exists so the tests can race over a scratch directory instead of the
/// real state directory; callers use the default.
async fn take_start_lock(path? : String, grace_ms~ : Int64 = 5000L) -> Bool {
  let path = match path {
    Some(path) => path
    None => @pm3.pm3_start_lock_path()
  }
  let write_lock = () => {
    try {
      @fs.write_file(
        path,
        @daemon.pm3_getpid().to_string(),
        create_mode=@fs.CreateNew,
      )
      true
    } catch {
      _ => false
    }
  }
  if write_lock() {
    return true
  }
  if !lock_is_stale(path, grace_ms) {
    return false
  }
  // Replacing a stale lock is itself a race, so it goes through the same
  // atomic create: whoever recreates it first owns the spawn. The remove can
  // fail for a reason `allow_missing` does not cover — a state directory this
  // user cannot write — and that is the caller's answer, not an exception.
  @fs.remove(path, allow_missing=true) catch {
    _ => ()
  }
  write_lock()
}

///|
/// Whether the lock at `path` was left by a process that no longer exists.
///
/// The `CreateNew` that takes the lock and the write of the pid into it are
/// two syscalls, so a second client can read the file while it is still empty.
/// Reading that as "stale" let the second client delete a lock a live client
/// had just taken and spawn a second daemon, which is the whole race the lock
/// exists to prevent — observed once in twelve runs of eight concurrent
/// clients.
///
/// Unparseable content means "wait", and how long is answered by the *file*: an
/// empty lock carries the mtime of its own creation, so its age says how long
/// ago someone took it. A lock left by a client killed mid-spawn stops getting
/// older only if time stops, so it is still reclaimed — after `grace_ms`, not
/// after a fixed number of looks.
async fn lock_is_stale(path : String, grace_ms : Int64) -> Bool {
  while true {
    let text = @fs.read_file(path).text() catch { _ => return true }
    match @pm3.parse_non_negative_int(text.trim()) {
      Some(pid) => return !is_alive(pid)
      None => {
        // Empty or garbage: the gap between `CreateNew` and the write that
        // follows. A count of retries would be a guess about how long another
        // process needs for one write, and that process can be stopped,
        // cgroup-throttled or descheduled for longer than the guess allows — at
        // which point its live lock is stolen and two daemons start, the very
        // thing this lock prevents. Age is a fact about the file.
        let mtime = @fs.mtime(path) catch { _ => return true }
        let age_ms = @async.now() -
          (mtime.0 * 1000L + mtime.1.to_int64() / 1000000L)
        if age_ms >= grace_ms {
          return true
        }
        @async.sleep(50)
      }
    }
  }
  true
}

///|
/// Whether a daemon is already reachable, checked while holding the start
/// lock.
///
/// The port file can appear at any moment, including between this client's
/// failed first request and the point where it acquires the lock. Spawning
/// then would leave a second daemon that nobody can see, so the file is
/// re-read here and a `ping` settles whether the process behind it is alive.
/// A port file left by a daemon that was killed answers nothing, which is the
/// case that must still spawn.
async fn daemon_already_running() -> Bool {
  if read_port_file() is None {
    return false
  }
  // Three tries, not twenty: this answers "is it there", not "wait for it". Twenty
  // seconds spent here is what made `pm3 list` against an unresponsive port sit for
  // 42s before doing anything — measured, and on a port that was not even a pm3
  // daemon, so the waiting bought nothing at all.
  for _ in 0..<3 {
    match try_call(@pm3.Request::new(@pm3.cmd_ping), timeout_ms=1000) {
      Reach::Answered(response) => return response.ok
      // `Silent` is *not* "already running". Measured: a daemon being shut down by
      // `pm3 update` keeps its listener open until its last moment and answers
      // nothing during it, so reading silence as a live daemon made `start_daemon`
      // return without spawning — and the next command then reported a port that
      // had already stopped existing. Silence is a socket state; whether a daemon
      // process exists is a question for `find_daemons`, which is what
      // `start_daemon` asks before deciding to wait.
      _ => @async.sleep(100)
    }
  }
  false
}

///|
/// Launch the daemon detached, with its output redirected to `~/.pm3/pm3.log`.
pub async fn start_daemon() -> Unit {
  @fs.mkdir(@pm3.pm3_state_dir(), recursive=true, allow_exist=true) catch {
    _ => ()
  }
  let exe = @fs.realpath("/proc/self/exe") catch { _ => return }
  let log = @pm3.pm3_daemon_log_path()
  // Whoever takes the lock spawns; everyone else waits for the port file the
  // winner's daemon publishes. Without this, two clients that both miss
  // `daemon.port` spawn two daemons, and the loser becomes an orphan nothing
  // can list or stop.
  if !take_start_lock() {
    // No lock file after a failed create means the create is what failed, and
    // the reason is almost always ownership: this home and the daemon in it
    // belong to another user. Waiting ten seconds for a port that will never
    // appear only hides that.
    if !(@fs.exists(@pm3.pm3_start_lock_path()) catch { _ => false }) {
      print_error(
        "pm3: \{@pm3.pm3_home()} is not writable by this user; the daemon there belongs to someone else",
      )
      return
    }
    for _ in 0..<100 {
      @async.sleep(100)
      if read_port_file() is Some(_) {
        @async.sleep(150)
        return
      }
    }
    return
  }
  defer (@fs.remove(@pm3.pm3_start_lock_path(), allow_missing=true) catch {
    _ => ()
  })
  // The lock only excludes clients that reach it at the same time. A client
  // whose first request failed may acquire it just after the previous holder
  // released it, so re-check under the lock: a daemon that is already
  // answering means this client has nothing to spawn.
  if daemon_already_running() {
    return
  }
  // A daemon that is already there may be starting, busy or exiting, and from a
  // socket those look the same: nothing answers. What differs is the process — it
  // is there while it starts and while it exits, and only its absence means
  // spawning is the right move.
  //
  // Measured, both ways round. A daemon that renames itself for `ps` before it
  // publishes `daemon.port` is invisible to `daemon_already_running`, which only
  // asks the socket: ten starts in ten, a command run in that window spawned a
  // second daemon for a home that already had one. And a daemon being shut down by
  // `pm3 update` removes `daemon.port` *before* it exits, so "the port file is
  // gone" is the wrong thing to spawn on too — reading it that way made `pm3
  // update` fail outright, refusing to start the daemon it had just stopped.
  for attempt in 0..<20 {
    if daemon_already_running() {
      return
    }
    // `attempt > 0`: on the first pass a daemon that is merely slow to fork has
    // not had time to be found, and reading its absence as "gone" would spawn the
    // very second daemon this loop exists to prevent.
    if attempt > 0 && @daemon.find_daemons(@pm3.pm3_home()).length() == 0 {
      break
    }
    @async.sleep(500)
  }
  // Still there after ten seconds and still not answering. Waiting longer does not
  // make it answer; spawning does not reach it either, and the loser of that race
  // is an orphan nothing can list or stop.
  if @daemon.find_daemons(@pm3.pm3_home()).length() > 0 {
    // The reason a *fresh* start gets here is ownership: the home and the daemon
    // in it belong to another user, so no amount of waiting produces an answer.
    if !(@fs.exists(@pm3.pm3_start_lock_path()) catch { _ => false }) {
      print_error(
        "pm3: \{@pm3.pm3_home()} is not writable by this user; the daemon there belongs to someone else",
      )
      return
    }
    print_error(
      "pm3: a daemon for \{@pm3.pm3_home()} is running but does not answer; not starting a second one — run `pm3 doctor`",
    )
    return
  }
  let out = @process.redirect_to_file(
    log,
    append=true,
    create_mode=@fs.OpenOrCreate,
  ) catch {
    _ => return
  }
  let err = @process.redirect_to_file(
    log,
    append=true,
    create_mode=@fs.OpenOrCreate,
  ) catch {
    _ => return
  }
  // Saying so, because it is a start nobody asked for. PM2 measured: `pm2 list` and `pm2 ping`
  // with no daemon print `Spawning PM2 daemon with pm2_home=…`, and print it on **stdout**,
  // where it corrupts machine output — `pm2 jlist` with no daemon does not parse as JSON
  // (measured). pm3 keeps the fact and moves the stream: stderr, so `pm3 list --json` is still
  // JSON while a person still sees that a daemon appeared.
  @stdio.stderr.write(
    "pm3: spawning the daemon for \{@pm3.pm3_home()} (no daemon was running); its log is \{@pm3.pm3_daemon_log_path()}\n",
  )
  // The daemon renames itself for `ps` by overwriting its argv block, so the
  // title rides along as an argument: that reserves room for titles longer
  // than `<binary> daemon`, the way PM2's `node …/Daemon.js` command line
  // reserves room for `PM2 v7.0.4: God Daemon (…)`.
  ignore(
    @process.spawn_orphan(
      exe,
      ["daemon", @pm3.daemon_process_title()],
      stdout=out,
      stderr=err,
    ),
  ) catch {
    _ => return
  }
  for _ in 0..<100 {
    @async.sleep(100)
    if read_port_file() is Some(_) {
      // Give the accept loop a moment to come up.
      @async.sleep(150)
      return
    }
  }
}

///|
/// The daemon's word for "up, understood you, declining to act".
///
/// Stamped by `refusal` in `daemon/daemon.mbt`. Kept as a literal on both sides
/// because the wire carries a message string, not a kind: the client cannot ask a
/// daemon that predates a field what that field means.
let refusal_prefix : String = "refused: "

///|
/// Whether this client already compared its build with the daemon's. The
/// daemon cannot change version under a running command, so one check is
/// enough.
let daemon_version_checked : Ref[Bool] = Ref(false)

///|
/// PM2's warning for a daemon left over from another build, with pm3's
/// wording and the command that fixes it.
fn version_skew_warning(remote : String, own : String) -> String {
  let outdated = ">>>> In-memory pm3 is out-of-date, do:"
  let fix = ">>>> $ pm3 update"
  let buf = StringBuilder()
  buf.write_string("\n")
  buf.write_string(if colors() { @pm3.red_bold(outdated) } else { outdated })
  buf.write_string("\n")
  buf.write_string(if colors() { @pm3.red_bold(fix) } else { fix })
  buf.write_string("\n")
  buf.write_string(
    "In memory pm3 version: " +
    (if colors() { @pm3.blue_bold(remote) } else { remote }),
  )
  buf.write_string("\n")
  buf.write_string(
    "Local pm3 version: " + (if colors() { @pm3.blue_bold(own) } else { own }),
  )
  buf.write_string("\n\n")
  buf.to_string()
}

///|
/// Warn, the way PM2 does, when the daemon answering requests comes from a
/// different build: an old daemon silently ignores options it does not know,
/// and this client may not be able to read every field of its answers. Never
/// starts a daemon — one this client launches is its own build — and gives up
/// quietly when nothing answers.
async fn warn_if_daemon_is_stale() -> Unit {
  if daemon_version_checked.val {
    return
  }
  daemon_version_checked.val = true
  let request = @pm3.Request::new(@pm3.cmd_version)
  // One second, not ten: this probe exists to *warn*, and a warning that costs a
  // ten-second wait on every command is worse than the skew it reports. Nothing
  // here spawns a daemon, so `Absent` and `Silent` are both simply "no answer".
  match try_call(request, timeout_ms=1000) {
    Reach::Answered(response) => {
      // A refusal is not evidence of skew: the daemon is up, understood the
      // request, and declined it. Measured before this, with 128 connections
      // held, `pm3 list` printed
      //
      //     >>>> In-memory pm3 is out-of-date, do: $ pm3 update
      //
      // about a daemon of the same build that had merely refused for capacity —
      // sending the operator to run a command that cannot help, and away from the
      // one that would (closing the connections).
      if !response.ok && response.msg.has_prefix(refusal_prefix) {
        return
      }
      // A daemon old enough to not know `version` answers with a failure.
      let remote = if response.ok { response.msg } else { "unknown" }
      if remote != @pm3.pm3_version {
        @stdio.stdout.write(version_skew_warning(remote, @pm3.pm3_version))
      }
    }
    _ => ()
  }
}

///|
/// Block until the daemon stops answering, used after `kill` so a new daemon
/// does not race the old one for the home.
async fn wait_for_daemon_exit() -> Unit {
  for _ in 0..<50 {
    match try_call(@pm3.Request::new(@pm3.cmd_ping), timeout_ms=1000) {
      // `Absent`, not `Silent`: a daemon that stopped answering but still holds
      // the port has not exited, which is the case this wait exists to see end.
      Reach::Absent => return
      _ => @async.sleep(100)
    }
  }
}

///|
/// Send a request, starting the daemon on first use. A daemon left over from
/// another build is announced before the request goes out (except for `kill`,
/// which is already on its way to that daemon).

///|
/// How long a command that answers at once may take: five seconds.
///
/// The daemon answers a `list` or a `start` as soon as it reads it, so this is not
/// a limit on the work — it is the point where "slow" becomes "not coming". Five
/// seconds matches the daemon's own request-line deadline: one number to remember,
/// and the side that is waiting is never the side that gives up first for no
/// reason.
let default_call_timeout_ms : Int32 = 5000

///|
/// What `stop` and `restart` cost beyond the app's own `kill_timeout`: the signal,
/// the wait for the exit, the state save. Five seconds is slack, not a measurement
/// of anything — the measurement is `kill_timeout`, which is in `dump.json`.
let halt_grace_ms : Int32 = 5000

///|
/// The app records in `dump.json`, read without asking the daemon — the daemon is
/// what this is for. An unreadable dump is `[]`: a budget guessed from nothing is
/// the default budget, not a failure.
async fn dump_apps() -> Array[@pm3.App] {
  let text = @fs.read_file(@pm3.pm3_dump_path()).text() catch { _ => return [] }
  let parsed = @json.parse(text) catch { _ => return [] }
  match @pm3.app_records_from_json(parsed) {
    Some(apps) => apps
    None => []
  }
}

///|
/// How long this request may legitimately take to answer.
///
/// Most commands answer as soon as they are read. `stop` and `restart` do not:
/// they send the graceful signal and wait out the app's `kill_timeout` before
/// escalating, so the daemon is *quiet* for exactly that long and looks wedged to
/// anything that counts silence. Measured: an app that ignores `SIGINT` with
/// `kill_timeout = 10000` made `pm3 stop` take more than 9s, and a client that did
/// not know the number reported
///
///     pm3: the daemon ... accepted the connection and never answered
///
/// with exit 1 while the daemon was doing exactly what it had been told.
///
/// The number is in `dump.json`, which this client already reads for `list`, so it
/// is asked for rather than guessed. Guessing low is what costs a false failure,
/// so an unreadable dump falls back to the default and the default is generous.
fn call_budget_ms(request : @pm3.Request, apps : Array[@pm3.App]) -> Int32 {
  if request.cmd != @pm3.cmd_stop && request.cmd != @pm3.cmd_restart {
    return default_call_timeout_ms
  }
  // The same selection the daemon will make (`select_lifecycle_apps`): no name and
  // `all` are every app, a number is a `pm_id`, a name is one app, and anything else
  // may be a namespace. Measured, this function used to match `all` as an app name,
  // found nothing, and fell back to the 5s default — so `pm3 stop all` over five
  // daemonizing apps reported
  //
  //     pm3: the daemon ... accepted the connection and never answered
  //
  // at 11.6s about a daemon that was still stopping them exactly as asked.
  //
  // Summed, not maximised: the daemon stops the selected apps one at a time and each
  // one gets its own grace before its own escalation. Measured, one daemonizing app
  // costs 2178ms — `kill_timeout` 1600ms, SIGKILL, then the reaping — so five of them
  // is not five times the *maximum* of anything, it is the sum.
  let target = if request.args.length() > 0 {
    Some(request.args[0])
  } else {
    None
  }
  let mut matched = 0
  let mut total = 0
  for app in apps {
    let applies = match target {
      None => true
      Some(name) =>
        name == "all" ||
        app.name == name ||
        app.pm_id.to_string() == name ||
        app.app_namespace == name
    }
    if applies {
      matched = matched + 1
      total = total + app.kill_timeout + halt_grace_ms
    }
  }
  if matched == 0 {
    // Nothing was selected — an unknown name, or an empty table. The answer is a
    // refusal that arrives at once, so the default is generous rather than wrong.
    default_call_timeout_ms
  } else {
    total
  }
}

///|
/// Whether repeating `cmd` costs nothing. A read may be resent after an unanswered attempt;
/// anything that changes state may not, because the second copy is a second command.
fn is_read_only(cmd : String) -> Bool {
  cmd == @pm3.cmd_ping ||
  cmd == @pm3.cmd_version ||
  cmd == @pm3.cmd_list ||
  cmd == @pm3.cmd_describe ||
  cmd == @pm3.cmd_get_logrotate ||
  cmd == @pm3.cmd_get_config
}

///|
/// A failure that says the daemon was reached and not what was wrong with it.
fn no_answer(port : Int32?) -> @pm3.Response {
  let at = match port {
    Some(p) => "port \{p}"
    None => "the published port"
  }
  @pm3.Response::failure(
    "the daemon answering on \{at} accepted the connection and never answered; not starting a second one — run `pm3 doctor`, or read \{@pm3.pm3_daemon_log_path()} for a wedged daemon",
  )
}

///|
/// Send a request, starting the daemon on first use. A daemon left over from
/// another build is announced before the request goes out (except for `kill`,
/// which is already on its way to that daemon).
pub async fn call(request : @pm3.Request) -> @pm3.Response {
  if request.cmd != @pm3.cmd_kill {
    warn_if_daemon_is_stale()
  }
  // Read before the attempt: after a spawn the file names the new daemon, and the
  // message below is about the one that did not answer.
  let port = read_port_file()
  // A lifecycle command may have to wait for the app lock another command is holding — measured,
  // `pm3 delete a` behind a `restart all` of three apps that ignore the signal waited out the
  // shared grace, and the 5s default expired first. The answer was then lost with the
  // connection and the command was sent again (see the resend rule below); with the resend gone
  // the smaller budget would only turn that wait into "accepted the connection and never
  // answered" for work that had been done. A floor, not a multiplication: `stop all` over
  // twenty apps already sums its own graces and needs no help.
  let budget = call_budget_ms(request, dump_apps())
  // `budget` stays what the command itself is expected to cost, and the loop below uses it to
  // tell a working daemon from a wedged one. Only the first attempt gets the floor.
  let first_budget = if is_read_only(request.cmd) || budget >= 30_000 {
    budget
  } else {
    30_000
  }
  // No `with_timeout_opt` around this. `try_call` bounds its own read and returns
  // a `Reach`, and wrapping it again only put the caller's cancellation in a race
  // with that bound — the caller won, the call returned nothing, and "nothing" was
  // indistinguishable from "no daemon there". Measured before removing it: 44s
  // against a port that accepted and never answered, two waits of ten seconds
  // learning the same thing twice.
  let started = @async.now()
  match try_call(request, timeout_ms=first_budget) {
    Reach::Answered(response) => response
    Reach::Silent => {
      // Connected, and then nothing. Two things look like this, and neither is an
      // empty process list: a daemon that is working — halting an app, waiting out
      // a `kill_timeout` — and one that is wedged. Spawning a second daemon is the
      // wrong answer to both: the thing on that port already holds the home.
      //
      // The budget above covers the working case, and the daemon's own log covers
      // the rest: a daemon that is *doing* something writes a line about it, while
      // a wedged one writes nothing at all. So the wait continues while the log
      // moves, and the report comes when it stops — measured: a foreign occupant
      // that never writes a line is named in 11.1s with its port, where the budget
      // alone would have called a working `stop` dead.
      let log = @pm3.pm3_daemon_log_path()
      let mut mark = @fs.file_size(log) catch { _ => 0L }
      let mut quiet = 0
      // Bounded at the wall clock, not at a retry count: 44 probes of 250ms is
      // eleven seconds of not answering *after* the budget above, which is already
      // the app's own `kill_timeout` plus slack.
      for _ in 0..<44 {
        @async.sleep(250)
        // Resending a *read* is free; resending a lifecycle command is a second lifecycle
        // command. Measured, `pm3 delete a` issued while `restart all` held the app lock
        // retried on every pass, the first request deleted the app, and the queued copies
        // answered `no such process` — so the client printed a failure for work that had been
        // done (2 of 4 runs, the daemon log showing `apps=1` then `apps=0 missing=[a]` for one
        // command). A `restart` duplicated this way pays its grace twice.
        //
        // So only a read is resent. For the others the wait is the same — the log's movement
        // still tells a working daemon from a wedged one — and the answer, if it was lost with
        // the connection, is an honest `no_answer` rather than a second execution.
        let resent : @pm3.Response? = if is_read_only(request.cmd) {
          match try_call(request, timeout_ms=250) {
            Reach::Answered(response) => return response
            // The daemon exited while we waited: its port file is gone, which is the
            // one state where spawning is the right move.
            Reach::Absent =>
              if request.cmd == @pm3.cmd_kill {
                return @pm3.Response::success("pm3 daemon shutting down")
              } else {
                start_daemon()
                return match try_call(request, timeout_ms=budget) {
                  Reach::Answered(response) => response
                  _ =>
                    @pm3.Response::failure(
                      "cannot reach the pm3 daemon; read \{@pm3.pm3_daemon_log_path()}",
                    )
                }
              }
            Reach::Silent => None
          }
        } else if read_port_file() is None {
          // No daemon is listening: whatever it was doing died with it, so the work has to be
          // sent again and this is the one case where that is true.
          start_daemon()
          return match try_call(request, timeout_ms=budget) {
            Reach::Answered(response) => response
            _ =>
              @pm3.Response::failure(
                "cannot reach the pm3 daemon; read \{@pm3.pm3_daemon_log_path()}",
              )
          }
        } else {
          None
        }
        if resent is None {
          let now = @fs.file_size(log) catch { _ => mark }
          if now == mark {
            quiet = quiet + 1
          } else {
            // Any movement — growth, or a rotation that made it smaller — is the
            // daemon doing something rather than nothing.
            mark = now
            quiet = 0
          }
        }
        // Two seconds without a line, and past the budget the request itself
        // earned: this daemon is not working on it.
        if quiet >= 8 &&
          @async.now() - started > (budget + halt_grace_ms).to_int64() {
          return no_answer(port)
        }
      }
      // Still answering nothing after the budget and eleven seconds of retries.
      // Reporting is the answer; the operator has a port to look at and a log to
      // read, which is more than a second daemon would give them.
      no_answer(port)
    }
    // Nothing is listening: no port file, or the connect was refused. This is the
    // one case where spawning is the answer — except for `kill`, whose goal is already
    // true. Measured, a second `pm3 kill` right after the first booted a daemon just to
    // kill it (the log showed a second `New PM3 Daemon started`), so a script doing
    // `pm3 kill && pm3 start` created the daemon its own `start` was about to create, a
    // moment early and with nothing to supervise. `pm2 kill` measured three times in a row
    // never spawns.
    Reach::Absent =>
      if request.cmd == @pm3.cmd_kill {
        @pm3.Response::success("pm3 daemon shutting down")
      } else {
        start_daemon()
        match try_call(request, timeout_ms=budget) {
          Reach::Answered(response) => response
          Reach::Silent => no_answer(port)
          Reach::Absent =>
            @pm3.Response::failure(
              "cannot reach the pm3 daemon; read \{@pm3.pm3_daemon_log_path()}",
            )
        }
      }
  }
}
