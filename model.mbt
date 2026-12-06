///|
/// The managed-application model.
///
/// `App` doubles as the launch specification and the live runtime record,
/// mirroring PM2's `pm2_env`. It is serialized verbatim to `dump.json` so a
/// restart of the daemon can resurrect the process list.

///|
pub let status_online : String = "online"

///|
pub let status_stopped : String = "stopped"

///|
pub let status_stopping : String = "stopping"

///|
pub let status_launching : String = "launching"

///|
pub let status_errored : String = "errored"

///|
/// A process managed by pm3.
#derive(Eq, Debug, ToJson, FromJson)
pub(all) struct App {
  // --- identity ---
  mut pm_id : Int32
  mut name : String
  /// The namespace the app belongs to — PM2's `pm2_env.namespace`. `default`
  /// unless `--namespace` (or the config file) says otherwise. The field is
  /// named `app_namespace` because `namespace` is a reserved word in MoonBit;
  /// the option and the config key keep PM2's spelling.
  mut app_namespace : String
  // --- launch ---
  mut script : String
  mut args : Array[String]
  /// Empty means "execute `script` directly"; otherwise `script` is passed as
  /// the first argument to this interpreter (e.g. `python3`, `node`, `bash`).
  mut interpreter : String
  /// Arguments passed to the interpreter, before the script — PM2's
  /// `node_args` / `interpreter_args`. For example `["--harmony"]` turns
  /// `node script.js` into `node --harmony script.js`.
  mut interpreter_args : Array[String]
  mut cwd : String
  mut env : Map[String, String]
  // --- logs ---
  mut out_log : String
  mut err_log : String
  /// Send both stdout and stderr to `out_log`.
  mut merge_logs : Bool
  /// Optional `moment`-style prefix stamped onto every log line.
  mut log_date_format : String
  // --- supervision ---
  mut autorestart : Bool
  mut max_restarts : Int32
  /// Delay before a restart, in milliseconds.
  mut restart_delay : Int32
  /// A process that dies sooner than this is considered unstable.
  mut min_uptime : Int32
  /// Restart when RSS exceeds this many bytes. `0` disables the check.
  mut max_memory_restart : Int64
  /// Grace period before SIGKILL, in milliseconds.
  mut kill_timeout : Int32
  /// Signal used for graceful shutdown.
  mut kill_signal : String
  /// Exit codes that should *not* trigger an automatic restart.
  mut stop_exit_codes : Array[Int32]
  /// PM2's `cron_restart`: a five-field cron pattern. The app is restarted in place when the
  /// pattern matches — measured, PM2 7.1.3 changes the pid and increments `restart_time` at the
  /// minute boundary while the record stays `online` under the same `pm_id`. Empty means never.
  mut cron_restart : String
  // --- runtime state ---
  mut status : String
  /// The app's own version — the `version` of the nearest `package.json` at
  /// or above its script, PM2's `pm2_env.version`. `N/A` when there is none.
  mut version : String
  /// Login name of the user that started the app, PM2's `pm2_env.username`.
  mut username : String
  /// What the user asked for: `online` or `stopped`.
  mut desired_state : String
  mut pid : Int32
  /// The kernel's `starttime` for `pid` (clock ticks since boot, `/proc/<pid>/stat`
  /// field 22), recorded when the process was started. A pid alone does not
  /// name a process — the kernel recycles them — so this is what lets
  /// `resurrect` tell its own orphan from a stranger that inherited the pid,
  /// which is the bug PM2's stale `_tree_pids` caused. `0` means "unknown",
  /// and an unknown pid is never signalled.
  mut pid_start : Int64
  /// The process group the app leads, or `0` when it does not lead one.
  ///
  /// Launched through `setsid`, an app gets its own session and group, whose id is
  /// the app's pid at launch. That id is kept apart from `pid` on purpose:
  /// `mark_exited` clears `pid` when the root dies, and a program that daemonizes
  /// is exactly the case where the root dies first and the group is all that is
  /// left to signal. Measured, sharing that field lost the group id at the moment
  /// it mattered and the stop answered `stopped 1 process(es)` about a worker that
  /// kept running.
  mut group_id : Int32
  /// The kernel's `starttime` for the group leader (`group_id`). A group id is a
  /// pid, so it can be recycled into a stranger's session; nothing is signalled
  /// unless a live member of the group started no earlier than this.
  mut group_start : Int64
  mut restarts : Int32
  mut unstable_restarts : Int32
  mut created_at : Int64
  mut started_at : Int64
  mut stopped_at : Int64
  mut exit_code : Int32
  mut out_log_size : Int64
  mut err_log_size : Int64
  mut memory : Int64
  mut cpu : Double
  mut last_start_ms : Int64
}

///|
/// Why `name` cannot name an app, or `None` when it can.
///
/// A name is not only a label: `default_log_path` builds
/// `<home>/logs/<name>-out.log` out of it, and `pm3 flush` truncates and
/// `prune` unlinks whatever path comes back. A name carrying `/` or `..`
/// therefore lets the caller pick a file outside the state directory —
/// `pm3 start sh --name ../../../etc/x` had pm3 create logs in `/etc` as the
/// daemon's user. PM2 shipped two advisories for this shape once module names
/// reached a path (GHSA-wg6h-79r6-hmj7, GHSA-47x5-53jc-g6m5); a name never
/// reaches a shell here, but it does reach a path.
pub fn app_name_problem(name : String) -> String? {
  if name.length() == 0 {
    return Some("a name cannot be empty")
  }
  if name.length() > 64 {
    return Some("a name is at most 64 bytes")
  }
  if name == "." || name == ".." {
    return Some("`\{name}` is a directory, not a name")
  }
  for i in 0..<name.length() {
    let c = match name.get_char(i) {
      Some(c) => c
      None => continue
    }
    if c == '/' {
      return Some("a name cannot contain `/`: the log path is built from it")
    }
    if c == '\\' {
      return Some("a name cannot contain `\\`: the log path is built from it")
    }
    if c.to_int() < 32 || c.to_int() == 127 {
      return Some("a name cannot contain control characters")
    }
  }
  None
}

///|
/// `name` with anything unprintable replaced, for messages about a name that
/// was just rejected: a control character in a terminal can rewrite the line
/// that explains what went wrong.
pub fn display_name(name : String) -> String {
  let buf = StringBuilder()
  for i in 0..<name.length() {
    match name.get_char(i) {
      Some(c) =>
        if c.to_int() < 32 || c.to_int() == 127 {
          buf.write_char('?')
        } else {
          buf.write_char(c)
        }
      None => ()
    }
  }
  buf.to_string()
}

///|
/// Default log path for a stream (`out` or `err`) of an application.
///
/// The file names are PM2's, measured: `<name>-out.log` and `<name>-error.log` — `pm2 logs`
/// prints the second, and pm3 used to write `<name>-err.log`. A script or a log shipper that
/// follows PM2's name then watched a file nothing wrote while pm3 created a second, empty one,
/// and nothing said so. A record in a dump keeps whatever path it was started with, so an
/// existing app is unaffected; the name applies to apps started from here on.
pub fn default_log_path(name : String, stream : String) -> String {
  let suffix = if stream == "err" { "error" } else { stream }
  path_join(pm3_log_dir(), "\{name}-\{suffix}.log")
}

///|
/// The login name of the user running pm3 — PM2's `pm2_env.username`, taken
/// from `Common.getCurrentUsername`: the passwd entry of the effective user
/// comes first, the usual environment variables are the fallback.
pub fn current_username() -> String {
  match passwd_username() {
    Some(name) => return name
    None => ()
  }
  for key in ["USER", "LNAME", "USERNAME", "SUDO_USER", "C9_USER", "LOGNAME"] {
    match @env.get_env_var(key) {
      Some(value) if value.length() > 0 => return value
      _ => ()
    }
  }
  ""
}

///|
/// `getuid(2)` from the C library.
extern "C" fn pm3_uid() -> Int32 = "pm3_uid"

///|
/// Resolve `/etc/passwd` for the uid this process runs as.
fn passwd_username() -> String? {
  let uid = pm3_uid()
  if uid < 0 {
    return None
  }
  let text = @fs.read_file_to_string("/etc/passwd") catch { _ => return None }
  for line in text.split("\n") {
    let fields : Array[StringView] = []
    for field in line.split(":") {
      fields.push(field)
    }
    if fields.length() >= 3 {
      match parse_non_negative_int(fields[2]) {
        Some(id) if id == uid => return Some(fields[0].to_owned())
        _ => ()
      }
    }
  }
  None
}

///|
/// The signal `pm3 stop` sends before `kill_timeout` expires. PM2 v7's
/// daemon uses its `KILL_SIGNAL` constant — `PM2_KILL_SIGNAL` when set,
/// `SIGINT` otherwise — so pm3 starts from the same default while still
/// letting each app override it.
pub fn default_kill_signal() -> String {
  match @env.get_env_var("PM2_KILL_SIGNAL") {
    Some(value) if value.length() > 0 => value
    _ => "SIGINT"
  }
}

///|
/// The default grace period before escalating to `SIGKILL`, matching PM2's
/// `KILL_TIMEOUT`.
pub let default_kill_timeout_ms : Int32 = 1600

///|
/// Build a new application with conservative defaults.
pub fn App::new(name : String, script : String, args : Array[String]) -> App {
  let now = @env.now().reinterpret_as_int64()
  {
    pm_id: -1,
    name,
    app_namespace: "default",
    script,
    args,
    interpreter: "",
    interpreter_args: [],
    cwd: "",
    env: Map([]),
    out_log: default_log_path(name, "out"),
    err_log: default_log_path(name, "err"),
    merge_logs: false,
    log_date_format: "",
    autorestart: true,
    max_restarts: 16,
    restart_delay: 0,
    min_uptime: 1000,
    max_memory_restart: 0L,
    kill_timeout: default_kill_timeout_ms,
    kill_signal: default_kill_signal(),
    stop_exit_codes: [],
    cron_restart: "",
    status: status_stopped,
    version: "N/A",
    username: current_username(),
    desired_state: status_stopped,
    pid: 0,
    pid_start: 0L,
    group_id: 0,
    group_start: 0L,
    restarts: 0,
    unstable_restarts: 0,
    created_at: now,
    started_at: 0L,
    stopped_at: 0L,
    exit_code: 0,
    out_log_size: 0L,
    err_log_size: 0L,
    memory: 0L,
    cpu: 0.0,
    last_start_ms: 0L,
  }
}

///|
/// The argv pm3 will execute for this app: the interpreter (if any), its
/// arguments, then the script and the script's own arguments.
pub fn App::command_line(self : App) -> (String, Array[String]) {
  if self.interpreter.length() > 0 && self.interpreter != "none" {
    let argv : Array[String] = []
    argv.push_iter(self.interpreter_args.iter())
    argv.push(self.script)
    argv.push_iter(self.args.iter())
    (self.interpreter, argv)
  } else {
    (self.script, self.args.copy())
  }
}

///|
/// Human-readable one-line command, for `pm3 list` and `pm3 describe`.
pub fn App::command_display(self : App) -> String {
  let (cmd, argv) = self.command_line()
  let buf = StringBuilder()
  buf.write_string(cmd)
  for arg in argv {
    buf.write_char(' ')
    buf.write_string(arg)
  }
  buf.to_string()
}

///|
/// Whether the app currently has a live process.
pub fn App::is_online(self : App) -> Bool {
  self.status == status_online || self.status == status_launching
}

///|
/// The pid to show in `list` and `describe`: `0` unless the app is online.
///
/// A record loaded from `dump.json` keeps the last pid it ran with, because
/// `pm3 resurrect` needs it to clear an orphan left by a hard daemon death;
/// that pid must not be presented as if the process were still running.
pub fn App::display_pid(self : App) -> Int32 {
  if self.is_online() {
    self.pid
  } else {
    0
  }
}

///|
/// Whether a `pm3 stop` was requested.
pub fn App::wants_stop(self : App) -> Bool {
  self.desired_state == status_stopped
}

///|
/// Record that the process just started.
pub fn App::mark_started(self : App, pid : Int32) -> Unit {
  self.pid = pid
  // A stop that arrived while the spawn was in flight owns the outcome. Claiming
  // `online` here would report a process as running that the user already asked
  // to stop, and the stop path may have run before there was a pid to signal —
  // the supervisor signals what it found only after this returns (PM2 7.1.3
  // fixed the same race in #6178).
  if self.wants_stop() {
    self.status = status_stopping
  } else {
    self.status = status_online
  }
  self.started_at = @env.now().reinterpret_as_int64()
  self.last_start_ms = self.started_at
  self.exit_code = 0
}

///|
/// Record that the process exited with `code`. The resource samples are
/// dropped with it: PM2's monitor reports `0` for anything that is not
/// running, and the last sample of a dead process is not memory it holds.
pub fn App::mark_exited(self : App, code : Int32) -> Unit {
  self.pid = 0
  self.pid_start = 0L
  self.memory = 0L
  self.cpu = 0.0
  self.exit_code = code
  self.stopped_at = @env.now().reinterpret_as_int64()
  // A listed `stop_exit_codes` entry is an intentional exit, not a failure, and PM2
  // reports it that way: `HandleExit` folds a listed code into `stopping` alongside
  // "the user asked" and `autorestart = false`, and then sets `STOPPED_STATUS`
  // (`lib/God.js:447`). Measured before this, an app that exited with its own listed
  // code showed `status=errored` — the supervisor announcing a crash for the exit it
  // had just been told to accept, which is what alerts are built on.
  if self.wants_stop() || self.stop_exit_codes.contains(code) {
    self.status = status_stopped
  } else {
    self.status = status_errored
  }
}

///|
/// Whether the process should be restarted after exiting with `code`.
pub fn App::should_restart(self : App, code : Int32) -> Bool {
  if self.wants_stop() {
    return false
  }
  if !self.autorestart {
    return false
  }
  if self.stop_exit_codes.contains(code) {
    return false
  }
  // The budget is for *unstable* restarts, as in PM2: a run longer than
  // `min_uptime` resets `unstable_restarts`, so an app that restarts after a
  // stable run is never errored by the budget. Measured before this: a script
  // that slept 2s and exited, with `max_restarts: 2`, reached `errored` at t=6s
  // with `unstable_restarts: 0` — healthy by PM2's definition, stopped by ours,
  // because the test was on the *total* restart count.
  //
  // `max_restarts: 0` means *no* restarts, not unlimited: `0 < 0` is false, so
  // the first exit errors the app out. That is PM2's reading too —
  // `unstable_restarts >= max_restarts` holds at 0 — and the other reading was
  // measured into a hazard: an instantly-exiting script restarted 296 times and
  // wrote 952 log lines in two seconds, each restart writing `dump.json` twice.
  self.restart_budget_left()
}

///|
/// Whether the restart budget allows one more automatic restart.
///
/// Split out because the budget is spent on an *exit*, not on one trigger: a crash
/// and a `max_memory_restart` limit both end a run, and both have to pay. The memory
/// path had no such check at all — measured, `min_uptime = 10000`,
/// `max_restarts = 2` and a limit the app always crosses gave
///
///     status=online restarts=8 unstable=0
///
/// eight restarts, budget untouched, no limit in practice.
pub fn App::restart_budget_left(self : App) -> Bool {
  self.unstable_restarts < self.max_restarts
}

///|
/// Record one restart, tracking whether the previous run was "unstable".
pub fn App::record_restart(self : App) -> Unit {
  let now = @env.now().reinterpret_as_int64()
  let uptime = now - self.last_start_ms
  if self.last_start_ms > 0L && uptime < self.min_uptime.to_int64() {
    self.unstable_restarts = self.unstable_restarts + 1
  } else {
    self.unstable_restarts = 0
  }
  self.restarts = self.restarts + 1
}

///|
/// A compact JSON description of an app, used for IPC payloads and `--json`.
pub fn App::to_summary_json(self : App) -> Json {
  @json.to_json(self)
}
