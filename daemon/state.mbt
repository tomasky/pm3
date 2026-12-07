///|
/// Daemon state: the process table, shared log sinks and the rotation policy.
///
/// The files this state is published into, and the rule each one follows, are in
/// `statefs.mbt` — next to the code that writes them rather than here, because
/// this file is about what the daemon knows and that one is about what a reader
/// on the other side of the filesystem may see.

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
  /// One lifecycle command at a time, per app.
  ///
  /// Two clients that both `restart` the same app is not an exotic case — two operators,
  /// or a deploy script and a person — and without this the two stops and two starts
  /// interleave: measured, three apps, two concurrent `restart all`, and the table ended
  /// `status=online pid=930785` for all three with **no process running at all**
  /// (`live: 0`). The second `start_managed` replaced the first supervisor's task, and
  /// both children were gone while the record still said online.
  ///
  /// PM2 7.1.3 does not lose it, measured the same way: 5/5 records named a live process
  /// after two concurrent `pm2 restart all`.
  ///
  /// The second command waits rather than being refused: PM2's answer to the same race is
  /// a consistent table, and a refusal would break a script that works there. Callers take
  /// the lock in `pm_id` order, which is the order `DaemonState::ordered` already returns,
  /// so two batches cannot deadlock on each other.
  lock : @async.Mutex
  /// This app is being stopped as the first half of a restart.
  ///
  /// A restart's stop keeps `desired_state = online` — an interrupted restart must leave the
  /// app desired, or a `kill` landing between the stop and the start drops it from `resurrect`
  /// (measured: 18 of 20 came back). But `desired_state` is also what tells the supervisor an
  /// exit is the user's wish, so without this flag the supervisor restarts the app itself while
  /// `restart_all_managed` is starting it too: measured, `restart all` over three apps took
  /// 11 926ms and logged `process tree killed` three times, against 136ms before.
  ///
  /// Set by the restart's stop, cleared by every `start_managed`.
  mut restarting : Bool
  /// Which supervisor owns the app. Bumped by every `start_managed`; a supervisor that wakes
  /// with the number it was given no longer owns the record, because a restart has already
  /// started the next one.
  ///
  /// Measured under a `kill` / `restart all` storm: the old supervisor wakes on its child's
  /// exit *after* the new `start_managed` has reset `restarting`, so the `restarting` test no
  /// longer recognised it, and the exit path wrote `desired_state = stopped` over a start that
  /// had just happened — `resurrect` then brought back 19 of 20 with nothing naming the one.
  mut generation : Int32
}

///|
/// Everything the daemon knows.
pub struct DaemonState {
  /// Whether the last dump write failed, so the daemon log says it once rather than on every
  /// `save`: a full disk changes state on every stop and every start.
  mut dump_write_failed : Bool
  mut apps : Map[Int32, Managed]
  mut next_id : Int32
  /// Cleared by `pm3 kill`; the accept loop then returns and the daemon exits.
  mut running : Bool
  /// Rotation policy. Never reassigned, only mutated in place so that sinks
  /// holding a reference see configuration changes immediately.
  config : @pm3.LogrotateConfig
  /// The config file `pm3 set` writes back to, and its syntax.
  config_source : @pm3.ConfigSource
  /// Why the policy file could not be read, when it could not — `None` when it loaded or when
  /// there is no file. While this is set, `pm3 set logrotate:…` refuses to write the file back,
  /// because the write would replace settings it could not parse with the defaults.
  mut config_error : String?
  /// Log sinks keyed by absolute path.
  sinks : Map[String, LogSink]
  /// Rotated files waiting to be gzipped.
  compress_queue : @async.Queue[String]
  mut port : Int32
  /// The secret every request has to carry. Written `0600` in the state
  /// directory, so the permission on that directory decides who may drive the
  /// daemon — not the fact that they can reach `127.0.0.1`.
  mut token : String
  /// The raw `dump.json` record each app was loaded from, keyed by `pm_id`.
  ///
  /// Kept so `save` can write this build's fields back into the record they came
  /// from instead of re-encoding from `App` alone. A field a newer pm3 added then
  /// survives a load and a save; re-encoding would drop it, and the load of a
  /// downgrade is the only moment anything could still name it. Cleared on
  /// `remove` because `pm_id`s are not reused within a life of the state, but a
  /// dump reloaded after every app was deleted starts at `0` again — and a stale
  /// record there would attach a stranger's fields to a new app.
  raw_apps : Map[Int32, Json]
  /// Where `setsid(1)` is, or `""` when the machine does not have one.
  ///
  /// A program that daemonizes — forks a worker and lets the root exit — puts
  /// that worker outside every tree pm3 can walk: the root is gone, so
  /// `snapshot_tree` finds nothing, and the worker is reparented to pid 1.
  /// Measured, the same leak in PM2 7.1.3: `pm2 stop dz` answers ✓ and the
  /// forked child keeps running.
  ///
  /// Spawning the app through `setsid(1)` gives it its own session and process
  /// group, and the group id outlives the root — measured, `kill -TERM --
  /// -<pgid>` reaches a worker whose root exited and was reparented to pid 1.
  /// `setsid` execs in place here because the daemon is a session leader and the
  /// child is therefore not a group leader, so the pid pm3 records stays the
  /// app's own pid. A real daemon that calls `setsid()` itself still escapes
  /// this; only cgroups would hold that, and saying otherwise would be the kind
  /// of quiet claim this tree keeps having to take back.
  ///
  /// Empty means the old behaviour, and `pm3 doctor` says which it is — a
  /// fallback nobody can see is how a stop that does nothing looks like a stop.
  mut setsid_path : String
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
    dump_write_failed: false,
    apps: Map([]),
    next_id: 0,
    running: true,
    config,
    config_source,
    config_error: None,
    sinks: Map([]),
    compress_queue: @aqueue.Queue::Queue(kind=@aqueue.Unbounded),
    port: 0,
    token: "",
    raw_apps: Map([]),
    setsid_path: "",
    conns: 0,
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
    restarting: false,
    generation: 0,
    lock: @async.Mutex::Mutex(),
  }
  self.apps.set(id, managed)
  managed
}

///|
/// Remove an app from the table.
pub fn DaemonState::remove(self : DaemonState, id : Int32) -> Unit {
  self.apps.remove(id)
  self.raw_apps.remove(id)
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
  // A process list another account wrote is not this daemon's list, and it is executable
  // content: every record carries a script to launch. Measured, with the state directory
  // world-writable and a daemon that died hard, a second user copied its own `dump.json` over
  // this one and the next daemon started the attacker's script as the victim's user. The owner
  // is the test, not the mode: a `0644` dump this user wrote is lax but not a forgery, and it is
  // rewritten `0600` by the next save.
  match (file_uid(path), file_mode(path)) {
    (Some(uid), Some(mode)) =>
      if uid != effective_uid() {
        daemon_log(
          "ignoring \{path}: it is owned by uid \{uid}, not by this daemon's user (uid \{effective_uid()}), so another account wrote it; starting with an empty process list",
        )
        return
      } else if mode != 0o600 {
        daemon_log(
          "\{path} is 0\{octal(mode)} rather than 0600; it is this user's, so it is loaded, and the next save writes it 0600",
        )
      }
    _ => ()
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
      // `0600` for the same reason the dump itself is: the aside copy is a
      // verbatim copy, `env` included, and it outlives the dump it came from.
      // Measured before this: `dump.json.corrupt` was `0644` holding a line from
      // an app started with `--env DB_PASSWORD=hunter2`.
      @fs.write_file(
        aside,
        text,
        create_mode=@fs.CreateOrTruncate,
        permission=0o600,
      ) catch {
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
  // Said here, at the one moment the information still exists: after the next
  // Kept for `save`: the record is the base this build's fields are written
  // back into, which is what makes a field from a newer pm3 survive the round
  // trip. `app_records_from_json` decodes in order, so the items line up.
  self.raw_apps.clear()
  match parsed {
    Json::Array(items) => {
      let mut i = 0
      for app in apps {
        if i < items.length() {
          self.raw_apps.set(app.pm_id, items[i])
        }
        i = i + 1
      }
    }
    _ => ()
  }
  let unknown = @pm3.unknown_app_fields_in_list(parsed)
  if unknown.length() > 0 {
    daemon_log(
      "\{path} carries fields this build does not know (\{unknown.join(", ")}); the next save will drop them",
    )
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
      lock: @async.Mutex::Mutex(),
      restarting: false,
      generation: 0,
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
  let apps : Array[Json] = []
  for managed in self.ordered() {
    let app = managed.app
    let record = match self.raw_apps.get(app.pm_id) {
      Some(raw) => @pm3.merge_app_into(app, raw)
      None => @json.to_json(app)
    }
    apps.push(record)
  }
  let text = @json.to_json(apps).stringify()
  // `0600`: the dump carries each app's `env` verbatim, so the file the daemon
  // uses to remember its process list is also a file of the database passwords
  // those apps were started with. Inside a `0700` state directory that changes
  // nothing, which is the point — it is the copy that leaves the directory
  // (`tar`, a backup, an image layer) whose mode survives that has to be right.
  // Measured before this: `dump.json` was `0644` with `DB_PASSWORD` in it.
  // Atomic, because this file has readers other than the daemon: `pm3 doctor` reads it,
  // and the client reads it to budget a `stop`. Written in place it is truncated and
  // then rewritten, and a reader in that window sees an empty process list — measured,
  // 36709 of 548 000 reads (6.7%) got 0 bytes. A client that reads the empty window
  // budgets the 5s default instead of the sum of the graces, which is how a working
  // `stop all` gets reported as a wedged daemon.
  let saved = write_file_atomic(@pm3.pm3_dump_path(), text, permission=0o600)
  // Said once per change of state, and not once per attempt: measured on a full tmpfs,
  // `pm3 start b` answered `started b (pm_id 1)` with exit 0 while the dump on disk still listed
  // only `a`, and the daemon log said nothing at all — the record would have been lost by a crash
  // and nobody was told. The answer stays as it is (the process really did start); what changes is
  // that the daemon's own log names the stale file until a save works again.
  if saved {
    if self.dump_write_failed {
      self.dump_write_failed = false
      daemon_log(
        "writes to \{@pm3.pm3_dump_path()} work again; the process list on disk is current",
      )
    }
  } else if !self.dump_write_failed {
    self.dump_write_failed = true
    daemon_log(
      "could not write \{@pm3.pm3_dump_path()}: the process list on disk is stale, and `resurrect` will restore what it last held",
    )
  }
}
