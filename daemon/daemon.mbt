///|
/// The pm3 daemon: socket bootstrap, request dispatch and shutdown.

///|
/// Derive a default app name from a script path.
fn derive_app_name(script : String) -> String {
  let base = @pm3.path_basename(script)
  match base.rev_find(".") {
    Some(index) if index > 0 => base.exact_view(start=0, end=index).to_owned()
    _ => base
  }
}

///|
/// Boolean option with a default.
fn opt_bool(value : String, fallback : Bool) -> Bool {
  match @pm3.parse_bool_value(value) {
    Some(v) => v
    None => fallback
  }
}

///|
/// Apply the `opts` of a `start` request to an app record. Returns why an option could not be
/// applied, when one could not.
///
/// A numeric option that does not parse is a *refusal*, not a default. Measured before this,
/// `pm3 start a --max-memory-restart 100X` answered `started a (pm_id 0)` and recorded
/// `max_memory_restart: 0` — an app the user believed was capped and was not — while PM2 7.1.3
/// answers exit 1, `Verify "max_memory_restart" with regex failed`. The same for
/// `--max-restarts abc`: recorded 16, exit 0.
fn apply_start_opts(app : @pm3.App, opts : Map[String, String]) -> String? {
  let problems : Array[String] = []
  let whole_number = fn(key : String, value : String) -> Int32? {
    match @pm3.parse_non_negative_int(value) {
      Some(v) => Some(v)
      None => {
        problems.push(
          "\{key}: \{value} is not a whole number (0 or more, with no suffix)",
        )
        None
      }
    }
  }
  for key, value in opts {
    match key {
      "namespace" => app.app_namespace = value
      "interpreter" => app.interpreter = value
      "interpreter_args" => app.interpreter_args = @pm3.split_shell_words(value)
      "cwd" => app.cwd = value
      "out_log" => app.out_log = value
      "err_log" => app.err_log = value
      "merge_logs" => app.merge_logs = opt_bool(value, false)
      "log_date_format" => app.log_date_format = value
      "autorestart" => app.autorestart = opt_bool(value, true)
      "max_restarts" =>
        match whole_number("max_restarts", value) {
          Some(v) => app.max_restarts = v
          None => ()
        }
      "restart_delay" =>
        match whole_number("restart_delay", value) {
          Some(v) => app.restart_delay = v
          None => ()
        }
      "min_uptime" =>
        match whole_number("min_uptime", value) {
          Some(v) => app.min_uptime = v
          None => ()
        }
      "max_memory_restart" =>
        match @pm3.parse_size(value) {
          Some(v) => app.max_memory_restart = v
          None =>
            problems.push(
              "max_memory_restart: \{value} is not a size (100K, 100M, 1G, or a number of bytes)",
            )
        }
      "kill_timeout" =>
        match whole_number("kill_timeout", value) {
          Some(v) => app.kill_timeout = v
          None => ()
        }
      "kill_signal" => app.kill_signal = value
      "stop_exit_codes" => {
        let codes : Array[Int32] = []
        for part in value.split(",") {
          match @pm3.parse_non_negative_int(part) {
            Some(code) => codes.push(code)
            None =>
              problems.push(
                "stop_exit_codes: \{part} is not a whole number (a comma-separated list like 0,2)",
              )
          }
        }
        if codes.length() > 0 {
          app.stop_exit_codes = codes
        }
      }
      "cron_restart" =>
        match @pm3.cron_value_problem(value) {
          Some(problem) => return Some(problem)
          None => app.cron_restart = value
        }
      "env_json" => {
        let env : Map[String, String] = @json.from_json(@json.parse(value)) catch {
          _ => Map([])
        }
        // Merged, not replaced. `pm3 restart e --env A=9` used to answer `restarted 1 process(es)`
        // and leave the app with `A` only — measured, `B=2` from its `start` was gone, silently,
        // and a service that loses half its configuration restarts into a state nobody asked
        // for. The flag is documented as "set an environment variable"; PM2's nearest thing
        // (`pm2 restart --update-env`) merges for the same reason. A new app's map is empty, so
        // `pm3 start` is unchanged by this.
        for name, value in env {
          app.env.set(name, value)
        }
      }
      _ => ()
    }
  }
  if problems.length() > 0 {
    Some(problems[0])
  } else {
    None
  }
}

///|
/// Whether the request's options make sense, without touching a real record: they are applied to a
/// throwaway app, which is exactly what `apply_start_opts` does to the real one. `restart` uses
/// this before it stops anything, so a typo costs nothing — the same shape as the cron pattern
/// check next to it.
fn opts_problem(opts : Map[String, String]) -> String? {
  apply_start_opts(@pm3.App::new("", "", []), opts)
}

///|
/// The application arguments carried by a `start` request (everything after
/// the script).
fn process_args_of(request : @pm3.Request) -> Array[String] {
  let out : Array[String] = []
  for i in 1..<request.args.length() {
    out.push(request.args[i])
  }
  out
}

///|
/// Start (or restart) `managed` from `script` and `args`, overridden by the
/// request's options.
///
/// The candidate specification is resolved *before* the record is touched, so
/// a start that cannot work — a script that is not there, an interpreter that
/// is not on `PATH` — leaves the previous specification in place.
async fn start_existing(
  group : @async.TaskGroup[Unit],
  state : DaemonState,
  managed : Managed,
  script : String,
  args : Array[String],
  request : @pm3.Request,
) -> @pm3.Response {
  if managed.app.is_online() {
    return @pm3.Response::failure(
      "\{managed.app.name} is already online (pm_id \{managed.app.pm_id})",
    )
  }
  let candidate = @pm3.App::new(managed.app.name, script, args.copy())
  copy_launch_spec(candidate, managed.app)
  candidate.script = script
  candidate.args = args.copy()
  match apply_start_opts(candidate, request.opts) {
    Some(problem) => return @pm3.Response::failure(problem)
    None => ()
  }
  match resolve_start_spec(candidate) {
    Err(message) => return @pm3.Response::failure(message)
    Ok(_) => ()
  }
  copy_launch_spec(managed.app, candidate)
  // An explicit start is a fresh chance: clear the old restart budget.
  managed.app.restarts = 0
  managed.app.unstable_restarts = 0
  start_managed(group, state, managed)
  state.save()
  @pm3.Response::success(
    "started \{managed.app.name} (pm_id \{managed.app.pm_id})",
  )
}

///|
/// Handle `start`.
async fn handle_start(
  group : @async.TaskGroup[Unit],
  state : DaemonState,
  request : @pm3.Request,
) -> @pm3.Response {
  if request.args.length() == 0 {
    return @pm3.Response::failure("start: missing script")
  }
  let script = request.args[0]
  // `pm3 start all` puts every managed process back up, the way
  // `pm2 start all` does.
  if script == "all" && request.opts.get("name") is None {
    let apps = state.ordered()
    if apps.length() == 0 {
      return @pm3.Response::failure("no process found")
    }
    for managed in apps {
      managed.app.restarts = 0
      managed.app.unstable_restarts = 0
      restart_managed(group, state, managed)
    }
    state.save()
    return @pm3.Response::success("started \{apps.length()} process(es)")
  }
  // `pm3 start <name>` on a name pm3 already manages brings the saved
  // specification back, the way `pm2 start <name>` does: the argument is an
  // app, not a file. A path — or a name that is not in the process list —
  // starts something new.
  if !script.contains("/") && request.opts.get("name") is None {
    match state.find_by_name(script) {
      Some(managed) =>
        return start_existing(
          group,
          state,
          managed,
          managed.app.script,
          managed.app.args,
          request,
        )
      None => ()
    }
  }
  let name = match request.opts.get("name") {
    Some(n) if n.length() > 0 => n
    _ => derive_app_name(script)
  }
  // Checked before the lookup as well as before the launch: a name that cannot
  // be used must not match an existing record either. The name decides
  // `default_log_path`, so a `/` in it writes outside the state directory.
  match @pm3.app_name_problem(name) {
    Some(problem) =>
      return @pm3.Response::failure(
        "failed \{@pm3.display_name(name)}: \{problem}",
      )
    None => ()
  }
  match state.find_by_name(name) {
    Some(managed) =>
      start_existing(
        group,
        state,
        managed,
        script,
        process_args_of(request),
        request,
      )
    None => {
      let app = @pm3.App::new(name, script, process_args_of(request))
      match apply_start_opts(app, request.opts) {
        Some(problem) => return @pm3.Response::failure(problem)
        None => ()
      }
      match resolve_start_spec(app) {
        Err(message) => @pm3.Response::failure(message)
        Ok(_) => {
          // Reported on the daemon log and not in the answer. Measured, PM2 says nothing at all
          // about an `out_file` that another account owns or that the world can read, and the
          // first version of this put the line in `pm3 start`'s output — which turns into a nag
          // for someone who set a log path `0644` on purpose. The finding is worth recording and
          // not worth interrupting a start that worked; `pm3 doctor` reads the same modes.
          let warning = log_path_warnings(app)
          if warning.length() > 0 {
            daemon_log("App [\{name}] warning: \{warning}")
          }
          let managed = state.add(app)
          start_managed(group, state, managed)
          state.save()
          @pm3.Response::success("started \{name} (pm_id \{managed.app.pm_id})")
        }
      }
    }
  }
}

///|
/// What is wrong with an app's explicit log paths, if anything, as one line to append to
/// the `start` answer.
///
/// A managed log is created `0600` by the daemon, and a symlink on it is removed (`sink.mbt`).
/// An `--out-file`/`--err-file` is the user's own path, and pm3 cannot make the same promise
/// about it: measured, a file another user had already created `0666` in a world-writable
/// directory was appended to unchanged, so the app's `SECRET_TOKEN=…` banner landed in a file
/// every local user could read — with `pm3 start` saying nothing but `started b (pm_id 1)`.
/// The path stays the user's decision, so this says what it costs instead of taking it over.
fn log_path_warnings(app : @pm3.App) -> String {
  let paths : Array[String] = [app.out_log, app.err_log]
  let problems : Array[String] = []
  for path in paths {
    if path.length() == 0 || path.has_prefix(@pm3.pm3_log_dir()) {
      continue
    }
    // A symlink is not this function's to report: `report_log_symlink` inspects the same path
    // when the sink opens it, acts on it (removes one another account planted) and says so on
    // the same log. Reporting it here as well wrote the same finding twice.
    if is_symlink(path) {
      continue
    }
    match (file_uid(path), file_mode(path)) {
      (Some(uid), Some(mode)) =>
        if uid != effective_uid() {
          problems.push(
            "\{path} is owned by uid \{uid}, not by this daemon's user, so another account controls this app's output",
          )
        } else {
          let shared : Int32 = 0o077
          if (mode & shared) != 0 {
            problems.push(
              "\{path} is 0\{octal(mode)}, so this app's output is readable by other local users; chmod 600 it",
            )
          }
        }
      _ => ()
    }
  }
  if problems.length() == 0 {
    ""
  } else {
    "; warning: " + problems.join("; ")
  }
}

///|
/// Overwrite the launch specification of a live app record, keeping the
/// runtime fields (notably `pm_id`) that identify it.
fn copy_launch_spec(dst : @pm3.App, src : @pm3.App) -> Unit {
  dst.name = src.name
  dst.app_namespace = src.app_namespace
  dst.script = src.script
  dst.args = src.args
  dst.interpreter = src.interpreter
  dst.interpreter_args = src.interpreter_args
  dst.cwd = src.cwd
  dst.env = src.env
  dst.out_log = src.out_log
  dst.err_log = src.err_log
  dst.merge_logs = src.merge_logs
  dst.log_date_format = src.log_date_format
  dst.autorestart = src.autorestart
  dst.cron_restart = src.cron_restart
  dst.max_restarts = src.max_restarts
  dst.restart_delay = src.restart_delay
  dst.min_uptime = src.min_uptime
  dst.max_memory_restart = src.max_memory_restart
  dst.kill_timeout = src.kill_timeout
  dst.kill_signal = src.kill_signal
  dst.stop_exit_codes = src.stop_exit_codes
}

///|
/// Bring up one app described by a config file, reusing the record of an app
/// with the same name if there is one.
async fn launch_config_app(
  group : @async.TaskGroup[Unit],
  state : DaemonState,
  app : @pm3.App,
) -> String {
  // Rejected before anything is spawned or a log file is opened: the name
  // decides the log path, so a `/` in it writes outside the state directory.
  match @pm3.app_name_problem(app.name) {
    Some(problem) => return "failed \{@pm3.display_name(app.name)}: \{problem}"
    None => ()
  }
  match resolve_start_spec(app) {
    Err(message) => return "failed \{app.name}: \{message}"
    Ok(_) => ()
  }
  match state.find_by_name(app.name) {
    Some(managed) => {
      if managed.app.is_online() {
        return "\{app.name} is already online (pm_id \{managed.app.pm_id})"
      }
      copy_launch_spec(managed.app, app)
      // An explicit start is a fresh chance: clear the old restart budget.
      managed.app.restarts = 0
      managed.app.unstable_restarts = 0
      start_managed(group, state, managed)
      "restarted \{app.name} (pm_id \{managed.app.pm_id})"
    }
    None => {
      let managed = state.add(app)
      start_managed(group, state, managed)
      "started \{app.name} (pm_id \{managed.app.pm_id})"
    }
  }
}

///|
/// `pm3 start <config.toml>` — start every app the config file declares.
///
/// A name that is already online is left alone rather than restarted, so
/// re-running the command is not disruptive; anything else is started.
/// Failures do not abort the rest of the file.
async fn handle_start_apps(
  group : @async.TaskGroup[Unit],
  state : DaemonState,
  request : @pm3.Request,
) -> @pm3.Response {
  if request.args.length() == 0 {
    return @pm3.Response::failure("start: missing config file")
  }
  let parsed = @json.parse(request.args[0]) catch {
    _ => return @pm3.Response::failure("start: could not read the app list")
  }
  let apps = match @pm3.app_records_from_json(parsed) {
    Some(apps) => apps
    None => return @pm3.Response::failure("start: could not read the app list")
  }
  let lines : Array[String] = []
  let mut started = 0
  for app in apps {
    let message = launch_config_app(group, state, app)
    if message.has_prefix("started") || message.has_prefix("restarted") {
      started = started + 1
    }
    lines.push("  " + message)
  }
  state.save()
  let summary = "\{started} of \{apps.length()} app(s) from the config file"
  let body = summary + "\n" + lines.join("\n")
  // PM2 starts what it can and still exits non-zero when an app could not be
  // launched, so `pm3 start` in a CI script fails the same way.
  if started < apps.length() {
    @pm3.Response::failure(body)
  } else {
    @pm3.Response::success(body)
  }
}

///|
/// Resolve an optional name argument to a list of managed apps.
fn select_apps(
  state : DaemonState,
  request : @pm3.Request,
) -> (Array[Managed], Array[String]) {
  if request.args.length() == 0 {
    return (state.ordered(), [])
  }
  let apps : Array[Managed] = []
  let seen : Array[Int32] = []
  let missing : Array[String] = []
  for name in request.args {
    match app_target(state, name) {
      Some(managed) =>
        if !seen.contains(managed.app.pm_id) {
          seen.push(managed.app.pm_id)
          apps.push(managed)
        }
      None => missing.push(name)
    }
  }
  (apps, missing)
}

///|
/// `; could not restart …` for the apps whose specification could not be resolved, or nothing.
fn broken_targets_note(broken : Array[String]) -> String {
  if broken.length() == 0 {
    ""
  } else {
    "; could not restart " + broken.join(", ")
  }
}

///|
/// `: a, b` for the targets that matched nothing, and nothing at all when every one did.
fn missing_names_note(missing : Array[String]) -> String {
  if missing.length() == 0 {
    ""
  } else {
    ": " + missing.join(", ")
  }
}

///|
/// The app a `describe`/`flush` target names: a pm_id or a name. Unlike a lifecycle target there
/// is no namespace case — PM2's `describe` and `flush` take processes.
fn app_target(state : DaemonState, name : String) -> Managed? {
  // A name first, for the reason `lifecycle_targets` gives: an app *named* `1` is what
  // `pm2 describe 1` describes, not the app whose `pm_id` happens to be 1.
  match state.find_by_name(name) {
    Some(managed) => Some(managed)
    None =>
      match @pm3.parse_non_negative_int(name) {
        Some(id) => state.get(id)
        None => None
      }
  }
}

///|
/// Resolve the target of a lifecycle command (`stop`, `restart`, `delete`):
/// a name or a pm_id picks that process, `all` picks every process, a name
/// that is no process picks every process of that namespace —
/// `pm2 stop|restart|delete <namespace>` — and no name picks everything.
fn select_lifecycle_apps(
  state : DaemonState,
  request : @pm3.Request,
) -> (Array[Managed], Array[String]) {
  if request.args.length() == 0 {
    return (state.ordered(), [])
  }
  let apps : Array[Managed] = []
  let seen : Array[Int32] = []
  let missing : Array[String] = []
  for name in request.args {
    // `all` is a keyword, the way it is in `pm2 stop|restart|delete all`: it takes every
    // process, even one that happens to be called `all`.
    let targets = if name == "all" {
      state.ordered()
    } else {
      lifecycle_targets(state, name)
    }
    if targets.length() == 0 {
      missing.push(name)
      continue
    }
    // An argument list can name the same app twice (`pm3 restart a 0`); one restart is what
    // `pm2` does with it, so the second mention is not a second lifecycle command.
    for managed in targets {
      if !seen.contains(managed.app.pm_id) {
        seen.push(managed.app.pm_id)
        apps.push(managed)
      }
    }
  }
  (apps, missing)
}

///|
/// The apps one `stop|restart|delete` target selects: a pm_id, a name, or a namespace.
///
/// PM2's word for a miss is "Process or Namespace … not found", which is what the third case
/// is here. Measured, `pm2 stop a extra-junk` stops `a`, prints that error for `extra-junk`,
/// and exits 1 — the command is not all-or-nothing, and the exit code is the part a script
/// reads.
fn lifecycle_targets(state : DaemonState, name : String) -> Array[Managed] {
  // A name before an id. Measured: an app *named* `1` and an app with `pm_id` 1 both exist, and
  // `pm2 stop 1` 7.1.3 stops the one named `1` (pm_id 0) and leaves the other online. pm3 stopped
  // the id — a different app than the one asked for, with `stopped 1 process(es)` as the answer.
  // An id is positional (it changes as the list is edited); a name is what someone typed.
  match state.find_by_name(name) {
    Some(managed) => return [managed]
    None => ()
  }
  match @pm3.parse_non_negative_int(name) {
    Some(id) =>
      match state.get(id) {
        Some(managed) => return [managed]
        None => ()
      }
    None => ()
  }
  // Neither a name nor an id: a namespace takes every app in it.
  let out : Array[Managed] = []
  for managed in state.ordered() {
    if managed.app.app_namespace == name {
      out.push(managed)
    }
  }
  out
}

///|
/// What to append to a lifecycle answer when some of its targets did not exist. The work that
/// could be done was done — PM2's measured behaviour — so this is the honest half of the answer,
/// not a reason to refuse the rest.
fn missing_targets_note(missing : Array[String]) -> String {
  if missing.length() == 0 {
    ""
  } else {
    "; no such process or namespace: \{missing.join(", ")}"
  }
}

///|
/// What a lifecycle command says when it selected nothing. `all` — or no
/// target at all — always names something, so an empty result means the
/// table itself is empty (PM2's "no process found"); a named target that
/// does not exist gets the usual "no such process".
fn lifecycle_miss(request : @pm3.Request) -> String {
  if request.args.length() == 0 || request.args[0] == "all" {
    "no process found"
  } else {
    "no such process"
  }
}

///|
/// The rest of "no such process": a name that matched nothing may still be a name
/// someone read off the table.
///
/// `list` cuts a name at 38 characters plus `…`, which is PM2's `fitColumn`, so the
/// table is not always a place a full name can be read from — and a user who copies
/// what is on screen types a prefix. Measured, `pm3 stop` with the characters the
/// table shows for a 45-character app answered exactly
///
///     pm3: no such process
///
/// — true, and useless: the app was one character away from the name on screen, and
/// the only way to learn the rest was `pm3 list --json`. Nothing here changes what is
/// selected; it says where the rest of the name is. An exact match never reaches this,
/// so a real prefix (`worker` against `worker-extra`) still selects only itself.
fn miss_hint(state : DaemonState, request : @pm3.Request) -> String {
  if request.args.length() == 0 {
    return ""
  }
  let name = request.args[0]
  let matches : Array[String] = []
  for _, managed in state.ordered() {
    let full = managed.app.name
    if full.length() > name.length() && full.has_prefix(name) {
      matches.push(full)
    }
  }
  match matches.length() {
    0 => ""
    1 =>
      "; the table cuts names at 38 characters — the full one is '\{matches[0]}'"
    _ => "; it is a prefix of \{matches.length()} apps: \{matches.join(", ")}"
  }
}

///|
/// Dispatch one decoded request.
async fn dispatch(
  group : @async.TaskGroup[Unit],
  state : DaemonState,
  request : @pm3.Request,
) -> @pm3.Response {
  match request.cmd {
    "ping" =>
      // The pid travels with the answer so a client can tell *which* daemon
      // replied. Two daemons for one home share a port file, and without this
      // the only way to name the reachable one is to guess from `daemon.pid`.
      @pm3.Response::success_data(
        "pong",
        Json::number(pm3_getpid().to_double()),
      )
    "version" => @pm3.Response::success(@pm3.pm3_version)
    "list" => {
      let apps : Array[@pm3.App] = []
      for managed in state.ordered() {
        apps.push(managed.app)
      }
      @pm3.Response::success_data("", @json.to_json(apps))
    }
    "describe" => {
      // Every name is a target. Measured, `pm2 describe a b` describes `a` and silently drops
      // `b`, and `pm2 describe a ghost` exits 0 with nothing said about `ghost` — the same shape
      // `cmd_lifecycle` had. A read-only command that quietly answers a smaller question than the
      // one asked is the thing this audit keeps finding, so a name that matches nothing is a
      // failure here, and every name that does match is described.
      let (apps, missing) = select_apps(state, request)
      if apps.length() == 0 {
        @pm3.Response::failure(
          "no such process" +
          missing_names_note(missing) +
          miss_hint(state, request),
        )
      } else if missing.length() > 0 {
        @pm3.Response::failure("no such process: " + missing.join(", "))
      } else {
        let records : Array[@pm3.App] = []
        for managed in apps {
          records.push(managed.app)
        }
        @pm3.Response::success_data("", @json.to_json(records))
      }
    }
    "start" => handle_start(group, state, request)
    "start_apps" => handle_start_apps(group, state, request)
    "stop" => {
      let (apps, missing) = select_lifecycle_apps(state, request)
      if apps.length() == 0 {
        @pm3.Response::failure(
          lifecycle_miss(request) + miss_hint(state, request),
        )
      } else {
        // One lifecycle command per app at a time. Two clients restarting the same app is
        // not exotic — two operators, or a script and a person — and measured, two
        // concurrent `restart all` left the table saying `status=online` for every app
        // with **no process running**: the two stops and two starts interleaved, the
        // second `start_managed` replaced the first supervisor's task, and both children
        // were gone. PM2 7.1.3 measured the same way keeps 5/5 alive. The second command
        // waits here rather than being refused: PM2's answer to the race is a consistent
        // table, and a refusal would break a script that works there.
        lock_apps(apps)
        defer unlock_apps(apps)
        stop_all_managed(state, apps)
        state.save()
        // A target that did not exist is named and the exit code is a failure, the way
        // `pm2 stop a extra-junk` measured: `a` stops, `extra-junk` is reported, exit 1.
        match missing.length() {
          0 => @pm3.Response::success("stopped \{apps.length()} process(es)")
          _ =>
            @pm3.Response::failure(
              "stopped \{apps.length()} process(es)" +
              missing_targets_note(missing),
            )
        }
      }
    }
    "restart" => {
      let (apps, missing) = select_lifecycle_apps(state, request)
      // `pm2 restart a --cron-restart '*/5 * * * *'` changes the setting — measured, exit 0 and
      // `pm2_env.cron_restart` holds the new pattern; `--max-memory-restart` measured the same.
      // A pattern that cannot fire is refused *before* anything is stopped, so a typo costs
      // nothing, and the same options are applied to every target the way `restart all` needs.
      match request.opts.get("cron_restart") {
        Some(value) =>
          match @pm3.cron_value_problem(value) {
            Some(problem) => return @pm3.Response::failure(problem)
            None => ()
          }
        None => ()
      }
      // Options are checked before anything stops, for the same reason the pattern is: a typo in
      // `--max-memory-restart 100X` must cost nothing. Measured before this, it was applied to the
      // record as 0 and the restart went ahead.
      match opts_problem(request.opts) {
        Some(problem) => return @pm3.Response::failure(problem)
        None => ()
      }
      if apps.length() == 0 {
        @pm3.Response::failure(
          lifecycle_miss(request) + miss_hint(state, request),
        )
      } else {
        // A restart of something that cannot run is a restart that fails, so the specification
        // is resolved first and the apps that cannot start are named instead of being restarted
        // into `errored`. Measured, a script deleted under a running app answered
        // `restarted 1 process(es)` and left it `errored` after sixteen restarts; PM2 7.1.3
        // measured the same (exit 0, `errored`). Same reason as `resurrect`: a partial success
        // that reads as success is the failure this project keeps finding.
        let runnable : Array[Managed] = []
        let broken : Array[String] = []
        for managed in apps {
          match resolve_start_spec(managed.app) {
            Ok(_) => runnable.push(managed)
            Err(message) => broken.push("\{managed.app.name}: \{message}")
          }
        }
        if runnable.length() == 0 {
          return @pm3.Response::failure(
            "could not restart " + broken.join(", "),
          )
        }
        // One lifecycle command per app at a time. Two clients restarting the same app is
        // not exotic — two operators, or a script and a person — and measured, two
        // concurrent `restart all` left the table saying `status=online` for every app
        // with **no process running**: the two stops and two starts interleaved, the
        // second `start_managed` replaced the first supervisor's task, and both children
        // were gone. PM2 7.1.3 measured the same way keeps 5/5 alive. The second command
        // waits here rather than being refused: PM2's answer to the race is a consistent
        // table, and a refusal would break a script that works there.
        lock_apps(runnable)
        defer unlock_apps(runnable)
        if request.opts.length() > 0 {
          for managed in runnable {
            ignore(apply_start_opts(managed.app, request.opts))
          }
        }
        restart_all_managed(group, state, runnable)
        state.save()
        let done = "restarted \{runnable.length()} process(es)"
        if missing.length() > 0 || broken.length() > 0 {
          @pm3.Response::failure(
            done + missing_targets_note(missing) + broken_targets_note(broken),
          )
        } else {
          @pm3.Response::success(done)
        }
      }
    }
    "delete" => {
      let (apps, missing) = select_lifecycle_apps(state, request)
      if apps.length() == 0 {
        @pm3.Response::failure(
          lifecycle_miss(request) + miss_hint(state, request),
        )
      } else {
        // One lifecycle command per app at a time. Two clients restarting the same app is
        // not exotic — two operators, or a script and a person — and measured, two
        // concurrent `restart all` left the table saying `status=online` for every app
        // with **no process running**: the two stops and two starts interleaved, the
        // second `start_managed` replaced the first supervisor's task, and both children
        // were gone. PM2 7.1.3 measured the same way keeps 5/5 alive. The second command
        // waits here rather than being refused: PM2's answer to the race is a consistent
        // table, and a refusal would break a script that works there.
        lock_apps(apps)
        defer unlock_apps(apps)
        for managed in apps {
          delete_managed(state, managed)
        }
        match missing.length() {
          0 => @pm3.Response::success("deleted \{apps.length()} process(es)")
          _ =>
            @pm3.Response::failure(
              "deleted \{apps.length()} process(es)" +
              missing_targets_note(missing),
            )
        }
      }
    }
    "flush" =>
      if request.args.length() == 0 {
        for _, sink in state.sinks {
          sink.flush()
        }
        @pm3.Response::success("flushed all logs")
      } else {
        let (apps, missing) = select_apps(state, request)
        if apps.length() == 0 {
          @pm3.Response::failure("no such process: " + missing.join(", "))
        } else {
          for managed in apps {
            let app = managed.app
            match state.sinks.get(app.out_log) {
              Some(sink) => sink.flush()
              None => ()
            }
            if !app.merge_logs {
              match state.sinks.get(app.err_log) {
                Some(sink) => sink.flush()
                None => ()
              }
            }
          }
          match missing.length() {
            0 =>
              @pm3.Response::success("flushed \{apps.length()} process log(s)")
            _ =>
              @pm3.Response::failure(
                "flushed \{apps.length()} process log(s); no such process: " +
                missing.join(", "),
              )
          }
        }
      }
    "reloadLogs" => {
      for _, sink in state.sinks {
        // `pm2 reloadLogs` reopens application logs only; the daemon's own
        // log is rotated by the size policy instead.
        if !@pm3.is_daemon_log_path(sink.path) {
          sink.request_rotate()
        }
      }
      @pm3.Response::success("log rotation requested")
    }
    "save" => {
      state.save()
      @pm3.Response::success("saved process list to \{@pm3.pm3_dump_path()}")
    }
    "resurrect" => {
      let mut started = 0
      let failures : Array[String] = []
      for _, managed in state.ordered() {
        let app = managed.app
        if app.desired_state == @pm3.status_online && !app.is_online() {
          // A record written by an older pm3 may be missing what a start
          // fills in — the interpreter above all, without which the script
          // would be executed directly and fail without explanation.
          match resolve_start_spec(app) {
            Err(message) => {
              failures.push("\{app.name}: \{message}")
              continue
            }
            Ok(_) => ()
          }
          // Clear an orphan left behind by a hard daemon death so we do not
          // end up with two copies of the same service. The recorded pid is
          // only signalled while its `starttime` still matches: after a
          // reboot, or once the kernel recycled the number, it names a
          // stranger — PM2's stale `_tree_pids` SIGKILLed unrelated processes
          // for exactly this reason (7.0.0-7.0.4). A record that predates the
          // start time carries no identity, so it is left alone too.
          if app.pid > 0 {
            if pid_is(app.pid, app.pid_start) {
              ignore(kill_tree(app.pid, sig_term))
              @async.sleep(200)
              if pid_is(app.pid, app.pid_start) {
                ignore(kill_tree(app.pid, sig_kill))
              }
            } else {
              daemon_log(
                "not clearing pid \{app.pid} of \{app.name}: it is no longer the process pm3 started",
              )
            }
          }
          app.pid = 0
          app.pid_start = 0L
          start_managed(group, state, managed)
          // Counted only if the start was actually scheduled. The halt guard inside
          // `start_managed` leaves the record `stopped`, and measured, counting it anyway is
          // exactly how `resurrected 20 process(es)` came back with nineteen running.
          if managed.app.status == @pm3.status_launching {
            started = started + 1
          } else {
            failures.push(
              "\{app.name}: the daemon is shutting down, so it was not started",
            )
          }
        }
      }
      state.save()
      let message = "resurrected \{started} process(es)"
      if failures.length() == 0 {
        @pm3.Response::success(message)
      } else {
        // A failure, not a success with a footnote. Measured, an app whose interpreter or
        // script was gone left this command at **exit 0** while printing that it could not
        // start it, so `pm3 resurrect && …` went on as if the list were back. PM2 7.1.3
        // measured the same way is worse: exit 0, `Process … restored`, and the app listed
        // `online` with `pid N/A`. The count stays first, because what did start did start.
        @pm3.Response::failure(
          message + "; could not start " + failures.join(", "),
        )
      }
    }
    "get_logrotate" =>
      @pm3.Response::success_data("", @json.to_json(state.config))
    "set_logrotate" => {
      if request.args.length() < 2 {
        return @pm3.Response::failure("usage: set logrotate:<key> <value>")
      }
      // Writing the policy back would render it from what this daemon parsed — the defaults, when
      // the file did not parse — and the settings the user wrote would be replaced by them. That
      // is a destructive way to paper over a broken file, so it is refused instead.
      match state.config_error {
        Some(message) =>
          return @pm3.Response::failure(
            "refusing to rewrite \{state.config_source.path}: it does not parse (\{message}); fix or remove it first, then set the policy",
          )
        None => ()
      }
      match state.config.set_field(request.args[0], request.args[1]) {
        Ok(_) =>
          match @pm3.save_logrotate_config(state.config, state.config_source) {
            Ok(_) =>
              @pm3.Response::success("\{request.args[0]} = \{request.args[1]}")
            Err(message) => @pm3.Response::failure(message)
          }
        Err(message) => @pm3.Response::failure(message)
      }
    }
    "get_config" =>
      @pm3.Response::success_data(
        state.config_source.path,
        Json::string(
          @pm3.render_config(state.config, state.config_source.format),
        ),
      )
    "reset" => {
      for _, managed in state.ordered() {
        stop_managed(state, managed)
      }
      state.apps = Map([])
      state.next_id = 0
      state.save()
      @pm3.Response::success("reset: all processes removed")
    }
    "kill" => {
      state.running = false
      @pm3.Response::success("pm3 daemon shutting down")
    }
    _ => @pm3.Response::failure("unknown command '\{request.cmd}'")
  }
}

///|
/// Why an existing token file must not be adopted, if it must not be.
fn token_refusal(path : String) -> String? {
  match (file_mode(path), file_uid(path)) {
    (Some(mode), Some(uid)) =>
      if mode != token_mode() {
        Some(
          "the token file is 0\{octal(mode)}, not 0600, so another local user may know it",
        )
      } else if uid != effective_uid() {
        Some(
          "the token file is owned by uid \{uid}, not by this daemon\'s user (uid \{effective_uid()})",
        )
      } else {
        None
      }
    _ => Some("the token file\'s mode cannot be read")
  }
}

///|
/// The token for this state directory: the one already there, or a fresh one.
///
/// Adopted rather than replaced, because the token belongs to the directory and
/// not to one daemon process. Two daemons for a home used to each write their
/// own, so the moment `pm3 doctor --fix` killed the one whose token won the
/// race, the survivor answered no client — every command was refused by the
/// daemon that was left.

///|
/// The mode a token file has to have to be adopted: `0600`, and the mode `pm3 update` writes it
/// back with. One function because `doctor` asks the same question, and two literals drift.
pub fn token_mode() -> Int32 {
  let mode : Int32 = 0o600
  mode
}

///|
/// Permission bits as octal, for a log line: `0700`, `0777`, `0644`.
fn octal(mode : Int32) -> String {
  let buf = StringBuilder()
  let digits = "01234567"
  let mut shift = 9
  while shift >= 0 {
    let digit = (mode >> shift) & 7
    buf.write_string(digits.exact_view(start=digit, end=digit + 1).to_owned())
    shift = shift - 3
  }
  buf.to_string()
}

///|
/// The state directory no other local user can write to, because writing it is the authority to
/// replace the two files in it that matter — and *those* are where the refusals are.
///
/// Measured, `/tmp` style home (`0777`, owned by root) with pm3 run as `nobody`: the
/// `chmod 0700` failed with `EPERM` and the failure was swallowed by `catch { _ => () }`, so the
/// daemon served from a world-writable directory. A second user (`daemon`) then unlinked
/// `daemon.token`, wrote its own `0644` one, waited for the next start — and the next daemon
/// **adopted** it: `{"ok":true,"msg":"started evil (pm_id 1)"}`, a script running as `nobody`
/// with another user's bytes. A planted `dump.json` was the second way in: the process list is
/// executable content, and one copied in from another home started that user's script.
///
/// Refusing the directory was the first answer to this and it was too broad — a container volume
/// owned by another uid is a normal way to lose a service, and the directory is not what was
/// trusted. So this is a `warning:` line plus a `pm3 doctor` failure, while the token
/// (`token_refusal`) and the dump (`DaemonState::load`) are refused on their own terms, where
/// the content can actually be judged. Readable-but-not-writable is not mentioned at all: the
/// token file is `0600`, so a directory others can list does not leak it.

///|
/// Whether other local users can write `mode` — the test that separates a directory someone can
/// plant a file in from one they can only look at. Shared by the startup warning and `doctor` so
/// the two cannot drift.
pub fn others_can_write(mode : Int32) -> Bool {
  let write_bits : Int32 = 0o022
  (mode & write_bits) != 0
}

///|
fn state_dir_reason(home : String, mode : Int32) -> String? {
  if others_can_write(mode) {
    Some(
      "warning: the state directory \{home} is 0\{octal(mode)} and cannot be tightened to 0700, so another local user can replace files in it; the token and the dump are refused when they are not this user's, and `pm3 doctor` reports this directory",
    )
  } else {
    None
  }
}

///|
async fn state_dir_warning() -> String? {
  let home = @pm3.pm3_home()
  @fs.chmod(home, 0o700) catch {
    _ => ()
  }
  match file_mode(home) {
    None => None
    Some(mode) => state_dir_reason(home, mode)
  }
}

///|
/// The token for this state directory: the one already there, or a fresh one.
///
/// A token is adopted only when it is `0600` and owned by this daemon's user. Measured, a
/// token file another user left behind with mode `0644` was adopted like any other, because
/// the old check was "long enough to be one of ours" — and a token the whole machine can read
/// is a token the whole machine knows.
async fn load_or_create_token() -> Result[String, String] {
  let path = @pm3.pm3_token_path()
  let read : Result[String, String] = Ok(@fs.read_file(path).text()) catch {
    e => Err(e.to_string())
  }
  let existing = match read {
    Ok(text) => text.trim().to_owned()
    Err(message) =>
      if (@fs.exists(path) catch { _ => false }) {
        // It is there and this daemon cannot read it: a file belonging to another account is
        // the shape of the measured attack, and "cannot write it" is the wrong explanation.
        return Err(
          "the token file exists but cannot be read (\{message}), so it is not this daemon's",
        )
      } else {
        ""
      }
  }
  if existing.length() >= 32 {
    match token_refusal(path) {
      Some(reason) => return Err(reason)
      None => ()
    }
    return Ok(existing)
  }
  // First daemon for this home, or a token too short to be one of ours.
  match new_token() {
    None => Err("cannot read 32 bytes from /dev/urandom")
    Some(token) =>
      // The file decides who may drive this home, so it is created `0600` in
      // the same call that creates it — a write-then-chmod leaves a window
      // where another user can read it.
      try {
        @fs.write_file(
          @pm3.pm3_token_path(),
          token,
          create_mode=@fs.CreateOrTruncate,
          permission=0o600,
        )
        Ok(token)
      } catch {
        e => Err("cannot write it: \{e}")
      }
  }
}

///|
/// A fresh 32-byte secret, hex-encoded, from `/dev/urandom`.
///
/// `None` when the kernel has no `/dev/urandom`; the daemon then refuses to
/// start rather than accept commands it cannot authenticate.
async fn new_token() -> String? {
  let file = @fs.open("/dev/urandom", mode=@fs.ReadOnly) catch {
    _ => return None
  }
  defer file.close()
  let bytes = file.read_exactly(32) catch { _ => return None }
  Some(@pm3.hex_encode(bytes))
}

///|
/// How many connections may be served at once: 128.
///
/// The CLI opens one connection per command and closes it, so anything near
/// this is not a busy machine — it is a client that stopped reading, or one
/// that opened sockets to see what happens.
let max_connections : Int32 = 128

///|
/// The longest request line the daemon reads: 8 MiB.
///
/// A config file carrying thousands of apps is sent as one line, so the cap has
/// to be generous, but `read_until` had none at all — a local process that
/// opened the port and sent bytes without a newline grew the daemon's buffer
/// until the OOM killer took it, and with it every supervised app. Reading in
/// bounded chunks makes the limit a constant instead of the machine's memory.
let max_request_bytes : Int32 = 8 * 1024 * 1024

///|
/// A failure the client must not read as version skew.
///
/// `warn_if_daemon_is_stale` asks the daemon for its version and, when that
/// answer is a failure, used to conclude "out-of-date" — measured:
///
///     list exit=1 :  >>>> In-memory pm3 is out-of-date, do:
///
/// while the daemon was healthy and had merely refused for capacity. The prefix
/// is stamped here, in one function, so the client's test for it is a test of one
/// decision rather than of three spellings.
let refusal_prefix : String = "refused: "

///|
/// A refusal: the daemon is up and understood the request, and is declining to
/// act on it. This is not a version problem and the operator cannot fix it by
/// running `pm3 update`.
fn refusal(reason : String) -> @pm3.Response {
  @pm3.Response::failure(refusal_prefix + reason)
}

///|
/// How long a connection may take to name its request: five seconds.
///
/// Without a deadline the connection cap is a lockout, not a defence. Measured:
/// 128 connections that send nothing held every slot, after which `pm3 kill`
/// itself was refused — the daemon answering `refused: the daemon is serving 128
/// connections already` while continuing to supervise, with no way back except
/// `SIGKILL`. A slot is only worth holding if holding it costs something, so a
/// connection that has not named a request in five seconds gives it back, and the
/// operator's next command gets through instead of being refused forever.
///
/// Five seconds is not a guess about machine speed: the client writes its request
/// immediately after `connect`, so this bounds an idle socket and nothing else.
let request_line_timeout_ms : Int32 = 5000

///|
/// Read one newline-terminated request, or explain why it will not be read.
async fn read_request_line(conn : @socket.Tcp) -> Result[String, String] {
  // Bytes, decoded once at the separator — not one chunk at a time. Measured, a request whose
  // multi-byte character straddled the 4096-byte read boundary got **no answer at all**: the
  // daemon decoded a truncated UTF-8 sequence, and the client waited until its own timeout while
  // the daemon kept serving everyone else. A newline is one byte and cannot appear inside a
  // multi-byte sequence, so searching the raw bytes for it and decoding the finished line is the
  // shape that has no such boundary.
  let acc : Array[Byte] = []
  while acc.length() <= max_request_bytes {
    let chunk = match conn.read_some(max_len=4096) {
      Some(chunk) => chunk
      // A client that hangs up without a newline never named a request.
      None => return Err("malformed request")
    }
    if chunk.length() == 0 {
      return Err("malformed request")
    }
    let from = acc.length()
    acc.push_iter(chunk.iter())
    let mut newline = -1
    for i in from..<acc.length() {
      if acc[i] == b'\n' {
        newline = i
        break
      }
    }
    if newline >= 0 {
      // The separator is not part of the line.
      return Ok(@utf8.decode(Bytes::from_array(acc[0:newline])))
    }
  }
  Err("request too large: the limit is \{max_request_bytes} bytes")
}

///|
/// Read one request line and answer it.
async fn handle_connection(
  group : @async.TaskGroup[Unit],
  state : DaemonState,
  conn : @socket.Tcp,
) -> Unit {
  defer conn.close()
  // Given back when the connection actually ends, not when the task is created.
  defer {
    state.conns = state.conns - 1
  }
  let text = match
    @async.with_timeout_opt(request_line_timeout_ms, () => {
      read_request_line(conn)
    }) {
    Some(Ok(text)) => text
    Some(Err(message)) =>
      return conn.write(@pm3.encode_response(@pm3.Response::failure(message))) catch {
        _ => ()
      }
    None =>
      return conn.write(
        @pm3.encode_response(
          refusal(
            "no request within \{request_line_timeout_ms}ms; the connection slot is given back",
          ),
        ),
      ) catch {
        _ => ()
      }
  }
  let response = match @pm3.decode_request(text) {
    None => @pm3.Response::failure("malformed request")
    Some(request) =>
      // The token is checked before the command is looked at, so an
      // unauthenticated client learns nothing about what this daemon can do.
      if !@pm3.token_matches(state.token, request.token) {
        refusal(
          "the request carried no matching token; read \{@pm3.pm3_token_path()} or restart the daemon",
        )
      } else if !state.running && request.cmd == "kill" {
        // `kill` is the one command a shutting-down daemon can still answer truthfully: its
        // goal is "no daemon", and that is already the case. Measured, `pm3 kill` twice in a
        // row exited 0 then 1 — the second landed while the first was still tearing down and
        // read `refused: the daemon is shutting down; nothing was done`, which a script
        // wrapping it (`pm3 kill && pm3 start`) takes as failure. `pm2 kill` measured three
        // times in a row exits 0 every time.
        @pm3.Response::success("pm3 daemon shutting down")
      } else if !state.running {
        // `kill` flips `running` and the accept loop tears down within 200ms, but a client
        // that connected in that window is still served. Measured under the kill/restart
        // storm, that is how `resurrect` came back "resurrected 20 process(es)" with one app
        // never started: the dying daemon counted the work and `start_managed`'s halt guard
        // refused to do it. A daemon that is shutting down says so instead of answering.
        refusal(
          "the daemon is shutting down; nothing was done — run the command again, it will start a fresh daemon",
        )
      } else {
        // A failing request must answer with an error, not fail this task:
        // an uncaught raise here used to fail the daemon's whole task group.
        dispatch(group, state, request) catch {
          e => @pm3.Response::failure("internal error: \{e}")
        }
      }
  }
  // The client may hang up before reading the answer; that is its business,
  // not the daemon's.
  conn.write(@pm3.encode_response(response)) catch {
    _ => ()
  }
}

///|
/// Accept connections until the daemon stops.
async fn accept_loop(
  group : @async.TaskGroup[Unit],
  state : DaemonState,
  server : @socket.TcpServer,
) -> Unit {
  while state.running {
    let (conn, _) = server.accept()
    if state.conns >= max_connections {
      // Refused before a task, a descriptor or a buffer is spent on it. The
      // client that is real and merely unlucky reads a reason instead of
      // hanging until it times out.
      conn.write(
        @pm3.encode_response(
          refusal(
            "the daemon is serving \{max_connections} connections already",
          ),
        ),
      ) catch {
        _ => ()
      }
      conn.close()
      continue
    }
    // Counted here, not in the handler: a burst arrives faster than the
    // runtime schedules tasks, so a counter that only moves once a handler
    // starts let 200 connections through a cap of 128.
    state.conns = state.conns + 1
    // One bad connection must not fail the group and take the daemon down.
    group.spawn_bg(allow_failure=true, () => {
      handle_connection(group, state, conn)
    })
  }
}

///|
/// A freshly loaded process table describes what *was* running. Nothing can
/// reattach to a child's pipes, so every app starts out stopped; `pm3
/// resurrect` brings the ones that were desired online back, killing any
/// orphan that outlived a hard daemon death first.
fn normalize_loaded_state(state : DaemonState) -> Unit {
  for _, managed in state.ordered() {
    let app = managed.app
    // The pid is kept: it is what `resurrect` needs to clear an orphan left by
    // a hard daemon death, and it is only ever signalled together with the
    // `starttime` recorded next to it. `pm3 list` hides it while the process is
    // not running (`App::display_pid`).
    if app.is_online() {
      app.status = @pm3.status_stopped
    }
    // The resource samples describe a process that is not running any more;
    // PM2 strips the same daemon bookkeeping when it reloads a dump.
    app.memory = 0L
    app.cpu = 0.0
  }
}

///|
/// Run a daemon-wide worker loop. A failure — a full disk is the classic
/// one — must neither fail the daemon's task group (which would cancel
/// every other task in it) nor retire the worker for good, so report it and
/// restart the worker after a short pause.
async fn worker_loop(
  state : DaemonState,
  name : String,
  body : async () -> Unit,
) -> Unit {
  while state.running {
    body() catch {
      e => daemon_log("\{name} loop failed: \{e}")
    }
    if state.running {
      @async.sleep(1000)
    }
  }
}

///|
/// Entry point of the detached daemon.
pub async fn run_daemon() -> Unit {
  ignore(pm3_setsid())
  // `ps` shows the argv memory, so the daemon renames itself to PM2's
  // `God Daemon` title as its first act; the client that spawned it passes
  // the same string as an argument to guarantee the block is large enough.
  pm3_set_process_title(@utf8.encode(@pm3.daemon_process_title()))
  ensure_dirs()
  let exe = @fs.realpath("/proc/self/exe") catch { _ => "" }
  daemon_banner(exe)
  let (config, config_source, config_error) = @pm3.load_logrotate_config_checked()
  // A policy file that does not parse is not silently replaced by the defaults: measured, a broken
  // `config.toml` left the daemon rotating with `retain = 30`, and the next `pm3 set` overwrote
  // the file with those defaults — the settings the user meant were gone with nothing said.
  match config_error {
    Some(message) =>
      daemon_log(
        "ignoring \{config_source.path}: \{message}; using the default rotation policy, and `pm3 set logrotate:…` will refuse to overwrite it until it is fixed",
      )
    None => ()
  }
  // A file can still carry `compression_level`. It is not an unknown key (that would reset the
  // whole policy to defaults) and it is not a setting either, so it is named once here: the
  // value a user wrote is not in effect, and the encoder has no other level.
  if config.compression_level != 9 {
    daemon_log(
      "compression_level = \{config.compression_level} in \{config_source.path} is ignored: pm3 compresses at gzip's best (level 9), the same fixed level pm2-logrotate uses",
    )
  }
  let state = DaemonState::new(config, config_source)
  state.config_error = config_error
  // Looked for once, not per launch: a daemon that found `setsid` at boot and then
  // lost it would be deciding what a stop can reach from a fact that changed under
  // it. `pm3 doctor` reports the result, so the fallback is visible and not silent.
  state.setsid_path = match which("setsid") {
    Some(path) => path
    None => ""
  }
  // Adopt the orphans of apps: a process that loses its parent under this daemon is
  // reparented here instead of to pid 1. Measured, that is what makes an app's
  // forked worker come back as this process's child — and therefore what makes it
  // reapable. When pm3 is pid 1 in a container the kernel would do this anyway, and
  // then nobody else reaps; this is the same obligation taken whether or not pm3 is
  // pid 1, which is also what lets the suite measure it off pid 1.
  let subreaper = pm3_prctl_set_child_subreaper()
  daemon_log(
    if subreaper == 0 {
      "Orphan reaping     : subreaper, orphans are adopted and reaped by this daemon"
    } else {
      "Orphan reaping     : none (kernel refused PR_SET_CHILD_SUBREAPER); orphans go to pid 1 and are never reaped"
    },
  )
  daemon_log(
    if state.setsid_path.length() > 0 {
      "Process groups     : \{state.setsid_path} (a stop can reach a forked child)"
    } else {
      "Process groups     : none (no setsid; a stop cannot reach a forked child)"
    },
  )
  state.load()
  normalize_loaded_state(state)
  // A `.gz.tmp` here is a compression a hard-killed predecessor never finished:
  // its encoder is gone with the process, so the file is abandoned by
  // definition. Swept before any app starts, because "abandoned" is a claim
  // that is only true while nothing is compressing.
  sweep_compress_temps(state)
  // The daemon's own log rotates under the same policy as application logs —
  // `pm2-logrotate` rotates `pm2.log` the same way — while `reloadLogs` and
  // the cron trigger leave it alone, again matching `pm2-logrotate`.
  ignore(state.sink_for(@pm3.pm3_daemon_log_path(), redirect_stderr=true)) catch {
    _ => ()
  }
  @async.with_task_group(group => {
    let addr = @socket.Addr::parse("127.0.0.1:0") catch { _ => return }
    let server = @socket.TcpServer::TcpServer(addr, reuse_addr=true)
    state.port = server.addr.port()
    // The state directory is the credential: the token inside it is `0600`
    // and the directory is `0700`, so a local user who cannot read them cannot
    // drive this daemon, even though they can reach `127.0.0.1`.
    // A directory other users can write is a warning, not a refusal. What it buys them is the
    // ability to replace `daemon.token` or `dump.json`, and both of those are now refused on
    // their own terms — the token when it is adopted, the dump when it is loaded — so a home
    // this daemon cannot tighten (a container volume owned by another uid is the usual one)
    // still serves instead of locking its owner out. Measured, this is not a quiet hole: with
    // the file checks in place, a planted `0644` token and a planted `dump.json` are both
    // rejected, and `pm3 doctor` still reports the directory as a failure.
    match state_dir_warning() {
      Some(warning) => daemon_log(warning)
      None => ()
    }
    let token = match load_or_create_token() {
      Ok(token) => token
      Err(reason) => {
        daemon_log(
          "cannot establish \{@pm3.pm3_token_path()}: \{reason}; refusing to accept commands that cannot be authenticated",
        )
        return
      }
    }
    state.token = token
    // Atomic: `O_TRUNC` then write leaves an empty file between the two steps,
    // and an empty `daemon.port` reads as "no daemon" — a client that looks then
    // spawns a second one. See `write_file_atomic`.
    ignore(
      write_file_atomic(
        @pm3.pm3_port_path(),
        state.port.to_string(),
        permission=0o600,
      ),
    )
    ignore(
      write_file_atomic(
        @pm3.pm3_pid_path(),
        pm3_getpid().to_string(),
        permission=0o600,
      ),
    )
    // The daemon's own log is redirected stderr, so it is created by the
    // redirect rather than by `write_file_atomic`; it gets the same mode as
    // everything else in here (see the table at the top of `state.mbt`).
    @fs.chmod(@pm3.pm3_daemon_log_path(), 0o600) catch {
      _ => ()
    }
    group.spawn_bg(() => {
      worker_loop(state, "log rotation", () => run_logrotate_loop(state))
    })
    group.spawn_bg(() => {
      worker_loop(state, "log compression", () => run_compress_loop(state))
    })
    group.spawn_bg(() => {
      worker_loop(state, "process monitoring", () => {
        run_monitor_loop(group, state)
      })
    })
    group.spawn_bg(() => {
      worker_loop(state, "cron restart", () => {
        run_cron_restart_loop(group, state)
      })
    })
    group.spawn_bg(() => {
      worker_loop(state, "orphan reaping", () => run_reaper_loop(state))
    })
    group.spawn_bg(() => accept_loop(group, state, server))
    // The accept loop flips `running` when `pm3 kill` arrives.
    while state.running {
      @async.sleep(200)
    }
    halt_all_managed(state, state.ordered())
    state.save()
    server.close()
    @fs.remove(@pm3.pm3_port_path(), allow_missing=true)
    @fs.remove(@pm3.pm3_pid_path(), allow_missing=true)
    daemon_log("PM3 successfully stopped")
    group.return_immediately(())
  })
}
