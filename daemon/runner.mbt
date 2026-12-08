///|
/// Background loops: log rotation, gzip compression and resource monitoring.
///
/// These run as long-lived coroutines inside the daemon's task group.

///|
/// Parse a fixed UTC offset such as `UTC+8`, `GMT-5`, `+05:30` or `-0800`.
/// Returns `None` for named zones (e.g. `America/New_York`).
pub fn parse_fixed_tz(tz : String) -> Int32? {
  let mut body = tz.trim().to_owned()
  let upper = body.to_upper()
  if upper.has_prefix("UTC") {
    body = body.exact_view(start=3, end=body.length()).to_owned()
  } else if upper.has_prefix("GMT") {
    body = body.exact_view(start=3, end=body.length()).to_owned()
  }
  let trimmed = body.trim().to_owned()
  if trimmed.length() == 0 {
    return Some(0)
  }
  let sign_char = match trimmed.get_char(0) {
    Some(c) => c
    None => return None
  }
  let sign = if sign_char == '+' {
    1
  } else if sign_char == '-' {
    -1
  } else {
    return None
  }
  let digits = trimmed.exact_view(start=1, end=trimmed.length())
  let (hour_text, minute_text) = match digits.split_once(":") {
    Some((h, m)) => (h, m)
    None =>
      if digits.length() == 4 {
        (digits.exact_view(start=0, end=2), digits.exact_view(start=2, end=4))
      } else {
        (digits, digits.exact_view(start=digits.length(), end=digits.length()))
      }
  }
  let hours = match @pm3.parse_non_negative_int(hour_text) {
    Some(h) => h
    None => return None
  }
  let minutes = if minute_text.length() == 0 {
    0
  } else {
    match @pm3.parse_non_negative_int(minute_text) {
      Some(m) => m
      None => return None
    }
  }
  if hours > 18 || minutes > 59 {
    return None
  }
  Some(sign * (hours * 3600 + minutes * 60))
}

///|
/// Resolve the UTC offset for file names. Named zones are delegated to
/// `date +%z`, which reads the system tz database.
pub async fn resolve_tz_offset(tz : String, epoch_secs : Int64) -> Int32 {
  if tz.length() == 0 {
    return pm3_local_offset(epoch_secs)
  }
  match parse_fixed_tz(tz) {
    Some(offset) => offset
    None => {
      let result = @process.collect_stdout(
        "date",
        ["+%z"],
        extra_env=Map([("TZ", tz)]),
      ) catch {
        _ => return pm3_local_offset(epoch_secs)
      }
      let (_, data) = result
      let text = data.text().trim().to_owned() catch {
          _ => return pm3_local_offset(epoch_secs)
        }
      // `date +%z` prints e.g. `+0800`.
      match parse_fixed_tz(text) {
        Some(offset) => offset
        None => pm3_local_offset(epoch_secs)
      }
    }
  }
}

///|
/// Extract the first run of decimal digits in `text` as an integer.
fn first_integer(text : StringView) -> Int64? {
  let mut start = -1
  for i in 0..<text.length() {
    let is_digit = match text.get_char(i) {
      Some(c) => c >= '0' && c <= '9'
      None => false
    }
    if is_digit {
      if start < 0 {
        start = i
      }
    } else if start >= 0 {
      return parse_int64_range(text, start, i)
    }
  }
  if start >= 0 {
    parse_int64_range(text, start, text.length())
  } else {
    None
  }
}

///|
fn parse_int64_range(text : StringView, start : Int32, end : Int32) -> Int64? {
  let mut value = 0L
  for i in start..<end {
    match text.get_char(i) {
      Some(c) => value = value * 10L + (c.to_int() - '0'.to_int()).to_int64()
      None => return None
    }
  }
  Some(value)
}

///|
/// Resident set size in bytes, read from `/proc/<pid>/status`.
pub async fn read_rss_bytes(pid : Int32) -> Int64 {
  let path = "/proc/\{pid}/status"
  let text = @fs.read_file(path).text() catch { _ => return 0L }
  for line in text.split("\n") {
    if line.has_prefix("VmRSS:") {
      match first_integer(line) {
        Some(kb) => return kb * 1024L
        None => return 0L
      }
    }
  }
  0L
}

///|
/// `(utime + stime)` in clock ticks, read from `/proc/<pid>/stat`.
pub async fn read_cpu_ticks(pid : Int32) -> Int64 {
  let path = "/proc/\{pid}/stat"
  let text = @fs.read_file(path).text() catch { _ => return 0L }
  let close = match text.rev_find(")") {
    Some(i) => i
    None => return 0L
  }
  let rest = text.exact_view(start=close + 1, end=text.length())
  let tokens : Array[String] = []
  for token in rest.split(" ") {
    if token.length() > 0 {
      tokens.push(token.to_owned())
    }
  }
  // tokens[0] is `state` (field 3); utime is field 14, stime field 15.
  if tokens.length() < 13 {
    return 0L
  }
  let utime = match first_integer(tokens[11]) {
    Some(v) => v
    None => 0L
  }
  let stime = match first_integer(tokens[12]) {
    Some(v) => v
    None => 0L
  }
  utime + stime
}

///|
/// The periodic rotation/prune loop.
///
/// Wakes once a second so that `pm3 set logrotate:worker_interval` and cron
/// changes take effect quickly; the size/prune pass itself runs every
/// `worker_interval` seconds.
pub async fn run_logrotate_loop(state : DaemonState) -> Unit {
  let mut elapsed = 0
  let mut forced_expr = ""
  let mut next_forced = -1L
  while state.running {
    @async.sleep(1000)
    if !state.running {
      break
    }
    elapsed = elapsed + 1
    let now = @async.now() / 1000L
    let offset = resolve_tz_offset(state.config.tz, now)
    // Cron-driven forced rotation, evaluated every tick.
    let expr = state.config.rotate_interval
    if expr != forced_expr {
      forced_expr = expr
      next_forced = match @pm3.parse_cron(expr) {
        Some(spec) =>
          match @pm3.next_cron_fire(spec, now - 1L, offset) {
            Some(t) => t
            None => -1L
          }
        None => -1L
      }
    }
    if next_forced > 0L && now >= next_forced {
      for _, sink in state.sinks {
        // `pm2-logrotate`'s cron rotates application logs; size rotation
        // covers `pm2.log`, so the daemon's own log sits this one out.
        if !@pm3.is_daemon_log_path(sink.path) {
          sink.request_rotate()
        }
      }
      next_forced = match @pm3.parse_cron(expr) {
        Some(spec) =>
          match @pm3.next_cron_fire(spec, now, offset) {
            Some(t) => t
            None => -1L
          }
        None => -1L
      }
    }
    let interval = if state.config.worker_interval < 1 {
      1
    } else {
      state.config.worker_interval
    }
    if elapsed < interval {
      continue
    }
    elapsed = 0
    for _, sink in state.sinks {
      sink.tz_offset = offset
      // A sink the daemon cannot rotate or prune (a full disk, a permission
      // problem) must not take this loop — and with it every other app's
      // rotation and retention — down.
      sink.maybe_rotate() catch {
        e => sink.note_rotation_failure("\{e}")
      }
      sink.prune(now * 1_000_000_000L) catch {
        e => sink.note_rotation_failure("\{e}")
      }
    }
  }
}

///|
/// The gzip worker: rotates produce paths, this loop compresses them.
pub async fn run_compress_loop(state : DaemonState) -> Unit {
  while state.running {
    let path = state.compress_queue.get()
    if !state.running {
      break
    }
    compress_file(path)
  }
}

///|
/// Gzip `path` into `path + ".gz"` and remove the original.
async fn compress_file(path : String) -> Unit {
  let gz = path + ".gz"
  // Written to `<gz>.tmp` and renamed over, for the same reason `dump.json` and
  // `daemon.port` are: the final name must never hold a half-written file. Here
  // the file is not read by pm3 but by whoever restores the logs, and a partial
  // `.gz` is not "half an archive" to them — it is an archive that fails
  // `gzip -t`, or worse, that they never test. Measured before this: freezing
  // the daemon the instant the name appeared left a 556KB `.gz` that `gzip -t`
  // rejects, and `prune` counted it as one of `retain`.
  let temp = gz + ".tmp"
  let input = @fs.open(path, mode=@fs.ReadOnly, create_mode=@fs.OpenExisting) catch {
    _ => return
  }
  // `permission=0o600` is not decoration: the rotated log is written by this
  // path, not by `LogSink::open_live`, so nothing else sets the mode and the
  // process umask wins. Measured before this: the live log was `0600` and its
  // compressed copy, made from the same bytes a moment later, was `0644` — a log
  // readable in every `tar`, backup or image layer the state directory was
  // copied into, while the uncompressed original was not.
  let output = @fs.open(
    temp,
    mode=@fs.WriteOnly,
    create_mode=@fs.CreateOrTruncate,
    permission=0o600,
  ) catch {
    _ => {
      input.close()
      return
    }
  }
  let ok = try {
    let encoder = @gzip.Encoder(output)
    encoder.write_reader(input)
    encoder.end()
    true
  } catch {
    _ => false
  }
  input.close()
  output.close()
  if ok {
    // The rename is the moment the archive becomes an archive: before it, the
    // bytes are under a name that says they are not finished.
    let renamed = try {
      @fs.rename(temp, gz, replace=true)
      true
    } catch {
      _ => false
    }
    if renamed {
      @fs.remove(path, allow_missing=true)
    } else {
      // The rotated log is still the only complete copy; keep it and drop the
      // partial rather than leaving both.
      @fs.remove(temp, allow_missing=true)
    }
  } else {
    @fs.remove(temp, allow_missing=true)
  }
}

///|
/// Remove the `.gz.tmp` a hard-killed daemon left mid-compress.
///
/// Nothing else produces that name, and the state directory has one daemon, so a
/// file carrying it at startup is by definition abandoned — the encoder that
/// owned it is gone. Sweeping it here rather than never is what keeps the "one
/// rule" honest: after this, every `.gz.tmp` in `logs/` belongs to a live run.
pub async fn sweep_compress_temps(state : DaemonState) -> Unit {
  let names = @fs.readdir(@pm3.pm3_log_dir()) catch { _ => return }
  for name in names {
    if name.has_suffix(".gz.tmp") {
      @fs.remove(@pm3.path_join(@pm3.pm3_log_dir(), name), allow_missing=true) catch {
        _ => ()
      }
    }
  }
  ignore(state)
}

///|
/// How often the resource monitor samples CPU and memory, in milliseconds.
/// The startup banner reports it as PM2 reports its own worker interval.
let monitor_interval_ms : Int32 = 2000

///|
/// The resource monitor: keeps `memory`/`cpu` fresh and enforces
/// `max_memory_restart`.
pub async fn run_monitor_loop(
  group : @async.TaskGroup[Unit],
  state : DaemonState,
) -> Unit {
  let clk = pm3_clk_tck().to_int64()
  while state.running {
    @async.sleep(monitor_interval_ms)
    if !state.running {
      break
    }
    for _, managed in state.ordered() {
      let app = managed.app
      match managed.proc {
        None => ()
        Some(proc) => {
          let pid = proc.pid
          app.memory = read_rss_bytes(pid)
          let ticks = read_cpu_ticks(pid)
          let now = @async.now()
          if clk > 0L && managed.last_cpu_at > 0L {
            let dt = (now - managed.last_cpu_at).to_double() / 1000.0
            if dt > 0.0 {
              let dticks = (ticks - managed.last_cpu_ticks).to_double()
              let pct = dticks / clk.to_double() / dt * 100.0
              app.cpu = if pct < 0.0 { 0.0 } else { pct }
            }
          }
          managed.last_cpu_ticks = ticks
          managed.last_cpu_at = now
          if app.max_memory_restart > 0L &&
            app.memory > app.max_memory_restart &&
            app.status == @pm3.status_online {
            // Said here, before the restart, because the restart itself is not
            // evidence of anything: measured, an app over a 20M limit restarted six
            // times in twelve seconds and the log said only
            //
            //     Stopping app:f1 id:0
            //     App [f1:0] exited with code [0] via signal [SIGINT]
            //
            // — a clean exit, twice over, as if the app had chosen to stop. An
            // operator reading that goes looking in the app's own log, where there
            // is nothing, because the limit is ours and not the app's.
            if app.restart_budget_left() {
              daemon_log(
                "App [\{app.name}:\{app.pm_id}] memory \{@pm3.format_size_pm2(app.memory)} over max_memory_restart \{@pm3.format_size_pm2(app.max_memory_restart)}, restarting",
              )
              restart_managed(group, state, managed)
            } else {
              // The budget is spent, so this is an errored app and not a restart.
              // Saying "restarting" and then restarting forever is what the missing
              // check did; saying it and stopping would be a lie in the other
              // direction, because a stop the user did not ask for is not a stop.
              daemon_log(
                "App [\{app.name}:\{app.pm_id}] memory \{@pm3.format_size_pm2(app.memory)} over max_memory_restart \{@pm3.format_size_pm2(app.max_memory_restart)}, and \{app.unstable_restarts} unstable restart(s) reached max_restarts \{app.max_restarts}; not restarting",
              )
              stop_managed(state, managed)
              app.status = @pm3.status_errored
              app.desired_state = @pm3.status_stopped
              state.save()
            }
          }
        }
      }
    }
  }
}

///|
/// `cron_restart`: restart an app in place when its pattern matches.
///
/// Measured on PM2 7.1.3 with `--cron-restart '*/1 * * * *'`: at the minute boundary the pid
/// changes, `restart_time` goes 0 → 1 → 2, the record stays `online` under the same `pm_id`, and
/// an invalid pattern makes `pm2 start` exit 1 without creating a record. This is the same
/// restart a person asks for — same stop with `kill_timeout`, same counter — because a restart
/// is a restart whichever clock asked for it.
///
/// The pattern is evaluated once a second against the same local-time offset rotation uses, and
/// the next fire time is remembered per app so the tick that follows a restart does not fire
/// again for the same minute.
pub async fn run_cron_restart_loop(
  group : @async.TaskGroup[Unit],
  state : DaemonState,
) -> Unit {
  // pm_id -> (the pattern it was computed from, the next fire time in epoch seconds; -1 when
  // nothing is scheduled). Keyed by id because that is what survives an app being restarted.
  let next : Map[Int32, (String, Int64)] = Map([])
  while state.running {
    @async.sleep(1000)
    if !state.running {
      break
    }
    let now = @async.now() / 1000L
    let offset = resolve_tz_offset(state.config.tz, now)
    for _, managed in state.ordered() {
      let id = managed.app.pm_id
      let expr = managed.app.cron_restart
      // An app that is stopped, or that asked for no pattern, has nothing scheduled. Leaving a
      // stale time behind would fire the moment it came back, which is not what the pattern says.
      if expr.length() == 0 || !managed.app.is_online() {
        next.remove(id)
        continue
      }
      let scheduled = match next.get(id) {
        Some((cached, _)) if cached != expr => None
        Some((cached, at)) => Some((cached, at))
        None => None
      }
      let at = match scheduled {
        Some((_, at)) => at
        None => {
          let at = match @pm3.parse_cron(expr) {
            Some(spec) =>
              match @pm3.next_cron_fire(spec, now, offset) {
                Some(t) => t
                None => -1L
              }
            None => -1L
          }
          next.set(id, (expr, at))
          at
        }
      }
      if at > 0L && now >= at {
        // The same door as a manual restart, including the per-app lock: a cron restart racing a
        // `pm3 restart` is two restarts of one app, which is the case the lock exists for.
        let apps : Array[Managed] = [managed]
        lock_apps(apps)
        restart_managed(group, state, managed)
        unlock_apps(apps)
        state.save()
        // Forget the cached time instead of storing "nothing scheduled". Measured with a
        // six-field `*/5 * * * * *`: the app restarted exactly **once** and then sat at
        // `restarts=1` forever, because `-1` is a cache hit for the same pattern and the only
        // thing that cleared it was the app being offline on a later pass — which a restart that
        // completes within the same second never is. PM2 7.1.3 measured over 30s with the same
        // pattern: `restarts` 3, 5, 7. Removing the entry makes the next pass compute the next
        // fire from the current time, which is what a schedule is.
        next.remove(id)
        daemon_log(
          "App [\{managed.app.name}:\{id}] restarted by cron_restart '\{expr}'",
        )
      }
    }
  }
}
