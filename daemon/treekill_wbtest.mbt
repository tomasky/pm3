///|
/// The identity a signal rests on: a pid plus the kernel's `starttime`.
///
/// `kill_tree` and the stop path signal a recorded pid only while this holds. PM2 did not have the
/// check (`stale _tree_pids`, 7.0.0–7.0.4, SIGKILLed unrelated processes after a restart), and
/// pm3's `resurrect` and `stop` both depend on it. `daemon_test.mbt` covers `signal_members`
/// refusing a mismatched member and `parse_proc_stat` past a parenthesised name; what was missing
/// is the guard itself, which is one comparison and the three ways a record can fail it.
async test "a pid whose start time changed is not ours to signal" {
  // This process: it exists, and its start time is readable.
  let me = pm3_getpid()
  // No `/proc` on this host (macOS): there is no start time to compare, so there is nothing to
  // assert. The rest of the suite has the same shape.
  let stat = match read_proc_stat(me) {
    Some(stat) => stat
    None => return
  }
  assert_true(pid_is(me, stat.start))
  // The recycled case — the one PM2 got wrong: the number exists, its owner does not.
  assert_false(pid_is(me, stat.start + 1L))
  // A record written before start times were kept, and a pid that is gone or impossible.
  assert_false(pid_is(me, 0L))
  assert_false(pid_is(1_000_000_000, stat.start))
  assert_false(pid_is(0, stat.start))
}
