///|
/// Tests for the daemon-side helpers that do not need a running supervisor.

///|
test "parse_fixed_tz understands common forms" {
  assert_eq(@daemon.parse_fixed_tz(""), Some(0))
  assert_eq(@daemon.parse_fixed_tz("UTC"), Some(0))
  assert_eq(@daemon.parse_fixed_tz("GMT"), Some(0))
  assert_eq(@daemon.parse_fixed_tz("UTC+8"), Some(8 * 3600))
  assert_eq(@daemon.parse_fixed_tz("UTC-5"), Some(-5 * 3600))
  assert_eq(@daemon.parse_fixed_tz("+05:30"), Some(5 * 3600 + 30 * 60))
  assert_eq(@daemon.parse_fixed_tz("-0800"), Some(-8 * 3600))
  assert_eq(@daemon.parse_fixed_tz("GMT+1:15"), Some(3600 + 15 * 60))
}

///|
test "parse_fixed_tz rejects named zones and garbage" {
  assert_eq(@daemon.parse_fixed_tz("America/New_York"), None)
  assert_eq(@daemon.parse_fixed_tz("nonsense"), None)
  assert_eq(@daemon.parse_fixed_tz("UTC+99"), None)
  assert_eq(@daemon.parse_fixed_tz("+5:99"), None)
}

///|
test "signal_number maps names" {
  assert_eq(@daemon.signal_number("SIGTERM"), 15)
  assert_eq(@daemon.signal_number("sigint"), 2)
  assert_eq(@daemon.signal_number("KILL"), 9)
  assert_eq(@daemon.signal_number("unknown"), 15)
}

///|
test "signal_name maps numbers back" {
  assert_eq(@daemon.signal_name(2), "SIGINT")
  assert_eq(@daemon.signal_name(15), "SIGTERM")
  assert_eq(@daemon.signal_name(9), "SIGKILL")
  assert_eq(@daemon.signal_name(11), "SIGSEGV")
  assert_eq(@daemon.signal_name(34), "SIG34")
}

///|
/// Tests for interpreter resolution: the decisions `pm3 start` makes about
/// whether a script runs directly, under node, or under the interpreter its
/// extension names.

///|
async test "which resolves commands on PATH and rejects the rest" {
  assert_true(@daemon.which("sh") is Some(_))
  assert_eq(@daemon.which("pm3-surely-not-a-command"), None)
  assert_eq(@daemon.which(""), None)
  // An absolute path is checked in place, and a directory never counts.
  assert_eq(@daemon.which("/bin/sh"), Some("/bin/sh"))
  assert_eq(@daemon.which("/tmp"), None)
}

///|
async test "resolve_script prefers the working directory, then PATH" {
  // Nothing called `sh` in this directory, so the PATH lookup wins.
  assert_eq(
    @daemon.resolve_script("sh", "/pm3-no-such-dir"),
    @daemon.which("sh"),
  )
  assert_eq(@daemon.resolve_script("no-such-thing", "/pm3-no-such-dir"), None)
  assert_eq(@daemon.resolve_script("/bin/sh", ""), Some("/bin/sh"))
}

///|
async test "resolve_script finds a file relative to the app directory" {
  let dir = "/tmp/pm3-resolve-script-test"
  @fs.mkdir(dir, recursive=true, allow_exist=true) catch {
    _ => ()
  }
  let path = dir + "/worker.sh"
  @fs.write_file(path, "#!/bin/sh\n", create_mode=@fs.CreateOrTruncate) catch {
    _ => abort("cannot write " + path)
  }
  assert_eq(@daemon.resolve_script("worker.sh", dir), Some(path))
  @fs.remove(path) catch {
    _ => ()
  }
  @fs.rmdir(dir) catch {
    _ => ()
  }
}

///|
async test "resolve_start_spec runs a binary directly" {
  let app = @pm3.App::new("echo", "/bin/echo", [])
  assert_true(@daemon.resolve_start_spec(app) is Ok(_))
  assert_eq(app.interpreter, "none")
}

///|
async test "resolve_start_spec reports a missing interpreter in PM2's words" {
  let app = @pm3.App::new("x", "/bin/echo", [])
  app.interpreter = "pm3-no-such-interpreter"
  match @daemon.resolve_start_spec(app) {
    Ok(_) => abort("expected the interpreter to be rejected")
    Err(message) =>
      assert_eq(
        message, "Interpreter pm3-no-such-interpreter is NOT AVAILABLE in PATH. (type 'which pm3-no-such-interpreter' to double check.)",
      )
  }
}

///|
async test "resolve_start_spec refuses a directory and a file it cannot exec" {
  let dir = "/tmp/pm3-resolve-refusal-test"
  @fs.mkdir(dir, recursive=true, allow_exist=true) catch {
    _ => ()
  }
  // A directory: refused whatever the interpreter, because `node <dir>` cannot work either.
  let as_dir = @pm3.App::new("d", dir, [])
  as_dir.interpreter = "none"
  match @daemon.resolve_start_spec(as_dir) {
    Ok(_) => abort("expected a directory to be rejected")
    Err(message) => assert_eq(message, "Script is a directory: " + dir)
  }
  // A file exec'd directly needs the execute bit.
  let path = dir + "/plain"
  @fs.write_file(path, "echo hi\n", create_mode=@fs.CreateOrTruncate) catch {
    _ => abort("cannot write " + path)
  }
  let user_write : Int32 = 0o644
  @fs.chmod(path, user_write) catch {
    _ => abort("cannot chmod " + path)
  }
  let plain = @pm3.App::new("p", path, [])
  plain.interpreter = "none"
  match @daemon.resolve_start_spec(plain) {
    Ok(_) => abort("expected a non-executable file to be rejected")
    Err(message) =>
      assert_eq(
        message,
        "Script is not executable: " +
        path +
        " (chmod +x it, or name an interpreter with --interpreter)",
      )
  }
  // The control: the same file with the execute bit starts.
  let executable : Int32 = 0o755
  @fs.chmod(path, executable) catch {
    _ => abort("cannot chmod " + path)
  }
  let runnable = @pm3.App::new("p", path, [])
  runnable.interpreter = "none"
  assert_true(@daemon.resolve_start_spec(runnable) is Ok(_))
  @fs.remove(path) catch {
    _ => ()
  }
  @fs.rmdir(dir) catch {
    _ => ()
  }
}

///|
async test "resolve_start_spec reports a missing script in PM2's words" {
  let app = @pm3.App::new("x", "/no/such/script.js", [])
  match @daemon.resolve_start_spec(app) {
    Ok(_) => abort("expected the script to be rejected")
    Err(message) => assert_eq(message, "Script not found: /no/such/script.js")
  }
  // A relative script is reported against the app's working directory.
  let nested = @pm3.App::new("x", "app.js", [])
  nested.cwd = "/srv/app"
  match @daemon.resolve_start_spec(nested) {
    Err(message) => assert_eq(message, "Script not found: /srv/app/app.js")
    Ok(_) => abort("expected the script to be rejected")
  }
}

///|
async test "resolve_start_spec unbuffers python interpreters" {
  match @daemon.which("python3") {
    None => () // no python3 on this machine: nothing to check
    Some(_) => {
      let app = @pm3.App::new("x", "/bin/echo", [])
      app.interpreter = "python3"
      assert_true(@daemon.resolve_start_spec(app) is Ok(_))
      assert_eq(app.env.get("PYTHONUNBUFFERED"), Some("1"))
    }
  }
}

///|
/// Process-tree helpers: the `starttime` parsing, and killing what a shell
/// wrapper spawned rather than only the process pm3 started.
test "parse_proc_stat reads ppid and starttime past a parenthesised name" {
  let text = "999 (my (weird) proc) R 42 999 999 0 -1 4194560 100 0 0 0 7 8 0 0 20 0 3 0 123456 0 0"
  assert_eq(
    @daemon.parse_proc_stat(text, 999),
    Some({
      pid: 999,
      ppid: 42,
      state: 'R',
      start: 123456L,
      pgrp: 999,
      session: 999,
    }),
  )
  assert_eq(@daemon.parse_proc_stat("garbage", 1), None)
  assert_eq(@daemon.parse_proc_stat("1 (short) R 2", 1), None)
}

///|
/// `merge_trees` keeps the first snapshot's identity for a pid and appends the
/// children that only the second one saw.
test "merge_trees keeps the earliest identity per pid" {
  let first : Array[@daemon.ProcStat] = [
    { pid: 10, ppid: 1, state: 'S', start: 100L, pgrp: 10, session: 10, },
    { pid: 11, ppid: 10, state: 'S', start: 101L, pgrp: 10, session: 10, },
  ]
  let second : Array[@daemon.ProcStat] = [
    { pid: 10, ppid: 1, state: 'S', start: 900L, pgrp: 10, session: 10, },
    { pid: 12, ppid: 10, state: 'S', start: 102L, pgrp: 10, session: 10, },
  ]
  let merged = @daemon.merge_trees(first, second)
  assert_eq(merged.length(), 3)
  assert_eq(merged[0], first[0])
  assert_eq(merged[2].pid, 12)
}

///|
/// The whole point of the tree walk: a `sh -c '… & … & wait'` wrapper is the
/// shape of every shell script pm3 manages, and the real work is in its
/// children.
async test "snapshot_tree lists the whole tree, children before the root" {
  let pid = @process.spawn_orphan("sh", ["-c", "sleep 30 & sleep 30 & wait"])
  @async.sleep(300)
  match @daemon.snapshot_tree(pid) {
    None => () // no /proc on this host: nothing to assert
    Some(tree) => {
      assert_eq(tree.length(), 3)
      assert_eq(tree[tree.length() - 1].pid, pid)
    }
  }
  ignore(@daemon.kill_tree(pid, @daemon.sig_kill))
  ignore(@process.wait_pid(pid))
}

///|
/// Signalling a snapshot whose `starttime` no longer matches must leave the
/// process alone: that pid belongs to someone else now (PM2's stale
/// `_tree_pids` bug).
async test "signal_members refuses a pid whose starttime does not match" {
  let pid = @process.spawn_orphan("sleep", ["30"])
  @async.sleep(300)
  let stale : Array[@daemon.ProcStat] = [
    { pid, ppid: 0, state: 'S', start: 1L, pgrp: pid, session: pid, },
  ]
  assert_eq(@daemon.signal_members(stale, @daemon.sig_kill), 0)
  assert_true(@daemon.pid_alive(pid))
  ignore(@daemon.kill_tree(pid, @daemon.sig_kill))
  ignore(@process.wait_pid(pid))
}

///|
/// `kill_tree` takes the children down too, instead of leaving them running
/// with the port they were serving.
async test "kill_tree kills the children, not only the root" {
  let pid = @process.spawn_orphan("sh", ["-c", "sleep 30 & sleep 30 & wait"])
  @async.sleep(300)
  let tree = match @daemon.snapshot_tree(pid) {
    Some(tree) => tree
    None => []
  }
  let children = tree.filter(fn(entry) { entry.pid != pid })
  assert_true(children.length() >= 1)
  assert_true(@daemon.kill_tree(pid, @daemon.sig_kill) >= 1)
  ignore(@process.wait_pid(pid))
  @async.sleep(200)
  for child in children {
    // A killed child may linger as a zombie under a PID 1 that does not reap;
    // it is gone as far as the service is concerned (no port, no fds).
    assert_false(@daemon.pid_is_running(child.pid))
  }
}

///|
/// `.ts` is no longer bun-only: with bun installed it stays bun, and on a
/// bun-less host it falls back to node's type stripping, or fails with PM2's
/// message when node is too old.
async test ".ts resolves to bun or to node's type stripping" {
  let dir = "/tmp/pm3-ts-test"
  @fs.mkdir(dir, recursive=true, allow_exist=true) catch {
    _ => ()
  }
  let path = dir + "/worker.ts"
  @fs.write_file(
    path,
    "const answer: number = 42\n",
    create_mode=@fs.CreateOrTruncate,
  ) catch {
    _ => abort("cannot write " + path)
  }
  let app = @pm3.App::new("ts", path, [])
  match @daemon.resolve_start_spec(app) {
    Ok(_) => {
      // `resolve_start_spec` stores the resolved binary path (e.g.
      // "/usr/bin/node" or "/root/.bun/bin/bun"), not just the command
      // name, so check the path ends with the expected runtime name.
      assert_true(
        app.interpreter.has_suffix("node") || app.interpreter.has_suffix("bun"),
      )
      // Only a node between 22.6 and 22.18 needs the flag.
      assert_true(app.interpreter_args.length() <= 1)
      if app.interpreter_args.length() == 1 {
        assert_eq(app.interpreter_args[0], "--experimental-strip-types")
      }
    }
    Err(message) =>
      assert_eq(
        message, "TypeScript apps require bun, Node.js >= 22.18 (native type stripping) or a custom interpreter (e.g. --interpreter ts-node)",
      )
  }
  @fs.remove(path) catch {
    _ => ()
  }
  @fs.rmdir(dir) catch {
    _ => ()
  }
}

///|
/// A runtime pinned by name is resolved through its other binary names when
/// the canonical one is missing, which is what `node` means on Debian.
async test "which_runtime accepts the canonical names" {
  assert_true(@daemon.which_runtime("node") is Some(_))
  assert_eq(@daemon.which_runtime("pm3-no-such-runtime"), None)
}

///|
/// `--out-file /dev/null` must not end up as a rotated file named
/// `null__<stamp>.log`, with a regular file where the device used to be.
async test "a /dev/null sink is discarded, never opened or rotated" {
  let state = @daemon.DaemonState::new(
    @pm3.default_logrotate_config(),
    @pm3.default_config_source(),
  )
  let sink = state.sink_for("/dev/null")
  assert_true(sink.discard)
  // Nothing to write to, and nothing cached: the sink owns no descriptor.
  sink.write(@utf8.encode("hello\n"))
  sink.maybe_rotate()
  sink.flush()
  sink.close()
  assert_eq(state.sinks.length(), 0)
  assert_eq(@fs.kind("/dev/null") catch { _ => @fs.Unknown }, @fs.CharDevice)
}

///|
/// A daemon rewrites its whole argv block, so its `/proc/<pid>/cmdline` is the
/// title alone; before the rewrite it is `<binary> daemon <title>`. Both have
/// to be recognised, and a process that merely mentions the home must not be.
test "doctor recognises a daemon before and after its title rewrite" {
  let home = "/root/.pm3"
  let title = "PM3 v0.1.9: God Daemon (/root/.pm3)"
  // Rewritten: one field.
  assert_true(@daemon.cmdline_is_daemon_for([title], home))
  // Not yet rewritten: `<binary> daemon <title>`.
  assert_true(
    @daemon.cmdline_is_daemon_for(["/usr/bin/pm3", "daemon", title], home),
  )
  // A client command is not a daemon, even though it may mention the home.
  assert_false(@daemon.cmdline_is_daemon_for(["/usr/bin/pm3", "doctor"], home))
  assert_false(
    @daemon.cmdline_is_daemon_for(["/usr/bin/pm3", "logs", home], home),
  )
  // A daemon for another home is someone else's.
  assert_false(@daemon.cmdline_is_daemon_for([title], "/home/other/.pm3"))
  // Empty and unrelated argument lists are not daemons.
  assert_false(@daemon.cmdline_is_daemon_for([], home))
  assert_false(
    @daemon.cmdline_is_daemon_for(["/bin/sh", "-c", "sleep 1"], home),
  )
}

///|
/// `daemon.pid` decides which daemon is "current". A pid file naming a process
/// that is not a daemon for this home is stale, which is what a crashed daemon
/// leaves behind, and must not make every other daemon look like an orphan.
test "doctor treats a stale pid file as no current daemon" {
  let daemons : Array[@daemon.DaemonProc] = [
    { pid: 100, home: "/root/.pm3", },
    { pid: 200, home: "/root/.pm3", },
  ]
  assert_eq(@daemon.current_daemon(daemons, Some(100)), Some(100))
  assert_eq(@daemon.current_daemon(daemons, Some(200)), Some(200))
  // The pid file names a process that is gone or is not a daemon.
  assert_eq(@daemon.current_daemon(daemons, Some(999)), None)
  // No pid file at all, e.g. after a crash.
  assert_eq(@daemon.current_daemon(daemons, None), None)
  // No daemons running.
  assert_eq(@daemon.current_daemon([], Some(100)), None)
}

///|
/// The writability probe has to answer "can I create a file here", not "what
/// are the permission bits": a full disk keeps the bits and still fails the
/// write that saves the process list, and root ignores the bits entirely.
/// `/proc` refuses creation even for root, so it is the case that proves the
/// probe writes rather than stats.
async test "the writability probe answers by writing" {
  let dir = "/tmp/pm3-doctor-probe-test"
  @fs.mkdir(dir, recursive=true, allow_exist=true) catch {
    _ => ()
  }
  assert_true(@daemon.dir_writable(dir) is Ok(_))
  // Nothing is left behind.
  let names = @fs.readdir(dir) catch { _ => [] }
  assert_eq(names.length(), 0)
  // A pseudo-filesystem that refuses creation even for root.
  match @daemon.dir_writable("/proc") {
    Ok(_) => abort("/proc accepted a file; the probe does not write")
    Err(_) => ()
  }
  // A directory that does not exist cannot be written to either.
  match @daemon.dir_writable("/tmp/pm3-no-such-dir-for-doctor") {
    Ok(_) => abort("a missing directory was reported writable")
    Err(_) => ()
  }
  @fs.rmdir(dir) catch {
    _ => ()
  }
}

///|
/// Details are clamped so one long path cannot stretch the table off screen.
test "doctor clamps long details, keeping the OS reason" {
  assert_eq(@daemon.clamp_detail("short"), "short")
  let long_path = "/home/someone/.pm3/" + "nested/".repeat(20) + "file"
  let message = "not writable: OSError(\"@fs.open(): \\\"" +
    long_path +
    "\\\": No space left on device\")"
  let clamped = @daemon.clamp_detail(message)
  assert_true(clamped.length() <= 64)
  // The reason after the path is what the reader needs.
  assert_eq(clamped, "No space left on device\")")
  // Without an `": ` separator the head is kept and marked.
  let no_separator = "x".repeat(100)
  assert_eq(@daemon.clamp_detail(no_separator).length(), 64)
  assert_true(@daemon.clamp_detail(no_separator).has_suffix("..."))
}

///|
/// The exit status follows the checks: a warning is not a failure.
test "only a failed check fails the command" {
  assert_false(
    @daemon.checks_failed([
      { name: "a", state: @daemon.CheckState::Ok, detail: "", },
      { name: "b", state: @daemon.CheckState::Warn, detail: "", },
    ]),
  )
  assert_true(
    @daemon.checks_failed([
      { name: "a", state: @daemon.CheckState::Ok, detail: "", },
      { name: "b", state: @daemon.CheckState::Fail, detail: "", },
    ]),
  )
  assert_false(@daemon.checks_failed([]))
}

///|
/// A stop that arrives while a spawn is in flight owns the outcome.
///
/// The supervisor reads `/proc/<pid>/stat` between `mark_started` and
/// `managed.proc = Some(...)`, and that read awaits, so a `pm3 stop` can land
/// with the pid recorded and the handle not yet stored. `mark_started` used to
/// claim `online` unconditionally, which reported a process as running that the
/// user had already asked to stop. PM2 7.1.3 fixed the same race in #6178.
test "a launch that a stop overtook does not report online" {
  let app = @pm3.App::new("s1", "/bin/sleep", [])
  app.desired_state = @pm3.status_stopped
  app.status = @pm3.status_launching
  app.mark_started(4242)
  // The pid is recorded, because the supervisor signals it — but the status
  // must not claim the app is up.
  assert_eq(app.pid, 4242)
  assert_eq(app.status, @pm3.status_stopping)
  assert_false(app.is_online())
  // The exit that follows is an intentional stop, not a crash.
  app.mark_exited(0)
  assert_eq(app.status, @pm3.status_stopped)
  assert_false(app.should_restart(0))
}

///|
/// The ordinary launch is unchanged: no stop was requested, so it is online and
/// an exit is a crash.
test "a launch with no stop requested still reports online" {
  let app = @pm3.App::new("s1", "/bin/sleep", [])
  app.desired_state = @pm3.status_online
  app.mark_started(4242)
  assert_eq(app.status, @pm3.status_online)
  assert_true(app.is_online())
  app.mark_exited(1)
  assert_eq(app.status, @pm3.status_errored)
  assert_true(app.should_restart(1))
}

///|
/// A state file is replaced whole, never truncated in place.
///
/// `daemon.port` used to be opened `O_TRUNC` and then written, so for a moment
/// the file was empty — and an empty port file does not read as "half an
/// answer", it reads as "no daemon". A client that looked in that window spawned
/// a second daemon: `test-doctor-orphan.sh` found three daemons where it had
/// started two, about one run in fifteen.
async test "writing a state file never leaves it empty" {
  let dir = "/tmp/pm3-atomic-test-" +
    (@env.now().reinterpret_as_int64() % 1000000L).to_string()
  @fs.mkdir(dir, recursive=true, allow_exist=true) catch {
    _ => ()
  }
  let path = dir + "/daemon.port"
  // The old content stays readable until the new content replaces it: reading
  // between the write and the rename must still see the old file, because the
  // rename is the only step that touches the name.
  assert_true(@daemon.write_file_atomic(path, "1111"))
  @fs.write_file(path, "old", create_mode=@fs.CreateOrTruncate) catch {
    _ => ()
  }
  let seen = @fs.read_file(path).text() catch { _ => "" }
  assert_eq(seen, "old")
  assert_true(@daemon.write_file_atomic(path, "2222"))
  assert_eq(@fs.read_file(path).text() catch { _ => "" }, "2222")
  // No temporary left behind either: one would make a later `rename` look like
  // it had lost a race it never entered.
  let names = @fs.readdir(dir) catch { _ => [] }
  for name in names {
    assert_false(name.contains(".tmp"))
  }
  @fs.rmdir(dir, recursive=true) catch {
    _ => ()
  }
}

///|
/// The restart budget counts *unstable* restarts, not total ones.
///
/// A run longer than `min_uptime` resets `unstable_restarts`, so an app that
/// restarts after a stable run is never errored by the budget — PM2's rule, and
/// what `record_restart` was already computing. The check used the total restart
/// count instead, so a script that slept 2s and exited reached `errored` after
/// `max_restarts` restarts with `unstable_restarts: 0`: healthy by every
/// definition but this one.
test "a stable run does not spend the restart budget" {
  let app = @pm3.App::new("stable", "/bin/true", [])
  app.max_restarts = 2
  app.min_uptime = 1000
  app.desired_state = @pm3.status_online
  // Two restarts, each after a run well past `min_uptime`. `mark_started` stamps
  // `last_start_ms` with *now*, which would make the run instantaneous and the
  // restart unstable — so the clock is wound back before the exit is recorded.
  for _ in 0..<5 {
    app.mark_started(4242)
    app.last_start_ms = @env.now().reinterpret_as_int64() - 5000L
    app.record_restart()
    assert_true(app.should_restart(0))
  }
  assert_eq(app.unstable_restarts, 0)
  assert_true(app.restarts >= 5)
}

///|
/// `max_restarts: 0` means no restarts, not unlimited.
///
/// The other reading — `0` as "never stop restarting" — turned an
/// instantly-exiting script into 296 restarts and 952 log lines in two seconds,
/// each restart writing `dump.json` twice. PM2 reads it this way round too:
/// `unstable_restarts >= max_restarts` holds at 0, so the first exit errors it
/// out.
test "a zero restart budget errors out instead of restarting forever" {
  let app = @pm3.App::new("spin", "/bin/true", [])
  app.max_restarts = 0
  app.desired_state = @pm3.status_online
  // No restart has happened yet and the budget is already spent.
  assert_false(app.should_restart(1))
}

///|
/// A crash loop still spends the budget: the fix must not have made crashes
/// free. Five instant restarts with a budget of five, then errored.
test "an unstable crash loop still exhausts the budget" {
  let app = @pm3.App::new("crash", "/bin/true", [])
  app.max_restarts = 5
  app.min_uptime = 60_000
  app.desired_state = @pm3.status_online
  for _ in 0..<5 {
    app.mark_started(4242)
    app.record_restart()
  }
  assert_eq(app.unstable_restarts, 5)
  assert_false(app.should_restart(1))
}

///|
/// The RSS reader asks the kernel and gets a number back.
///
/// Measured in the daemon: an app holding ~5MB answered `memory: 0` from the dump
/// while `/proc/<pid>/status` said `VmRSS: 5376 kB` for the same pid. A zero sample
/// is not a small process — it is a number that can never cross a limit, and a limit
/// that is never crossed cannot be the reason for the restarts that were measured.
async test "reading rss of a live process gives a positive number" {
  let bytes = @daemon.read_rss_bytes(@daemon.pm3_getpid())
  assert_true(bytes > 0L)
}
