///|
/// The pm3 command-line interface.

///|
/// `exit(3)`, so a command that failed can return a non-zero status the way
/// PM2 does.
pub extern "C" fn pm3_exit(status : Int32) -> Unit = "pm3_exit"

///|
/// Set by `print_error`: the command failed, so the process exits non-zero.
let command_failed : Ref[Bool] = Ref(false)

///|
/// Serializes writes to the standard streams while `pm3 logs` streams: one
/// follower task runs per log file, and the async runtime allows only a
/// single in-flight write per handle — two interleaved writes abort the
/// process.
let log_write_lock : @async.Mutex = @async.Mutex()

///|
async fn print_line(text : String) -> Unit {
  @stdio.stdout.write(text + "\n")
}

///|
/// Report a failure on standard error. Every call site means the command could
/// not do what it was asked to, so the exit status becomes non-zero.
async fn print_error(text : String) -> Unit {
  command_failed.val = true
  @stdio.stderr.write(text + "\n")
}

///|
/// A line on stderr that does not make the command a failure: the answer is real, and this is
/// something the person should know about it. `pm3 logs` uses it for a log file that is gone,
/// where PM2 prints nothing at all and exits 0.
async fn print_notice(text : String) -> Unit {
  @stdio.stderr.write(text + "\n")
}

///|
/// Whether the CLI should colour its output. Kept in one place so every view
/// agrees.
fn colors() -> Bool {
  @pm3.colors_enabled()
}

///|
/// PM2's colours for the process states: green while it runs, blue while it
/// is coming up, yellow while it is being restarted or has never run, red
/// when it is not running.
fn style_status(status : String) -> String {
  match status {
    "online" => @pm3.green_bold(status)
    "launching" => @pm3.blue_bold(status)
    "restarting" => @pm3.yellow_bold(status)
    "created" => @pm3.yellow_bold(status)
    _ => @pm3.red_bold(status)
  }
}

///|
/// A bordered table with a header row, in PM2's shape and colours.
fn render_table(headers : Array[String], rows : Array[Array[String]]) -> String {
  @pm3.render_box(Some(headers), rows, style=colors())
}

///|
/// Decode the app records a daemon response carries. A payload this build
/// cannot read means the daemon is not this build (or is broken), which must
/// be reported: an empty list is a legitimate answer, an unreadable one is
/// not.
async fn decode_apps(response : @pm3.Response) -> Array[@pm3.App]? {
  match @pm3.app_records_from_json(response.data) {
    Some(apps) => Some(apps)
    None => {
      print_error(
        "pm3: could not read the process list from the daemon; run `pm3 update` to restart it",
      )
      None
    }
  }
}

///|
/// Fetch the process list from the daemon. The error is already reported when
/// this returns `None`.
async fn fetch_apps() -> Array[@pm3.App]? {
  let response = call(@pm3.Request::new("list"))
  if !response.ok {
    print_error("pm3: \{response.msg}")
    return None
  }
  decode_apps(response)
}

///|
/// PM2 caps the name column at 40 characters of width — 38 of content — and
/// cuts a longer name with a single-character ellipsis (`fitColumn` in
/// `pm2-ls.js`).
fn fit_name_pm2(name : String) -> String {
  if name.length() <= 38 {
    return name
  }
  name.exact_view(start=0, end=37).to_owned() + "…"
}

///|
/// `pm3 list`
async fn cmd_list(args : Array[String]) -> Unit {
  if args.contains("--json") {
    // The raw payload is passed through, so it works even against a daemon
    // whose records this build cannot fully read.
    let response = call(@pm3.Request::new("list"))
    if !response.ok {
      print_error("pm3: \{response.msg}")
      return
    }
    print_line(response.data.stringify())
    return
  }
  let apps = match fetch_apps() {
    Some(apps) => apps
    None => return
  }
  if apps.length() == 0 {
    print_line("no processes managed by pm3")
    return
  }
  let now = @async.now()
  // PM2's columns, in PM2's order. `mode`, `user` and `watching` are fixed
  // for now: pm3 only forks, and tracks neither watch mode nor a per-app uid.
  let headers = [
    "id", "name", "namespace", "version", "mode", "pid", "uptime", "↺", "status",
    "cpu", "mem", "user", "watching",
  ]
  let rows : Array[Array[String]] = []
  // Totals are accumulated over the running processes only: a stopped one
  // holds no memory, and adding the last sample it was measured with would
  // report memory that is no longer there.
  let mut total_cpu = 0.0
  let mut total_mem = 0L
  let mut online = 0
  for app in apps {
    let status = if app.status == @pm3.status_errored {
      "errored(\{app.exit_code})"
    } else {
      app.status
    }
    // Like PM2, the uptime cell is a duration only while the process is
    // online; anything else shows `0`.
    let uptime = if app.status == @pm3.status_online && app.started_at > 0L {
      @pm3.format_uptime_pm2(now - app.started_at)
    } else {
      "0"
    }
    if app.is_online() {
      online = online + 1
      total_cpu = total_cpu + app.cpu
      total_mem = total_mem + app.memory
    }
    rows.push([
      @pm3.bold_cyan(app.pm_id.to_string()),
      fit_name_pm2(app.name),
      app.app_namespace,
      if app.version.length() > 0 {
        app.version
      } else {
        "N/A"
      },
      @pm3.bold_inverse("fork"),
      app.display_pid().to_string(),
      uptime,
      app.restarts.to_string(),
      style_status(status),
      @pm3.format_cpu_percent(app.cpu),
      @pm3.format_size_pm2(app.memory),
      @pm3.style_bold(
        if app.username.length() > 0 {
          app.username
        } else {
          "N/A"
        },
      ),
      @pm3.style_gray("disabled"),
    ])
  }
  print_line(render_table(headers, rows))
  // PM2 colours its footer (`host metrics | cpu: … | ram usage: …`) the same
  // way: a bold-cyan label, bold key names, and values that turn green,
  // bold-yellow and bold-red as they cross the warn/alert thresholds.
  print_line(
    @pm3.bold_cyan("\{online}/\{apps.length()} online") +
    "   " +
    @pm3.style_bold("total cpu") +
    " " +
    @pm3.colorized_metric(
      total_cpu,
      40.0,
      70.0,
      @pm3.format_cpu_percent(total_cpu),
    ) +
    "   " +
    @pm3.style_bold("total mem") +
    " " +
    @pm3.format_size_pm2(total_mem),
  )
}

///|
/// `pm3 describe <name>`
async fn cmd_describe(args : Array[String]) -> Unit {
  if args.length() == 0 {
    print_error("pm3 describe: missing process name")
    return
  }
  // Every name is sent. Measured, this sent only the first, so `pm3 describe a b` described `a`
  // and `pm3 describe a ghost` exited 0 with nothing said about `ghost`.
  let request = @pm3.Request::with_args("describe", args)
  let response = call(request)
  if !response.ok {
    print_error("pm3: \{response.msg}")
    return
  }
  let apps = match decode_apps(response) {
    Some(apps) => apps
    None => return
  }
  for app in apps {
    let now = @async.now()
    let lines : Array[(String, String)] = [
      ("pm_id", app.pm_id.to_string()),
      ("name", app.name),
      ("status", style_status(app.status)),
      ("pid", app.display_pid().to_string()),
      ("command", app.command_display()),
      (
        "interpreter",
        if app.interpreter.length() == 0 {
          "<direct>"
        } else {
          app.interpreter
        },
      ),
      (
        "interpreter args",
        if app.interpreter_args.length() == 0 {
          "<none>"
        } else {
          app.interpreter_args.join(" ")
        },
      ),
      ("cwd", if app.cwd.length() == 0 { "<inherited>" } else { app.cwd }),
      ("out log", app.out_log),
      (
        "err log",
        if app.merge_logs {
          "<merged into out log>"
        } else {
          app.err_log
        },
      ),
      ("autorestart", app.autorestart.to_string()),
      (
        "cron restart",
        if app.cron_restart.length() == 0 {
          "<none>"
        } else {
          app.cron_restart
        },
      ),
      ("restarts", app.restarts.to_string()),
      ("unstable restarts", app.unstable_restarts.to_string()),
      ("max restarts", app.max_restarts.to_string()),
      ("restart delay", "\{app.restart_delay}ms"),
      ("min uptime", "\{app.min_uptime}ms"),
      ("kill timeout", "\{app.kill_timeout}ms"),
      ("kill signal", app.kill_signal),
      (
        "max memory restart",
        if app.max_memory_restart > 0L {
          @pm3.format_size_pm2(app.max_memory_restart)
        } else {
          "<disabled>"
        },
      ),
      ("memory", @pm3.format_size_pm2(app.memory)),
      ("cpu", @pm3.format_cpu_percent(app.cpu)),
      ("exit code", app.exit_code.to_string()),
      ("created at", app.created_at.to_string()),
      (
        "uptime",
        if app.is_online() {
          @pm3.format_duration(now - app.started_at)
        } else {
          "-"
        },
      ),
    ]
    let rows : Array[Array[String]] = []
    for entry in lines {
      let (key, value) = entry
      rows.push([key, value])
    }
    print_line("")
    print_line(
      @pm3.bold_inverse(
        " Describing process with id \{app.pm_id} - name \{app.name} ",
      ),
    )
    @stdio.stdout.write(@pm3.render_box(None, rows, style=colors()))
  }
}

///|
/// Parse `pm3 start` arguments into a request.
fn parse_start(args : Array[String]) -> Result[@pm3.Request, String] {
  let request = @pm3.Request::new("start")
  let mut script = ""
  let process_args : Array[String] = []
  let env : Map[String, String] = Map([])
  let mut after_separator = false
  let mut time_flag = false
  let mut date_format = ""
  let mut i = 0
  while i < args.length() {
    let arg = args[i]
    if after_separator {
      process_args.push(arg)
      i = i + 1
      continue
    }
    if arg == "--" {
      after_separator = true
      i = i + 1
      continue
    }
    let needs_value = [
      "--name", "-n", "--namespace", "--interpreter", "-i", "--interpreter-args",
      "--node-args", "--cwd", "--out-file", "--err-file", "--log-date-format", "--max-restarts",
      "--restart-delay", "--min-uptime", "--max-memory-restart", "--kill-timeout",
      "--cron-restart", "--kill-signal", "--stop-exit-codes", "--env", "-e",
    ]
    if needs_value.contains(arg) {
      if i + 1 >= args.length() {
        return Err("option \{arg} requires a value")
      }
      let value = args[i + 1]
      match arg {
        "--name" | "-n" => request.opts.set("name", value)
        "--namespace" => request.opts.set("namespace", value)
        "--interpreter" | "-i" => request.opts.set("interpreter", value)
        "--interpreter-args" | "--node-args" =>
          request.opts.set("interpreter_args", value)
        "--cwd" => request.opts.set("cwd", value)
        "--out-file" => request.opts.set("out_log", value)
        "--err-file" => request.opts.set("err_log", value)
        "--log-date-format" => date_format = value
        "--max-restarts" => request.opts.set("max_restarts", value)
        "--restart-delay" => request.opts.set("restart_delay", value)
        "--min-uptime" => request.opts.set("min_uptime", value)
        "--max-memory-restart" => request.opts.set("max_memory_restart", value)
        "--kill-timeout" => request.opts.set("kill_timeout", value)
        "--cron-restart" => request.opts.set("cron_restart", value)
        "--kill-signal" => request.opts.set("kill_signal", value)
        "--stop-exit-codes" => request.opts.set("stop_exit_codes", value)
        "--env" | "-e" =>
          match value.split_once("=") {
            Some((key, val)) => env.set(key.trim().to_owned(), val.to_owned())
            None => return Err("--env expects KEY=VALUE")
          }
        _ => ()
      }
      i = i + 2
      continue
    }
    if arg == "--merge-logs" {
      request.opts.set("merge_logs", "true")
      i = i + 1
      continue
    }
    if arg == "--no-autorestart" {
      request.opts.set("autorestart", "false")
      i = i + 1
      continue
    }
    if arg == "--time" {
      time_flag = true
      i = i + 1
      continue
    }
    if arg.has_prefix("-") {
      // Before the script, an unrecognized option is a mistake. After it, it
      // belongs to the program: `pm3 start sh -c '...'` has to work.
      if script.length() == 0 {
        return Err("unknown option \{arg}")
      }
      process_args.push(arg)
      i = i + 1
      continue
    }
    if script.length() == 0 {
      script = arg
    } else {
      process_args.push(arg)
    }
    i = i + 1
  }
  if script.length() == 0 {
    return Err(
      "start: missing script — pass a program to run, or a pm3.toml / pm3.json describing the apps",
    )
  }
  // PM2's `--time` writes the default `YYYY-MM-DDTHH:mm:ss` prefix; an
  // explicit `--log-date-format` wins over it. The daemon then stamps every
  // line of the app's out/err log with that format.
  if date_format.length() > 0 {
    request.opts.set("log_date_format", date_format)
  } else if time_flag {
    request.opts.set("log_date_format", "YYYY-MM-DDTHH:mm:ss")
  }
  if env.length() > 0 {
    request.opts.set("env_json", @json.to_json(env).stringify())
  }
  request.args.push(script)
  for value in process_args {
    request.args.push(value)
  }
  Ok(request)
}

///|
/// The config file `pm3 start` should read instead of a single script, if any.
///
/// An explicit `--config <file>` wins; otherwise a bare `pm3 start` falls back
/// to the first config file pm3 can find. A positional argument only counts as
/// a config file when it is named `.toml` or `.json` and actually exists, so
/// `pm3 start ./server.json` still runs a program.
///
/// There is deliberately no `-c` shorthand: `pm3 start sh -c '...'` is a
/// perfectly ordinary command line and must keep working.
fn start_config_path(args : Array[String]) -> Result[String?, String] {
  let mut index = 0
  while index < args.length() {
    if args[index] == "--config" {
      if index + 1 >= args.length() {
        return Err("option --config requires a value")
      }
      return Ok(Some(args[index + 1]))
    }
    index = index + 1
  }
  if args.length() == 0 {
    return Ok(@pm3.find_app_config())
  }
  if @pm3.is_app_config_file(args[0]) {
    return Ok(Some(args[0]))
  }
  Ok(None)
}

///|
/// `pm3 start --config <file>` — start every app the file declares.
async fn cmd_start_config(path : String) -> Unit {
  let apps = match @pm3.load_apps_from_file(path) {
    Ok(apps) => apps
    Err(message) => {
      print_error("pm3: \{path}: \{message}")
      return
    }
  }
  let request = @pm3.Request::new(@pm3.cmd_start_apps)
  request.args.push(@json.to_json(apps).stringify())
  let response = call(request)
  if response.ok {
    print_line(response.msg)
    // `pm2 start <config>` shows the list once every app came up; a config
    // with a failing app reports that and nothing else.
    cmd_list([])
  } else {
    print_error("pm3: \{response.msg}")
  }
}

///|
/// Resolve a `pm3 start <script>` request against the directory the command
/// was run in, so the record the daemon saves does not depend on where the
/// daemon happens to live (see `resolve_start_path`).
fn resolve_start_request(request : @pm3.Request) -> Unit {
  if request.args.length() == 0 {
    return
  }
  let base = match @env.current_dir() {
    Some(dir) => dir
    None => return
  }
  let (script, cwd) = @pm3.resolve_start_path(
    request.args[0],
    request.opts.get("cwd"),
    base,
  )
  request.args[0] = script
  match cwd {
    Some(dir) => request.opts.set("cwd", dir)
    None => ()
  }
}

///|
/// `pm3 start ...`
async fn cmd_start(args : Array[String]) -> Unit {
  match start_config_path(args) {
    Err(message) => {
      print_error("pm3: \{message}")
      return
    }
    Ok(Some(path)) => return cmd_start_config(path)
    Ok(None) => ()
  }
  let request = match parse_start(args) {
    Ok(request) => request
    Err(message) => {
      print_error("pm3: \{message}")
      return
    }
  }
  resolve_start_request(request)
  let response = call(request)
  if response.ok {
    print_line(response.msg)
    // PM2 prints the list of everything it manages once an app is up.
    cmd_list([])
  } else {
    print_error("pm3: \{response.msg}")
  }
}

///|
/// `pm3 stop|restart|delete [name]`

///|
/// The `opts` key an option sets, and whether it takes a value, for the commands that accept
/// `start`'s options — `restart` is the one. Measured on PM2 7.1.3: `pm2 restart a
/// --cron-restart '*/5 * * * *'` exits 0 and changes `pm2_env.cron_restart`, and
/// `--max-memory-restart 100M` changes the limit the same way.
fn restart_option_of(flag : String) -> (String, Bool)? {
  match flag {
    "--namespace" => Some(("namespace", true))
    "--interpreter" | "-i" => Some(("interpreter", true))
    "--interpreter-args" | "--node-args" => Some(("interpreter_args", true))
    "--cwd" => Some(("cwd", true))
    "--out-file" => Some(("out_log", true))
    "--err-file" => Some(("err_log", true))
    "--log-date-format" => Some(("log_date_format", true))
    "--max-restarts" => Some(("max_restarts", true))
    "--restart-delay" => Some(("restart_delay", true))
    "--min-uptime" => Some(("min_uptime", true))
    "--max-memory-restart" => Some(("max_memory_restart", true))
    "--kill-timeout" => Some(("kill_timeout", true))
    "--kill-signal" => Some(("kill_signal", true))
    "--stop-exit-codes" => Some(("stop_exit_codes", true))
    "--cron-restart" => Some(("cron_restart", true))
    "--env" | "-e" => Some(("env", true))
    "--merge-logs" => Some(("merge_logs", false))
    "--no-autorestart" => Some(("autorestart", false))
    _ => None
  }
}

///|
async fn cmd_lifecycle(command : String, args : Array[String]) -> Unit {
  let names : Array[String] = []
  let opts : Map[String, String] = Map([])
  let env : Map[String, String] = Map([])
  let mut after_separator = false
  let mut i = 0
  while i < args.length() {
    let arg = args[i]
    if after_separator {
      names.push(arg)
      i = i + 1
      continue
    }
    if arg == "--" {
      after_separator = true
      i = i + 1
      continue
    }
    let option = if command == "restart" {
      restart_option_of(arg)
    } else {
      None
    }
    match option {
      Some((key, takes_value)) =>
        if takes_value {
          if i + 1 >= args.length() {
            print_error("pm3: option \{arg} requires a value")
            return
          }
          let value = args[i + 1]
          if key == "env" {
            match value.split_once("=") {
              Some((name, val)) =>
                env.set(name.trim().to_owned(), val.to_owned())
              None => {
                print_error("pm3: --env expects KEY=VALUE")
                return
              }
            }
          } else {
            opts.set(key, value)
          }
          i = i + 2
        } else {
          opts.set(key, if key == "autorestart" { "false" } else { "true" })
          i = i + 1
        }
      None =>
        // Measured, `pm2 stop a --bogus-option` prints `error: unknown option '--bogus-option'`
        // and exits 1. This used to drop everything after the first argument on the floor and
        // report success, so `pm3 restart a --cron-restart '…'` looked like it had worked and
        // the typo in `--bogus-option` was invisible.
        if arg.has_prefix("-") {
          print_error("pm3: error: unknown option '\{arg}'")
          return
        } else {
          names.push(arg)
          i = i + 1
        }
    }
  }
  if env.length() > 0 {
    opts.set("env_json", @json.to_json(env).stringify())
  }
  let request = if names.length() > 0 {
    @pm3.Request::with_args(command, names)
  } else {
    @pm3.Request::new(command)
  }
  for key, value in opts {
    request.opts.set(key, value)
  }
  let response = call(request)
  if response.ok {
    print_line(response.msg)
    // PM2 ends these with the process list, so the state the action left
    // behind is right there.
    cmd_list([])
  } else {
    print_error("pm3: \{response.msg}")
  }
}

///|
/// What a log file's lines are: program output, program error output, or the
/// daemon's own log.
priv enum LogKind {
  Out
  Err
  Daemon
}

///|
/// Whether a log file carries the program's error output, which PM2 colours
/// red.
fn is_error_log(kind : LogKind) -> Bool {
  match kind {
    Err => true
    _ => false
  }
}

///|
/// One file `pm3 logs` reads, with the prefix its lines carry.
priv struct LogFile {
  path : String
  /// The `pm_id|name` label PM2 puts on every line; `PM3` for the daemon.
  label : String
  kind : LogKind
  /// Modification time, used to order the files the way PM2 orders them.
  mtime : Int64
}

///|
/// Modification time as a single number, or 0 when the file cannot be read.
async fn log_mtime(path : String) -> Int64 {
  let (seconds, nanos) = @fs.mtime(path) catch { _ => return 0L }
  seconds * 1_000_000_000L + nanos.to_int64()
}

///|
/// The label PM2 prints in front of a process's log lines.
fn log_label(app : @pm3.App) -> String {
  "\{app.pm_id}|\{app.name}"
}

///|
/// Pad (or cut) a label to `width` so log lines stay aligned, like PM2's
/// `pad()`.
fn pad_label(label : String, width : Int32) -> String {
  if label.length() >= width {
    label.exact_view(start=0, end=width).to_owned()
  } else {
    @pm3.pad_right(label, width, ' ')
  }
}

///|
/// The coloured `id|name | ` prefix a log line carries.
fn log_prefix(kind : LogKind, label : String, width : Int32) -> String {
  let text = pad_label(label, width) + " | "
  match kind {
    Out => @pm3.style_green(text)
    Err => @pm3.style_red(text)
    Daemon => @pm3.style_blue(text)
  }
}

///|
/// Whether the list already holds a file with this path — PM2 never prints
/// the same log file twice, even when two apps share it.
fn collects_path(files : Array[LogFile], path : String) -> Bool {
  for file in files {
    if file.path == path {
      return true
    }
  }
  false
}

///|
/// Order log files by modification time, oldest first — the order PM2 tails
/// them in. The list is tiny, so a hand-rolled insertion sort is enough.
fn sort_log_files(files : Array[LogFile]) -> Unit {
  let mut i = 1
  while i < files.length() {
    let current = files[i]
    let mut j = i
    while j > 0 && files[j - 1].mtime > current.mtime {
      files[j] = files[j - 1]
      j = j - 1
    }
    files[j] = current
    i = i + 1
  }
}

///|
/// The files `pm3 logs` reads, in the order PM2 shows them: the daemon's own
/// log first (only when everything is being shown, and nothing narrowed the
/// view), then every app log by modification time.
async fn collect_log_files(
  apps : Array[@pm3.App],
  has_target : Bool,
  use_out : Bool,
  use_err : Bool,
  raw : Bool,
) -> Array[LogFile] {
  let files : Array[LogFile] = []
  if !has_target && !use_out && !use_err && !raw {
    let path = @pm3.pm3_daemon_log_path()
    let exists = @fs.exists(path) catch { _ => false }
    if exists {
      files.push({ path, label: "PM3", kind: Daemon, mtime: log_mtime(path), })
    }
  }
  let app_files : Array[LogFile] = []
  for app in apps {
    if !use_err {
      app_files.push({
        path: app.out_log,
        label: log_label(app),
        kind: Out,
        mtime: log_mtime(app.out_log),
      })
    }
    if !use_out && !app.merge_logs {
      app_files.push({
        path: app.err_log,
        label: log_label(app),
        kind: Err,
        mtime: log_mtime(app.err_log),
      })
    }
  }
  sort_log_files(app_files)
  for file in app_files {
    if file.path.length() == 0 || file.path.to_lower() == "/dev/null" {
      continue
    }
    if !collects_path(files, file.path) {
      files.push(file)
    }
  }
  files
}

///|
/// The lines of `bytes`, split at `\n`: the empty segment a trailing newline
/// leaves is dropped, and a last line without a newline is kept. The views
/// point into `bytes`, so no copy is made.
fn byte_lines(bytes : Bytes) -> Array[BytesView] {
  let out : Array[BytesView] = []
  let length = bytes.length()
  let mut start = 0
  let mut i = 0
  while i < length {
    if bytes.unsafe_get(i) == b'\n' {
      out.push(bytes[start:i])
      start = i + 1
    }
    i = i + 1
  }
  if start < length {
    out.push(bytes[start:length])
  }
  out
}

///|
/// Print the last `lines` lines of one log file, each under its `id|name`
/// prefix, the way `pm2 logs --nostream` does.
///
/// Lines are written as the bytes they were, so a log that is not valid UTF-8
/// still shows what the program wrote.
async fn tail_log_file(file : LogFile, lines : Int32, raw : Bool) -> Unit {
  let exists = @fs.exists(file.path) catch { _ => false }
  if !exists {
    return
  }
  let data = @fs.read_file(file.path) catch { _ => return }
  let all = byte_lines(data.binary())
  print_line(@pm3.style_gray(file.path + " last \{lines} lines:"))
  let start = if all.length() > lines { all.length() - lines } else { 0 }
  let mut printed = 0
  for i in start..<all.length() {
    write_log_line(file, all[i], 10, raw, None)
    printed = printed + 1
  }
  if printed > 0 {
    print_line("")
  }
}

///|
/// Write one log line: the bytes as they are under `--raw` (stderr goes to
/// the error stream there, like PM2), or the coloured prefix plus the bytes.
///
/// `timestamp` is PM2's `--timestamp [format]`, which only decorates the
/// *streamed* lines — the tail never carries it — and never `--raw` output.
async fn write_log_line(
  file : LogFile,
  line : BytesView,
  width : Int32,
  raw : Bool,
  timestamp : String?,
) -> Unit {
  log_write_lock.acquire()
  defer log_write_lock.release()
  if raw {
    if is_error_log(file.kind) {
      @stdio.stderr.write(line)
      @stdio.stderr.write("\n")
    } else {
      @stdio.stdout.write(line)
      @stdio.stdout.write("\n")
    }
  } else {
    match timestamp {
      Some(fmt) => {
        // `process.stdout.write(chalk.dim(chalk.gray(dayjs().format(fmt) + ' ')))`
        let now = @async.now() / 1000L
        @stdio.stdout.write(
          @pm3.style_dim(
            @pm3.style_gray(
              @pm3.format_timestamp(now, @daemon.pm3_local_offset(now), fmt) +
              " ",
            ),
          ),
        )
      }
      None => ()
    }
    @stdio.stdout.write(log_prefix(file.kind, file.label, width))
    @stdio.stdout.write(line)
    @stdio.stdout.write("\n")
  }
}

///|
/// Print every line of `bytes` (which ends with a newline) that has content.
/// Empty lines are skipped, the way `pm2 logs` streams them.
async fn stream_lines(
  file : LogFile,
  bytes : Bytes,
  width : Int32,
  raw : Bool,
  timestamp : String?,
) -> Unit {
  let length = bytes.length()
  let mut start = 0
  let mut i = 0
  while i < length {
    if bytes.unsafe_get(i) == b'\n' {
      if i > start {
        write_log_line(file, bytes[start:i], width, raw, timestamp)
      }
      start = i + 1
    }
    i = i + 1
  }
}

///|
/// Index of the last `\n` in `bytes`, when there is one.
fn last_newline(bytes : Bytes) -> Int32? {
  let mut index : Int32? = None
  for i in 0..<bytes.length() {
    if bytes[i] == b'\n' {
      index = Some(i)
    }
  }
  index
}

///|
/// Follow one log file, printing every line appended after this call under
/// the same prefix the tail used. Lines are assembled from whole reads, so a
/// line split across two read chunks is printed once.
///
/// The follower holds one open handle across passes: on POSIX a handle keeps
/// referring to the *inode*, so after a rotation it can still read the tail
/// the writer put into the renamed file before switching to the fresh one.
/// Reopening the path each pass would skip those lines — the new file starts
/// near empty — so the handle is what makes following gapless across
/// rotations. A truncation (`pm3 flush`) cannot be recovered that way; the
/// follower resumes from the top of the emptied file.
async fn follow_log_file(
  file : LogFile,
  width : Int32,
  raw : Bool,
  timestamp : String?,
) -> Unit {
  // Bytes up to here were printed by the preceding tail; later opens follow a
  // fresh file from the top.
  let mut offset = @fs.file_size(file.path) catch { _ => 0L }
  let mut skip_existing = true
  let mut handle : @fs.File? = None
  let mut rest : Bytes = b""
  while true {
    @async.sleep(400)
    let h = match handle {
      Some(h) => h
      None => {
        let opened = @fs.open(
          file.path,
          mode=@fs.ReadOnly,
          create_mode=@fs.OpenExisting,
        ) catch {
          _ => continue
        }
        // A reopen means the old file was rotated or truncated: read the new
        // file from its start.
        if !skip_existing {
          offset = 0L
        }
        skip_existing = false
        handle = Some(opened)
        opened
      }
    }
    // Drain everything this handle can see. After a rotation that includes
    // the renamed file's last lines.
    while true {
      let fd_size = h.size()
      if offset >= fd_size {
        break
      }
      let remaining = fd_size - offset
      let want = (if remaining > 65536L { 65536L } else { remaining }).to_int()
      let buf = FixedArray::make(want, b'\x00')
      let got = h.read_at(buf, position=offset) catch { _ => 0 }
      if got <= 0 {
        break
      }
      offset = offset + got.to_int64()
      let chunk = rest + buf.unsafe_reinterpret_as_bytes()[:got].to_owned()
      match last_newline(chunk) {
        None => rest = chunk
        Some(index) => {
          let complete = chunk[:index + 1].to_owned()
          rest = chunk[index + 1:].to_owned()
          stream_lines(file, complete, width, raw, timestamp)
        }
      }
    }
    let fd_size = h.size()
    // The path naming a different size (or a different modification time for
    // the same size) means the path now refers to another file: a rotation.
    let path_size = @fs.file_size(file.path) catch { _ => continue }
    let rotated = if fd_size != path_size {
      true
    } else {
      let fd_mtime = h.mtime()
      let path_mtime = @fs.mtime(file.path) catch { _ => continue }
      fd_mtime.0 != path_mtime.0 || fd_mtime.1 != path_mtime.1
    }
    if fd_size < offset {
      // Emptied in place: the unread tail is gone; start over from the top.
      h.close()
      handle = None
      rest = b""
    } else if rotated {
      // Rotated: keep `rest` — a line cut in half by the rotation continues
      // in the fresh file.
      h.close()
      handle = None
    }
  }
}

///|
/// `pm3 logs [name|id|namespace] [--lines N] [--nostream] [--timestamp[=fmt]] [--out|--err] [--raw]`
///
/// The tail is printed the way `pm2 logs` prints it: the daemon's own log
/// first, then every app log under an aligned, colour-coded `id|name` prefix;
/// new lines are then streamed until the terminal is closed, like `pm2 logs`
/// does by default. `--nostream` keeps just the tail, and `--timestamp`
/// prefixes each streamed line with the current time in dim grey.
async fn cmd_logs(args : Array[String]) -> Unit {
  let names : Array[String] = []
  let mut lines = 15
  let mut follow = true
  let mut use_err = false
  let mut use_out = false
  let mut raw = false
  let mut timestamp : String? = None
  let mut i = 0
  while i < args.length() {
    let arg = args[i]
    match arg {
      "--lines" | "-n" =>
        if i + 1 < args.length() {
          match @pm3.parse_non_negative_int(args[i + 1]) {
            Some(value) => lines = value
            None => ()
          }
          i = i + 1
        }
      "--follow" | "-f" => follow = true
      "--nostream" => follow = false
      "--err" | "--error" => use_err = true
      "--out" => use_out = true
      "--raw" => raw = true
      "--timestamp" =>
        // PM2's optional `[format]` argument: the next word is the format
        // unless it is another option (PM2 consumes a stray process name
        // here too — pass the name before the flag).
        if i + 1 < args.length() && !args[i + 1].has_prefix("-") {
          timestamp = Some(args[i + 1])
          i = i + 1
        } else {
          timestamp = Some("YYYY-MM-DD-HH:mm:ss")
        }
      _ =>
        if arg.has_prefix("--timestamp=") {
          timestamp = Some(arg.exact_view(start=12).to_owned())
        } else if arg.has_prefix("-") {
          print_error("pm3: unknown option \{arg}")
          return
        } else {
          // Every name is a target. Measured, `pm2 logs a b` tails `a` and silently ignores
          // `b`, which is the shape this audit keeps finding: the answer is about a smaller
          // question than the one asked. Here both are tailed; a name that matches nothing is
          // an error.
          names.push(arg)
        }
    }
    i = i + 1
  }
  let apps = match fetch_apps() {
    Some(apps) => apps
    None => return
  }
  let is_all = names.length() == 0
  let selected : Array[@pm3.App] = []
  let missing : Array[String] = []
  for name in names {
    let mut matched = false
    for app in apps {
      let by_id = match @pm3.parse_non_negative_int(name) {
        Some(id) => id == app.pm_id
        None => false
      }
      if app.name == name || by_id || app.app_namespace == name {
        matched = true
        if !selected.contains(app) {
          selected.push(app)
        }
      }
    }
    if !matched {
      missing.push(name)
    }
  }
  if missing.length() > 0 {
    print_error("pm3: no such process: \{missing.join(", ")}")
    return
  }
  let files = collect_log_files(selected, !is_all, use_out, use_err, raw)
  // A path the record names can be gone: deleted by hand, or a rotation that failed. Measured,
  // PM2 7.1.3 then tails what is left and says nothing (`pm2 logs t --nostream` with the out log
  // deleted lists only `t-error.log`; with both deleted it prints the header and exits 0), so a
  // reader sees a smaller answer than the one asked for and no reason why. The daemon keeps
  // writing to the file it opened, which is now unlinked, so the output is not lost on disk but
  // it is invisible until something reopens the path.
  let gone : Array[String] = []
  for file in files {
    let is_daemon = match file.kind {
      Daemon => true
      _ => false
    }
    if !is_daemon && !(@fs.exists(file.path) catch { _ => false }) {
      gone.push(file.path)
    }
  }
  if gone.length() > 0 {
    // Not `print_error`: that would make a read exit 1, where PM2 exits 0 and a script piping
    // the tail keeps working. The lines that are there are the lines that are there.
    print_notice(
      "pm3: \{gone.join(", ")} is gone; the app still writes to the file it opened, and the path comes back when the log rotates (`pm3 reloadLogs`) and the app writes again",
    )
  }
  if lines > 0 {
    // PM2's header names the target; with several it reads like `pm2 logs a b`'s line, one
    // bracket per name, so the header says what is actually being tailed.
    let display_id = if is_all { "all" } else { names.join(", ") }
    let plural = if is_all || names.length() > 1 { "es" } else { "" }
    print_line(
      @pm3.bold_gray(
        "[TAILING] Tailing last \{lines} lines for [\{display_id}] process\{plural} (change the value with --lines option)",
      ),
    )
    for file in files {
      tail_log_file(file, lines, raw)
    }
  }
  if follow {
    // PM2's streaming prefix grows to fit the longest `id|name`; with the
    // whole list in hand it is known before the first line arrives.
    let mut width = 3
    for file in files {
      if file.label.length() + 1 > width {
        width = file.label.length() + 1
      }
    }
    @async.with_task_group(group => {
      for file in files {
        group.spawn_bg(() => follow_log_file(file, width, raw, timestamp))
      }
      // PM2 7.1.3 hangs here without a word: measured, `pm2 logs` streaming when `pm2 kill`
      // ran kept printing nothing, never exited, and the person watching could not tell a
      // quiet app from a daemon that was gone. Following does not stop — a killed daemon can
      // leave its apps running, and those files still grow — but the stream says what happened
      // once, on stderr, so the answer channel stays clean.
      group.spawn_bg(() => watch_stream_daemon())
      while true {
        @async.sleep(1000)
      }
    })
  }
}

///|
/// Say once when the daemon behind a log stream goes away.
async fn watch_stream_daemon() -> Unit {
  // Asking rather than looking at `daemon.port`: a daemon killed with SIGKILL leaves the file
  // behind, so the file says nothing about the process. A `ping` a second is cheap — measured,
  // p50 7ms — and it also distinguishes a daemon that died from one that is merely busy.
  let ping = @pm3.Request::new(@pm3.cmd_ping)
  while true {
    @async.sleep(1000)
    match try_call(ping, timeout_ms=1000) {
      Reach::Absent => {
        print_error(
          "pm3: the daemon is gone; still following the log files it left (Ctrl-C to stop)",
        )
        return
      }
      _ => ()
    }
  }
}

///|
/// `pm3 flush` / `pm3 reloadLogs`
async fn cmd_simple(command : String) -> Unit {
  let response = call(@pm3.Request::new(command))
  if response.ok {
    print_line(response.msg)
  } else {
    print_error("pm3: \{response.msg}")
  }
}

///|
/// `pm3 logrotate` and `pm3 set logrotate:<key> <value>`
async fn cmd_logrotate(args : Array[String]) -> Unit {
  if args.length() == 0 {
    let response = call(@pm3.Request::new("get_logrotate"))
    if !response.ok {
      print_error("pm3: \{response.msg}")
      return
    }
    let config : @pm3.LogrotateConfig = @json.from_json(response.data) catch {
      _ => @pm3.default_logrotate_config()
    }
    // Measured, a `config.toml` that does not parse left this printing the defaults with no sign
    // that the file was skipped — the numbers looked like the user's own.
    let (_, _, problem) = @pm3.load_logrotate_config_checked()
    match problem {
      Some(message) =>
        @stdio.stderr.write(
          "pm3: warning: \{@pm3.active_config_source().path} does not parse (\{message}); what follows is the default policy, not that file\n",
        )
      None => ()
    }
    print_line(config.to_display())
    return
  }
  let mut key = args[0]
  let value = if args.length() >= 2 { args[1] } else { "" }
  if key.has_prefix("logrotate:") {
    key = key.exact_view(start=10, end=key.length()).to_owned()
  }
  if value.length() == 0 {
    print_error("pm3: usage: pm3 set logrotate:<key> <value>")
    return
  }
  let response = call(@pm3.Request::with_args("set_logrotate", [key, value]))
  if response.ok {
    print_line(response.msg)
  } else {
    print_error("pm3: \{response.msg}")
  }
}

///|
/// `pm3 set ...` — currently only `logrotate:` keys are recognized.
async fn cmd_set(args : Array[String]) -> Unit {
  if args.length() >= 3 && args[0] == "logrotate" {
    cmd_logrotate([args[1], args[2]])
    return
  }
  if args.length() >= 2 && args[0].has_prefix("logrotate:") {
    cmd_logrotate([args[0], args[1]])
    return
  }
  print_error("pm3: usage: pm3 set logrotate:<key> <value>")
}

///|
/// `pm3 config` — show the active configuration file, or create one with
/// `pm3 config init [toml|json]`.
///
/// This one command deliberately does not talk to the daemon: configuration is
/// on disk, and a user who has a broken config needs to be able to read it
/// before anything else starts.
async fn cmd_config(args : Array[String]) -> Unit {
  if args.length() >= 1 && args[0] == "init" {
    let format = if args.length() >= 2 {
      match args[1] {
        "toml" => @pm3.Toml
        "json" => @pm3.Json
        other => {
          print_error(
            "pm3: unknown config format '\{other}'; expected toml or json",
          )
          return
        }
      }
    } else {
      @pm3.default_config_source().format
    }
    let force = args.contains("--force")
    match @pm3.write_default_config(format, force) {
      Ok(path) => print_line("wrote \{path}")
      Err(message) => print_error("pm3: \{message}")
    }
    return
  }
  if args.length() >= 1 && args[0] == "apps" {
    let rest : Array[String] = []
    for index in 1..<args.length() {
      rest.push(args[index])
    }
    cmd_config_apps(rest)
    return
  }
  let source = @pm3.active_config_source()
  print_line("config file: \{source.path}")
  // `read_config_file` only checks the TOML/JSON *syntax*: `retain = "many"` parses as a string
  // and fails later, when the value is applied. So the warning comes from the same checked load
  // the daemon uses, not from this read.
  let (_, _, problem) = @pm3.load_logrotate_config_checked()
  match problem {
    Some(message) =>
      @stdio.stderr.write(
        "pm3: warning: \{source.path} does not parse (\{message}); what follows is the default policy, not that file\n",
      )
    None => ()
  }
  match @pm3.read_config_file(source.path) {
    Ok(json) => print_line(json.stringify(indent=2))
    Err(message) => {
      // Measured, a `config.toml` with `retain = "many"` left this printing the default policy
      // under the file's own name, so the numbers read as the user's settings. What follows has
      // to say it is not.
      @stdio.stderr.write(
        "pm3: warning: \{source.path} does not parse (\{message}); what follows is the default policy, not that file\n",
      )
      print_line(
        @pm3.render_config(@pm3.default_logrotate_config(), source.format),
      )
    }
  }
}

///|
/// `pm3 config apps [--config <file>] [--json]` — show what `pm3 start` would
/// bring up, without starting anything.
///
/// It reads the same file `pm3 start` would, by the same rules, and reports
/// what it finds — so it is both a preview and the way to validate a config
/// file without touching the daemon.
async fn cmd_config_apps(args : Array[String]) -> Unit {
  let json = args.contains("--json")
  let rest : Array[String] = []
  for arg in args {
    if arg != "--json" {
      rest.push(arg)
    }
  }
  let path = match start_config_path(rest) {
    Err(message) => {
      print_error("pm3: \{message}")
      return
    }
    Ok(Some(path)) => path
    Ok(None) => {
      if json {
        // `--json` asked for machine output. Measured, this printed a prose sentence on stdout
        // with **exit 0**, so `pm3 config apps --json | jq` failed to parse something pm3 had
        // called success — and a script cannot tell "no config file" from "a config with no
        // apps". Empty stdout and a failure, with the reason on stderr, is the pair to keep.
        print_error(
          "pm3: no config file found in this directory or \{@pm3.pm3_home()}; pass --config <file> to name one",
        )
      } else {
        print_line(
          "no config file found in this directory or \{@pm3.pm3_home()};" +
          " pass --config <file> to name one, or write a pm3.toml describing the apps",
        )
      }
      return
    }
  }
  let apps = match @pm3.load_apps_from_file(path) {
    Ok(apps) => apps
    Err(message) => {
      print_error("pm3: \{path}: \{message}")
      return
    }
  }
  if json {
    print_line(@json.to_json(apps).stringify())
    return
  }
  let headers = ["name", "command", "cwd", "memory limit", "autorestart"]
  let rows : Array[Array[String]] = []
  for app in apps {
    rows.push([
      @pm3.truncate_text(app.name, 24),
      @pm3.truncate_text(app.command_display(), 44),
      @pm3.truncate_text(app.cwd, 24),
      if app.max_memory_restart == 0L {
        "-"
      } else {
        @pm3.format_size_pm2(app.max_memory_restart)
      },
      if app.autorestart {
        "yes"
      } else {
        "no"
      },
    ])
  }
  print_line("\{path} declares \{apps.length()} app(s):")
  print_line("")
  print_line(render_table(headers, rows))
  print_line(
    "pm3 start\{if rest.length() > 0 { " --config " + path } else { "" }}   # to start them",
  )
}

///|
/// `pm3 resurrect` — PM2 ends the restore with the list of what came back.
async fn cmd_resurrect() -> Unit {
  let response = call(@pm3.Request::new("resurrect"))
  if response.ok {
    print_line(response.msg)
    cmd_list([])
  } else {
    print_error("pm3: \{response.msg}")
  }
}

///|
/// `pm3 kill` — stop the daemon (leaves child processes stopped).
async fn cmd_kill() -> Unit {
  let response = call(@pm3.Request::new("kill"))
  // A refusal is not a shutdown. Measured before this, with 128 connections
  // held, `pm3 kill` printed `refused: the daemon is serving 128 connections
  // already` and exited 0 — a command reporting success for having done nothing,
  // which a script wrapping it (`pm3 kill && pm3 start`) reads as "the old daemon
  // is gone" while it is still supervising.
  if !response.ok {
    print_error("pm3: \{response.msg}")
    return
  }
  print_line(response.msg)
}

///|
/// Which daemon every other command actually talks to.
///
/// `daemon.port` is the file they all go through, so the daemon on the other
/// end of it is the survivor — not necessarily the one `daemon.pid` names,
/// which is why the answer is asked for rather than assumed. A single daemon is
/// always the survivor: there is nothing else for it to be confused with, and
/// treating it as an orphan would make `--fix` kill a working supervisor.
pub async fn reachable_daemon(
  daemons : Array[@daemon.DaemonProc],
  pid_file_pid : Int32?,
) -> Int32? {
  if daemons.length() == 1 {
    return Some(daemons[0].pid)
  }
  // `try_call`, not `call`: `call` starts a daemon when none answers, and a
  // read-only check must not create the very thing it is looking for. On a
  // fresh home that turned `pm3 doctor` into a command that spawned a daemon
  // and then reported it as healthy.
  match try_call(@pm3.Request::new(@pm3.cmd_ping)) {
    Reach::Answered(response) =>
      if response.ok {
        // `data` is already a `Json`; decoding it again only asks the decoder
        // to invent a type, and a daemon built before the pid was added to
        // `pong` answers with null.
        match response.data {
          Json::Number(reported, ..) =>
            for daemon in daemons {
              if daemon.pid.to_double() == reported {
                return Some(daemon.pid)
              }
            }
          _ => ()
        }
      }
    // Nothing answered, or something answered without naming itself: fall back
    // to the pid file, which a crash leaves stale. A daemon that is up but silent
    // is not this function's business to judge — `call` reports it where the
    // operator asked a question.
    _ => ()
  }
  @daemon.current_daemon(daemons, pid_file_pid)
}

///|
/// `pm3 doctor` — look for daemons that belong to this `PM3_HOME` but are not
/// the one `daemon.pid` names.
///
/// Such an orphan can only appear when something went wrong: the daemon binds
/// an arbitrary port, so two of them mean one is supervising processes that
/// `pm3 list` cannot show and `pm3 kill` cannot reach, holding their
/// descriptors and restarting them forever. Nothing else in pm3 is able to
/// notice, because every command addresses the daemon through the port file.
///
/// Read-only unless `--fix` is given, so running it to *look* is always safe.
async fn cmd_doctor(args : Array[String]) -> Unit {
  let mut fix = false
  let mut json = false
  for arg in args {
    match arg {
      "--fix" => fix = true
      "--json" => json = true
      _ => {
        print_error("pm3: unknown option '\{arg}'")
        print_usage()
        return
      }
    }
  }
  let home = @pm3.pm3_home()
  if fix {
    // Repair what doctor reports on *before* asking, so the table a user reads is the state
    // after the repair and the exit status follows from it — the same rule the orphan branch
    // below follows. Both are exactly the modes the daemon creates; a `chmod` that fails (the
    // file belongs to someone else) is left for the table to report, which is why this does
    // not check its own work.
    @fs.chmod(home, 0o700) catch {
      _ => ()
    }
    @fs.chmod(@pm3.pm3_token_path(), 0o600) catch {
      _ => ()
    }
  }
  let daemons = @daemon.find_daemons(home)
  let pid_file_pid = @pm3.parse_non_negative_int(
    (@fs.read_file(@pm3.pm3_pid_path()).text() catch { _ => "" }).trim(),
  )
  let current = reachable_daemon(daemons, pid_file_pid)
  let orphans : Array[@daemon.DaemonProc] = []
  for daemon in daemons {
    if current != Some(daemon.pid) {
      orphans.push(daemon)
    }
  }
  let checks = @daemon.run_checks(home, current)
  if json {
    let records : Array[Json] = []
    for check in checks {
      records.push({
        "check": Json::string(check.name),
        "state": Json::string(@daemon.check_state_label(check.state)),
        "detail": Json::string(check.detail),
      })
    }
    print_line(@json.to_json(records).stringify(indent=2))
  } else {
    print_line(" PM3 doctor: \{home} ")
    let rows : Array[Array[String]] = []
    for check in checks {
      rows.push([
        check.name,
        @daemon.check_state_label(check.state),
        check.detail,
      ])
    }
    print_line(
      @pm3.render_box(Some(["check", "state", "detail"]), rows, style=colors()),
    )
  }
  // Both an orphan and a failed check mean something is already wrong, so the
  // status is non-zero either way and a health check can act on it without
  // parsing the table.
  if orphans.length() > 0 && !fix {
    @stdio.stderr.write(
      "\{orphans.length()} orphan daemon(s) are supervising processes nothing can list. Run `pm3 doctor --fix` to clean them up.\n",
    )
  }
  // Without `--fix` this command only reports, so the pre-fix state decides the
  // status. With `--fix` it acts, and what matters is whether anything is still
  // wrong afterwards: a repair that works has to exit 0, or a health check can
  // never tell it apart from one that failed.
  if !fix {
    let failed = @daemon.checks_failed(checks)
    if orphans.length() > 0 || failed {
      command_failed.val = true
    }
    return
  }
  if orphans.length() == 0 {
    return
  }
  // The orphans' processes outlive a SIGKILL to their daemon — the kernel
  // reparents them, it does not end them — so their pids are collected first.
  // They are what the surviving daemon has to be told about, otherwise it
  // keeps reporting them online while nothing supervises them.
  let orphaned_pids : Array[Int32] = []
  for daemon in orphans {
    match @daemon.snapshot_tree(daemon.pid) {
      None => ()
      Some(tree) =>
        for proc in tree {
          if proc.pid != daemon.pid && proc.state != 'Z' {
            orphaned_pids.push(proc.pid)
          }
        }
    }
  }
  for daemon in orphans {
    // SIGKILL rather than SIGTERM: the daemon's own shutdown path saves its
    // dump, and an orphan's dump would overwrite the current one with a list
    // that nothing else can see. Dropping it is the only safe option.
    @daemon.send_signal(daemon.pid, @daemon.signal_number("SIGKILL"))
    print_line("Signalled orphan daemon \{daemon.pid}.")
  }
  // The processes the orphan started are unsupervised now: the kernel
  // reparented them, nobody restarts them and `pm3 stop` cannot reach them.
  // Leaving them would keep a second copy of a service running next to the one
  // the surviving daemon owns, so each tree is ended here.
  let mut ended = 0
  for pid in orphaned_pids {
    ended = ended + @daemon.kill_tree(pid, @daemon.sig_term)
    @async.sleep(200)
    // Only what survived the polite signal, so a service that shuts down
    // cleanly is not killed outright.
    ignore(@daemon.kill_tree(pid, @daemon.sig_kill))
  }
  if ended > 0 {
    print_line("Ended \{ended} process(es) the orphan had started.")
  }
  // What the survivor still believes should be online comes back under it. An
  // app that already has a copy of its own is left alone, so this cannot
  // produce a second one.
  let resurrected = Ok(call(@pm3.Request::new(@pm3.cmd_resurrect))) catch {
    e => Err(e.to_string())
  }
  match resurrected {
    Ok(response) => print_line(response.msg)
    Err(message) => print_error("pm3: could not restart them: \{message}")
  }
  // Judge the repair by what is left, not by what was found.
  let remaining = @daemon.run_checks(
    home,
    reachable_daemon(@daemon.find_daemons(home), None),
  )
  if @daemon.checks_failed(remaining) {
    command_failed.val = true
    for check in remaining {
      if check.state is @daemon.CheckState::Fail {
        print_error(
          "pm3: still failing after --fix: \{check.name}: \{check.detail}",
        )
      }
    }
  }
}

///|
/// `pm3 update` — restart the daemon so it runs this build, the way
/// `pm2 update` does: save the list, kill the daemon, launch it again and
/// bring the saved processes back online.
async fn cmd_update() -> Unit {
  print_line(
    "Be sure to have the latest version by doing `npm install @tomasko/pm3@latest -g` before doing this procedure.",
  )
  let saved = call(@pm3.Request::new("save"))
  if !saved.ok {
    print_error("pm3: \{saved.msg}")
    return
  }
  print_line(saved.msg)
  let killed = call(@pm3.Request::new("kill"))
  if !killed.ok {
    print_error("pm3: \{killed.msg}")
    return
  }
  wait_for_daemon_exit()
  // `update` is the one place a leaked token can be invalidated, and the reason is that it
  // deletes the file — not that the daemon died. Measured, the token outlives the process
  // that wrote it: `pm3 kill` leaves `daemon.token` byte for byte, the next daemon *adopts*
  // it, and a request carrying the pre-kill token is accepted. That is deliberate (the token
  // belongs to the directory, which is what lets `pm3 doctor --fix` kill a daemon without
  // locking every client out), so the invalidation has to be a step of its own, and folding
  // it into `update` makes the sequence after finding `daemon.token` in a backup a command
  // the operator already runs. It runs after the exit above: deleting the file while a
  // daemon was still up would leave every client unable to authenticate until the restart.
  let rotated = try {
    @fs.remove(@pm3.pm3_token_path(), allow_missing=true)
    Ok(())
  } catch {
    e => Err(e.to_string())
  }
  start_daemon()
  let restored = call(@pm3.Request::new("resurrect"))
  if !restored.ok {
    print_error("pm3: \{restored.msg}")
    return
  }
  print_line(restored.msg)
  print_line(@pm3.blue_bold(">>>>>>>>>> pm3 updated"))
  // Reported here, not in place: aborting at the remove would leave every app
  // stopped, because the daemon is already down and `resurrect` has not run.
  // The exit status still says the update did not do everything it promised.
  match rotated {
    Ok(_) => ()
    Err(message) =>
      print_error(
        "pm3: updated, but could not rotate \{@pm3.pm3_token_path()}: \{message}",
      )
  }
  cmd_list([])
}

///|
/// `pm3 version`
async fn cmd_version() -> Unit {
  print_line("pm3 \{@pm3.pm3_version}")
}

///|
/// `pm3 help`
///
/// The layout follows PM2's: a `Usage:` line, then `Options:` and `Commands:`
/// sections whose two columns are aligned on the longest entry, exactly like
/// commander renders them for `pm2 --help`.
async fn print_help() -> Unit {
  let options : Array[(String, String)] = [
    ("-v, --version", "print the pm3 version"),
    ("-h, --help", "show this help"),
    ("--no-color", "disable colored output"),
  ]
  let commands : Array[(String, String)] = [
    ("start [options] [name|file|config]", "start and daemonize an app"),
    ("list | ls [--json]", "list managed processes"),
    ("describe <name|id>", "describe all parameters of a process"),
    ("desc <name|id>", "(alias) describe all parameters of a process"),
    ("info <name|id>", "(alias) describe all parameters of a process"),
    ("show <name|id>", "(alias) describe all parameters of a process"),
    ("stop [name|id|namespace|all]", "stop one or all processes"),
    ("restart [name|id|namespace|all]", "restart one or all processes"),
    ("delete [name|id|namespace|all]", "stop and delete one or all processes"),
    (
      "logs [name|id|namespace] [options]", "stream logs file. Default stream all logs",
    ),
    ("flush [name|id]", "empty the logs of one or all processes"),
    ("reloadLogs", "rotate the logs of all processes now"),
    ("logrotate", "show the log rotation policy"),
    ("set logrotate:<key> <value>", "change the log rotation policy"),
    ("config [init|apps] [...]", "show or create the global config file"),
    ("ping", "check that the daemon answers"),
    ("save", "save the process list"),
    ("resurrect", "bring saved processes back up"),
    ("update", "restart the daemon with this pm3 build"),
    ("doctor [--fix] [--json]", "report daemons that nothing else can see"),
    ("kill", "kill the pm3 daemon"),
    ("version", "print the pm3 version"),
    ("help", "show this help"),
  ]
  let width = help_width([options, commands])
  let buf = StringBuilder()
  buf.write_string("\n")
  buf.write_string("  Usage: pm3 [cmd] app\n")
  buf.write_string("\n  Options:\n\n")
  buf.write_string(render_help_entries(options, width))
  buf.write_string("\n  Commands:\n\n")
  buf.write_string(render_help_entries(commands, width))
  print_line(buf.to_string().trim_end(chars="\n").to_owned())
}

///|
/// The longest left column over several help groups, so `pm3 --help` aligns
/// options and commands on the same column the way commander does.
fn help_width(groups : Array[Array[(String, String)]]) -> Int32 {
  let mut width = 0
  for group in groups {
    for entry in group {
      let (left, _) = entry
      if left.length() > width {
        width = left.length()
      }
    }
  }
  width
}

///|
/// Render a two-column help block: four spaces of indent, the left column
/// padded to `width`, two spaces, the description.
fn render_help_entries(
  entries : Array[(String, String)],
  width : Int32,
) -> String {
  let buf = StringBuilder()
  for entry in entries {
    let (left, description) = entry
    buf.write_string(
      "    " + @pm3.pad_right(left, width, ' ') + "  " + description + "\n",
    )
  }
  buf.to_string()
}

///|
/// `pm3 start -h` — the options `pm3 start` understands, plus the interpreter
/// rule PM2 applies when none is given.
async fn print_start_help() -> Unit {
  let options : Array[(String, String)] = [
    ("--config <file>", "read the apps from a pm3.toml / pm3.json"),
    ("-n, --name <name>", "process name (default: script basename)"),
    ("--namespace <ns>", "start the app within the given namespace"),
    ("-i, --interpreter <cmd>", "run <script> through <cmd>"),
    (
      "--interpreter-args <arguments>", "arguments passed to the interpreter before the script",
    ),
    ("--node-args <arguments>", "alias of --interpreter-args"),
    ("--cwd <dir>", "working directory"),
    ("--merge-logs", "merge stderr into stdout's log"),
    ("--out-file <path>", "stdout log path"),
    ("--err-file <path>", "stderr log path"),
    ("--time", "enable time logging"),
    ("--log-date-format <date format>", "add custom prefix timestamp to logs"),
    ("--no-autorestart", "do not restart the process when it exits"),
    (
      "--cron-restart", "restart the process in place when this cron pattern matches ('0 3 * * *')",
    ),
    ("--max-restarts <n>", "restart budget (0 = unlimited)"),
    ("--restart-delay <ms>", "delay before each restart"),
    ("--min-uptime <ms>", "below this a restart counts as unstable"),
    ("--max-memory-restart <size>", "restart when RSS exceeds <size>"),
    ("--kill-timeout <ms>", "grace period before SIGKILL"),
    ("--kill-signal <signal>", "graceful signal (default: SIGINT)"),
    ("--stop-exit-codes <a,b>", "exit codes that should not restart"),
    ("-e, --env KEY=VALUE", "set an environment variable (repeatable)"),
  ]
  let buf = StringBuilder()
  buf.write_string("\n")
  buf.write_string("  Usage: start [options] <script> [-- args...]\n")
  buf.write_string("\n  Options:\n\n")
  buf.write_string(render_help_entries(options, help_width([options])))
  buf.write_string("\n")
  buf.write_string(
    "  Every script runs under PM2's interpreter rules: the extension picks it\n" +
    "  (.js -> node, .py -> python, .sh -> bash, ..., text -> node) unless\n" +
    "  --interpreter says otherwise.\n",
  )
  print_line(buf.to_string().trim_end(chars="\n").to_owned())
}

///|
/// The short usage block `pm2` prints when it is run with no command, with
/// pm3's paths.
async fn print_usage() -> Unit {
  print_line("usage: pm3 [options] <command>")
  print_line("")
  print_line(
    "pm3 -h, --help               show all available commands and options",
  )
  print_line("pm3 <command> -h             help on a specific command")
  print_line("pm3 logs <name> --follow     stream a process's logs")
  print_line("")
  print_line("Access pm3 files in \{@pm3.pm3_home()}")
}

///|
/// Entry point of the `pm3` binary.
pub async fn main_cli() -> Unit {
  let argv = @env.args()
  let args : Array[String] = []
  for i in 1..<argv.length() {
    let arg = argv[i]
    if arg == "--no-color" {
      @pm3.set_colors_enabled(false)
    } else {
      args.push(arg)
    }
  }
  if args.length() == 0 {
    print_usage()
    // PM2 exits 1 when it is called without a command; scripts rely on that.
    pm3_exit(1)
    return
  }
  let command = args[0]
  let rest : Array[String] = []
  for i in 1..<args.length() {
    rest.push(args[i])
  }
  match command {
    "daemon" => @daemon.run_daemon()
    "start" =>
      if rest.length() > 0 && (rest[0] == "-h" || rest[0] == "--help") {
        print_start_help()
      } else {
        cmd_start(rest)
      }
    "list" | "ls" | "ps" | "status" => cmd_list(rest)
    "describe" | "desc" | "info" | "show" => cmd_describe(rest)
    "stop" => cmd_lifecycle("stop", rest)
    "restart" => cmd_lifecycle("restart", rest)
    "delete" | "del" | "remove" => cmd_lifecycle("delete", rest)
    "logs" | "log" => cmd_logs(rest)
    "flush" => {
      let request = if rest.length() > 0 {
        @pm3.Request::with_args("flush", rest)
      } else {
        @pm3.Request::new("flush")
      }
      let response = call(request)
      if response.ok {
        print_line(response.msg)
      } else {
        print_error("pm3: \{response.msg}")
      }
    }
    // The daemon has answered `ping` since the answer carried its pid; the client never
    // asked. PM2 has `pm2 ping` (it prints `{ msg: 'pong' }`, and *starts* a daemon if none
    // is running), so this is the one command that is cheapest to have and hardest to
    // measure without: every liveness probe built on `pm3 list` **spawns the daemon it is
    // checking for** — measured, a poll loop written that way read "kill left a daemon
    // behind" three times about a daemon that was gone, because the loop had just started
    // another one.
    "ping" => {
      let response = call(@pm3.Request::new("ping"))
      if response.ok {
        // PM2's shape, so a script that greps for `pong` reads the same either way.
        print_line("{ msg: 'pong' }")
      } else {
        print_error("pm3: \{response.msg}")
      }
    }
    "reloadLogs" | "reload-logs" => cmd_simple("reloadLogs")
    "save" => cmd_simple("save")
    "resurrect" => cmd_resurrect()
    "update" => cmd_update()
    "logrotate" | "log-rotate" => cmd_logrotate(rest)
    "set" => cmd_set(rest)
    "config" => cmd_config(rest)
    "kill" => cmd_kill()
    "doctor" => cmd_doctor(rest)
    "version" | "--version" | "-v" => cmd_version()
    "help" | "--help" | "-h" => print_help()
    _ => {
      print_error("pm3: unknown command '\{command}'")
      print_usage()
    }
  }
  // One process per command, so the exit status is decided here: success
  // prints without ever calling `print_error`.
  pm3_exit(if command_failed.val { 1 } else { 0 })
}
