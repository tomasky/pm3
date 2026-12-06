///|
/// POSIX shims implemented in `stub.c`.

///|
/// Detach from the controlling terminal / create a new session.
pub extern "C" fn pm3_setsid() -> Int32 = "pm3_setsid"

///|
/// The daemon's own process id.
pub extern "C" fn pm3_getpid() -> Int32 = "pm3_getpid"

///|
/// `kill(2)`. Returns 0 on success, -1 on error.
pub extern "C" fn pm3_kill(pid : Int32, sig : Int32) -> Int32 = "pm3_kill"

///|
/// Non-zero when `pid` refers to a live process.
pub extern "C" fn pm3_pid_alive(pid : Int32) -> Int32 = "pm3_pid_alive"

///|
/// Seconds east of UTC for the system timezone at `epoch_secs`.
pub extern "C" fn pm3_local_offset(epoch_secs : Int64) -> Int32 = "pm3_local_offset"

///|
/// Memory page size, used to translate `/proc/<pid>/statm`.
pub extern "C" fn pm3_pagesize() -> Int32 = "pm3_pagesize"

///|
/// `uname(2)` machine class: 1 x86-64, 2 aarch64, 3 32-bit ARM, 4 ia32,
/// 5 ppc64, 6 s390x, 7 riscv64, 0 anything else.
pub extern "C" fn pm3_uname_machine() -> Int32 = "pm3_uname_machine"

///|
/// `sysconf(_SC_CLK_TCK)`, used to translate CPU tick counts to seconds.
pub extern "C" fn pm3_clk_tck() -> Int32 = "pm3_clk_tck"

///|
/// Rename the process the way PM2 renames its God daemon: the title replaces
/// argv in the memory `ps` reads, so the daemon shows up as
/// `PM3 v0.1.6: God Daemon (/home/me/.pm3)` instead of the binary path.
/// No-op on platforms without a portable way to rewrite argv.
#borrow(title)
pub extern "C" fn pm3_set_process_title(title : Bytes) -> Unit = "pm3_set_process_title"

///|
/// Point the daemon's stderr (fd 2) at `path`. The client opened `pm3.log`
/// there when it spawned the daemon, so rotating that file has to move the
/// descriptor to the fresh one.
#borrow(path)
pub extern "C" fn pm3_reopen_stderr(path : Bytes) -> Unit = "pm3_reopen_stderr"

///|
/// Signal numbers, as understood by `kill(2)`.
pub let sig_term : Int32 = 15

///|
pub let sig_kill : Int32 = 9

///|
pub let sig_int : Int32 = 2

///|
pub let sig_hup : Int32 = 1

///|
/// Map a signal name from the process configuration to a number.
pub fn signal_number(name : String) -> Int32 {
  match name.trim().to_upper().to_owned() {
    "SIGTERM" | "TERM" | "15" => sig_term
    "SIGKILL" | "KILL" | "9" => sig_kill
    "SIGINT" | "INT" | "2" => sig_int
    "SIGHUP" | "HUP" | "1" => sig_hup
    _ => sig_term
  }
}

///|
/// Map a signal number back to its name, for the daemon log's exit line.
pub fn signal_name(sig : Int32) -> String {
  match sig {
    1 => "SIGHUP"
    2 => "SIGINT"
    3 => "SIGQUIT"
    4 => "SIGILL"
    5 => "SIGTRAP"
    6 => "SIGABRT"
    7 => "SIGBUS"
    8 => "SIGFPE"
    9 => "SIGKILL"
    10 => "SIGUSR1"
    11 => "SIGSEGV"
    12 => "SIGUSR2"
    13 => "SIGPIPE"
    14 => "SIGALRM"
    15 => "SIGTERM"
    16 => "SIGSTKFLT"
    17 => "SIGCHLD"
    18 => "SIGCONT"
    19 => "SIGSTOP"
    20 => "SIGTSTP"
    21 => "SIGTTIN"
    22 => "SIGTTOU"
    23 => "SIGURG"
    24 => "SIGXCPU"
    25 => "SIGXFSZ"
    26 => "SIGVTALRM"
    27 => "SIGPROF"
    28 => "SIGWINCH"
    29 => "SIGIO"
    30 => "SIGPWR"
    31 => "SIGSYS"
    _ => "SIG\{sig}"
  }
}

///|
/// Whether `pid` is alive.
pub fn pid_alive(pid : Int32) -> Bool {
  pid > 0 && pm3_pid_alive(pid) != 0
}

///|
/// Send a signal, ignoring failures.
pub fn send_signal(pid : Int32, sig : Int32) -> Unit {
  if pid > 0 {
    ignore(pm3_kill(pid, sig))
  }
}

///|
/// Become the subreaper for this process tree: a process that loses its parent under
/// this daemon is reparented here rather than to pid 1.
///
/// Measured: a worker whose root exited came back with `ppid` equal to the
/// subreaper's pid. That matters twice — it is what makes an app's orphans visible
/// at all, and it is what makes them ours to reap. A non-zero answer means the
/// kernel refused (`EINVAL` on a kernel without the flag), and the daemon reports
/// the mode instead of pretending.
pub extern "C" fn pm3_prctl_set_child_subreaper() -> Int32 = "pm3_prctl_set_child_subreaper"

///|
/// Reap one child by pid, without blocking. Answers `1` when it reaped, `0` when
/// that pid is not reapable, `-1` on other errors.
///
/// By pid and not `-1`: measured, a blind `waitpid(-1, WNOHANG)` collected a child
/// that exited 42 and left its own waiter with `ECHILD`, which in the daemon means a
/// supervisor reports a crash it never saw. This is only called for a pid `/proc`
/// says is our zombie and no supervisor owns.
pub extern "C" fn pm3_reap_pid(pid : Int32) -> Int32 = "pm3_reap_pid"

///|
/// The permission bits of `path`, or `None` when it cannot be stated.
///
/// Read from `stat(2)` rather than a MoonBit file API because the question is about
/// *someone else's* file: whether a `daemon.token` found on disk is the one this daemon
/// writes (`0600`, owned by us) or one another local user left there.
pub fn file_mode(path : String) -> Int32? {
  let mode = pm3_file_mode(@utf8.encode(path))
  if mode < 0 {
    None
  } else {
    Some(mode)
  }
}

///|
/// The owner uid of `path`, or `None` when it cannot be stated.
pub fn file_uid(path : String) -> Int32? {
  let uid = pm3_file_uid(@utf8.encode(path))
  if uid < 0 {
    None
  } else {
    Some(uid)
  }
}

///|
/// Effective uid of this process.
pub fn effective_uid() -> Int32 {
  pm3_geteuid()
}

///|
#borrow(path)
pub extern "C" fn pm3_file_mode(path : Bytes) -> Int32 = "pm3_file_mode"

///|
#borrow(path)
pub extern "C" fn pm3_file_uid(path : Bytes) -> Int32 = "pm3_file_uid"

///|
pub extern "C" fn pm3_geteuid() -> Int32 = "pm3_geteuid"

///|
/// Whether the file at `path` is a symlink, and remove it when it is.
///
/// A managed log is opened by path on every rotation and `open(2)` follows a symlink. Measured,
/// with a `logs/` other users could write, a planted `a-out.log -> <someone else's file>` took
/// the app's output into that file. The link is removed before the open, so the file is this
/// daemon's own again.
///
/// `O_NOFOLLOW` would do the same thing at the open itself, and is not reachable from here: the
/// file API takes a path, not a descriptor. It is applied only to the paths pm3 builds itself; a
/// user who points `--out-log` at a link on purpose keeps it, and `is_symlink` lets the daemon
/// say so instead of silently following it.
pub fn remove_symlink(path : String) -> Bool {
  pm3_remove_symlink(@utf8.encode(path)) == 1
}

///|
/// The owner of the symlink itself, or `None` when `path` is not one.
///
/// `file_uid` uses `stat`, which follows the link and answers the *target's* owner; that made a
/// link planted by another user look like this daemon's own whenever the target was owned by
/// this user.
pub fn symlink_uid(path : String) -> Int32? {
  let uid = pm3_link_uid(@utf8.encode(path))
  if uid < 0 {
    None
  } else {
    Some(uid)
  }
}

///|
/// Whether `path` is a symlink, without touching it.
pub fn is_symlink(path : String) -> Bool {
  pm3_is_symlink(@utf8.encode(path)) == 1
}

///|
#borrow(path)
pub extern "C" fn pm3_remove_symlink(path : Bytes) -> Int32 = "pm3_remove_symlink"

///|
#borrow(path)
pub extern "C" fn pm3_is_symlink(path : Bytes) -> Int32 = "pm3_is_symlink"

///|
#borrow(path)
pub extern "C" fn pm3_link_uid(path : Bytes) -> Int32 = "pm3_link_uid"
