///|
/// Daemon state: the process table, shared log sinks and the rotation policy.
///
/// # The files in the state directory
///
/// Everything the daemon publishes lives in `PM3_HOME`, and each file has a
/// different job, so each one has a different rule. They are written down
/// together because the rules are not interchangeable — two of the bugs in this
/// history came from copying the mechanism of a neighbouring file without the
/// reason for it.
///
/// `daemon.port`, `daemon.pid` — written once by the daemon at startup, read by
/// every client. Atomic (`write_file_atomic`: temp then rename), because
/// `O_TRUNC` leaves an empty file behind and an empty port file does not read as
/// a half-written answer, it reads as "no daemon" — the client then spawns a
/// second one. Measured before the fix: three daemons from two starts, about one
/// run in fifteen.
///
/// `daemon.token` — atomic, and `0600`. The credential is the state directory
/// (`0700`); the token is what keeps the port from being one, for the copy of the
/// directory whose modes did not survive (`tar`, a backup, an image layer). It is
/// *adopted* when present rather than regenerated, because it belongs to the
/// directory and not to one daemon process: regenerating it looked right until
/// two daemons for one home each wrote their own, and the survivor refused every
/// client the moment the other one was killed.
///
/// `daemon.lock` — deliberately *not* atomic, and the only file here that is not.
/// Its job is exclusion, so it is created with `CreateNew`: exactly one of two
/// racing clients gets the name. Create-temp-then-rename would clobber a live
/// lock instead of losing to it, which removes the mutex rather than making it
/// safe. What *is* judged carefully is its content: the gap between `CreateNew`
/// and the write of the pid is empty-file time, and an empty lock is judged by
/// its mtime age, not by retrying a fixed number of times.
///
/// `dump.json` — the process list, `0600` because it carries each app's `env`
/// verbatim, so it is also a file of the passwords those apps were started with.
/// `pm3.log` and `logs/` are the rotation policy's business, not the daemon's.

///|
/// One supervised application plus its runtime-only handles.
///
/// `app` is a reference to the shared, mutable `App` record, so the request
/// handlers, the supervisor and the dump writer all observe the same object.
pub struct Managed {
  app : @pm3.App
  mut proc : @process.Process?
  mut task : @async.Task[Unit]?
  /// CPU tick counter and wall-clock sample time from the last monitor pass.
  mut last_cpu_ticks : Int64
  mut last_cpu_at : Int64
}

///|
/// Everything the daemon knows.
pub struct DaemonState {
  mut apps : Map[Int32, Managed]
  mut next_id : Int32
  /// Cleared by `pm3 kill`; the accept loop then returns and the daemon exits.
  mut running : Bool
  /// Rotation policy. Never reassigned, only mutated in place so that sinks
  /// holding a reference see configuration changes immediately.
  config : @pm3.LogrotateConfig
  /// The config file `pm3 set` writes back to, and its syntax.
  config_source : @pm3.ConfigSource
  /// Log sinks keyed by absolute path.
  sinks : Map[String, LogSink]
  /// Rotated files waiting to be gzipped.
  compress_queue : @async.Queue[String]
  mut port : Int32
  /// The secret every request has to carry. Written `0600` in the state
  /// directory, so the permission on that directory decides who may drive the
  /// daemon — not the fact that they can reach `127.0.0.1`.
  mut token : String
  /// Connections being served right now. `accept_loop` uses it to cap how many
  /// a local process can hold open: every one of them costs a descriptor and up
  /// to `max_request_bytes` of buffer, and without a cap a client that opens
  /// sockets and never sends anything drives the daemon into the OOM killer —
  /// taking every supervised app with it.
  mut conns : Int32
}

///|
/// Create empty state for the given policy.
pub fn DaemonState::new(
  config : @pm3.LogrotateConfig,
  config_source : @pm3.ConfigSource,
) -> DaemonState {
  {
    apps: Map([]),
    next_id: 0,
    running: true,
    config,
    config_source,
    sinks: Map([]),
    compress_queue: @aqueue.Queue::Queue(kind=@aqueue.Unbounded),
    port: 0,
    token: "",
    conns: 0,
  }
}

///|
/// Write `text` so that a reader sees either the old file or the new one.
///
/// `@fs.write_file` opens with `O_TRUNC` and then writes, so between those two
/// steps the file is empty. For `daemon.port` that empty file is not a partial
/// answer — it is the answer "no daemon", and a client that reads it in that
/// window spawns a second daemon (measured: `test-doctor-orphan.sh` found three
/// daemons where it had started two, roughly one run in fifteen). The write goes
/// to `<path>.tmp` and is renamed over, which is atomic within a directory, so a
/// reader only ever sees a whole file. `permission` is applied to the temporary
/// file before the rename, so the final name is never briefly world-readable.
pub async fn write_file_atomic(
  path : String,
  text : String,
  permission~ : Int32 = 0o644,
) -> Unit {
  let temp = path + ".tmp"
  let written = try {
    @fs.write_file(temp, text, create_mode=@fs.CreateOrTruncate, permission~)
    @fs.rename(temp, path, replace=true)
    true
  } catch {
    _ => false
  }
  if !written {
    // The temporary file is ours and useless now; leaving it behind would make
    // the next run's `rename` look like it had lost a race it never entered.
    @fs.remove(temp, allow_missing=true) catch {
      _ => ()
    }
  }
}

///|
/// Look up a managed app by its pm_id.
pub fn DaemonState::get(self : DaemonState, id : Int32) -> Managed? {
  self.apps.get(id)
}

///|
/// Look up a managed app by name.
pub fn DaemonState::find_by_name(self : DaemonState, name : String) -> Managed? {
  for _, managed in self.apps {
    if managed.app.name == name {
      return Some(managed)
    }
  }
  None
}

///|
/// All managed apps ordered by pm_id.
pub fn DaemonState::ordered(self : DaemonState) -> Array[Managed] {
  let list : Array[Managed] = []
  for _, managed in self.apps {
    list.push(managed)
  }
  list.sort_by(fn(a, b) { a.app.pm_id - b.app.pm_id })
  list
}

///|
/// The shared log sink for `path`, opening it on first use.
///
/// `redirect_stderr` is set for the daemon's own log: the daemon writes it
/// through the inherited stderr, so a rotation must move that descriptor to
/// the fresh file.
pub async fn DaemonState::sink_for(
  self : DaemonState,
  path : String,
  redirect_stderr~ : Bool = false,
) -> LogSink {
  // A stream the user silenced (`--out-file /dev/null`): there is nothing to
  // write, and rotating it would replace the device node with a regular file.
  // The sink is not cached because it owns no descriptor.
  if @pm3.is_discard_log_path(path) {
    return LogSink::discard(path, self.config, self.compress_queue)
  }
  match self.sinks.get(path) {
    Some(sink) => sink
    None => {
      let sink = LogSink::open(
        path,
        self.config,
        self.compress_queue,
        redirect_stderr,
      )
      self.sinks.set(path, sink)
      sink
    }
  }
}

///|
/// Insert a new managed app, assigning it a pm_id.
pub fn DaemonState::add(self : DaemonState, app : @pm3.App) -> Managed {
  let id = self.next_id
  self.next_id = self.next_id + 1
  app.pm_id = id
  let managed : Managed = {
    app,
    proc: None,
    task: None,
    last_cpu_ticks: 0L,
    last_cpu_at: 0L,
  }
  self.apps.set(id, managed)
  managed
}

///|
/// Remove an app from the table.
pub fn DaemonState::remove(self : DaemonState, id : Int32) -> Unit {
  self.apps.remove(id)
}

///|
/// Load the process table from `dump.json`, if present. A dump written by an
/// older pm3 is missing the fields added since; the shared decoder backfills
/// them rather than losing the whole list to one missing key.
pub async fn DaemonState::load(self : DaemonState) -> Unit {
  let path = @pm3.pm3_dump_path()
  let exists = @fs.exists(path) catch { _ => false }
  if !exists {
    return
  }
  let text_result : Result[String, String] = Ok(@fs.read_file(path).text()) catch {
    e => Err(e.to_string())
  }
  let text = match text_result {
    Ok(text) => text
    Err(_) => {
      daemon_log("cannot read \{path}; starting with an empty process list")
      return
    }
  }
  let parsed_result : Result[Json, String] = Ok(@json.parse(text)) catch {
    e => Err(e.to_string())
  }
  let parsed = match parsed_result {
    Ok(parsed) => parsed
    Err(_) => {
      // A corrupt dump is moved aside rather than overwritten: the next save
      // would otherwise replace the only copy of the process list with the
      // empty table this load produced, losing every name and launch spec.
      let aside = path + ".corrupt"
      @fs.write_file(aside, text, create_mode=@fs.CreateOrTruncate) catch {
        _ => ()
      }
      @fs.remove(path, allow_missing=true)
      daemon_log(
        "\{path} is not valid JSON: kept as \{aside} and starting with an empty process list",
      )
      return
    }
  }
  let apps = match @pm3.app_records_from_json(parsed) {
    Some(apps) => apps
    None => {
      daemon_log("\{path} does not hold a pm3 process list; ignoring it")
      return
    }
  }
  for app in apps {
    if app.pm_id >= self.next_id {
      self.next_id = app.pm_id + 1
    }
    self.apps.set(app.pm_id, {
      app,
      proc: None,
      task: None,
      last_cpu_ticks: 0L,
      last_cpu_at: 0L,
    })
  }
}

///|
/// Persist the process table to `dump.json`.
///
/// A failed write is reported on the daemon log rather than swallowed: the
/// dump is the only thing that survives a daemon restart, so a full disk or a
/// bad permission here means the next start comes up with a stale process
/// list, and silence would leave that invisible.
pub async fn DaemonState::save(self : DaemonState) -> Unit {
  let apps : Array[@pm3.App] = []
  for managed in self.ordered() {
    apps.push(managed.app)
  }
  let text = @json.to_json(apps).stringify()
  // `0600`: the dump carries each app's `env` verbatim, so the file the daemon
  // uses to remember its process list is also a file of the database passwords
  // those apps were started with. Inside a `0700` state directory that changes
  // nothing, which is the point — it is the copy that leaves the directory
  // (`tar`, a backup, an image layer) whose mode survives that has to be right.
  // Measured before this: `dump.json` was `0644` with `DB_PASSWORD` in it.
  @fs.write_file(
    @pm3.pm3_dump_path(),
    text,
    create_mode=@fs.CreateOrTruncate,
    permission=0o600,
  ) catch {
    e =>
      daemon_log(
        "cannot write \{@pm3.pm3_dump_path()}: \{e}; the saved process list is now stale",
      )
  }
}
