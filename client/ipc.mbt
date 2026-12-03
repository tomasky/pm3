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
/// One best-effort request/response round trip. Returns `None` when the
/// daemon is unreachable.
async fn try_call(request : @pm3.Request) -> @pm3.Response? {
  let port = match read_port_file() {
    Some(p) => p
    None => return None
  }
  let addr = @socket.Addr::parse("127.0.0.1:\{port}") catch { _ => return None }
  let conn = @socket.Tcp::connect(addr) catch { _ => return None }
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
    return None
  }
  let line = conn.read_until("\n") catch { _ => return None }
  match line {
    None => None
    Some(text) => @pm3.decode_response(text)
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
  for _ in 0..<20 {
    match
      @async.with_timeout_opt(1000, () => {
        try_call(@pm3.Request::new(@pm3.cmd_ping))
      }) {
      Some(Some(response)) => return response.ok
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
  // A daemon that exists but has not published `daemon.port` yet is invisible to
  // `daemon_already_running`, which only ever asks the socket — and a daemon
  // loading its dump has no socket to answer on. Measured before this, ten starts
  // in ten: a command run in that window spawned a second daemon for a home that
  // already had one, and the newcomer was an orphan nothing could list or stop.
  //
  // `find_daemons` reads /proc and asks the *process*, which is the one source
  // that does not go quiet while a daemon is coming up. Waiting is the answer, not
  // spawning: the daemon that is already there is the one holding the home, and a
  // second one cannot help even if the first never answers.
  if @daemon.find_daemons(@pm3.pm3_home()).length() > 0 {
    for _ in 0..<100 {
      @async.sleep(100)
      if read_port_file() is Some(_) {
        // The same settling pause as above: published is not yet accepting.
        @async.sleep(150)
        return
      }
    }
    print_error(
      "pm3: a daemon for \{@pm3.pm3_home()} is running but never published \{@pm3.pm3_port_path()}; not starting a second one — run `pm3 doctor`",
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
  match @async.with_timeout_opt(10000, () => try_call(request)) {
    Some(Some(response)) => {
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
    match
      @async.with_timeout_opt(1000, () => {
        try_call(@pm3.Request::new(@pm3.cmd_ping))
      }) {
      Some(None) => return
      _ => @async.sleep(100)
    }
  }
}

///|
/// Send a request, starting the daemon on first use. A daemon left over from
/// another build is announced before the request goes out (except for `kill`,
/// which is already on its way to that daemon).
pub async fn call(request : @pm3.Request) -> @pm3.Response {
  if request.cmd != @pm3.cmd_kill {
    warn_if_daemon_is_stale()
  }
  match @async.with_timeout_opt(10000, () => try_call(request)) {
    Some(Some(response)) => response
    _ => {
      start_daemon()
      match @async.with_timeout_opt(10000, () => try_call(request)) {
        Some(Some(response)) => response
        _ => @pm3.Response::failure("cannot reach the pm3 daemon")
      }
    }
  }
}
