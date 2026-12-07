///|
/// The state directory: its layout, and the rule each file in it follows.
///
/// Everything the daemon publishes lives in `PM3_HOME`, and each file has a
/// different job, so each one is written a different way. They are written down
/// together because the write rules are not interchangeable: two of the bugs in
/// this history came from copying the mechanism of a neighbouring file without
/// the reason for it, and five more from never asking which rule applied at all.
///
/// The modes are one rule, not five exceptions: directories are `0700`, files are
/// `0600`. Directories keep the execute bit because they have to be traversable.
/// Inside a `0700` home the modes change nothing, which is the point — the
/// permissions that matter are the ones on the *copy* (`tar`, a backup, an image
/// layer), because modes travel with the copy while the directory's `0700` does
/// not follow it. An app's stdout is where a startup banner prints its connection
/// string, and `dump.json` carries each app's `env` verbatim.
///
/// `daemon.port`, `daemon.pid` — written once by the daemon at startup, read by
/// every client. Atomic (`write_file_atomic`: temp, then rename), because
/// `O_TRUNC` leaves an empty file behind and an empty port file does not read as
/// a half-written answer, it reads as "no daemon" — the client then spawns a
/// second one. Measured before the fix: three daemons from two starts, about one
/// run in fifteen.
///
/// `daemon.token` — atomic, and `0600`. The credential is the state directory
/// (`0700`); the token is what keeps the port from being one, for the copy of the
/// directory whose modes did not survive. It is *adopted* when present rather
/// than regenerated, because it belongs to the directory and not to one daemon
/// process: regenerating it looked right until two daemons for one home each
/// wrote their own, and the survivor refused every client the moment the other
/// one was killed.
///
/// `daemon.lock` — deliberately *not* atomic, and the only file here that is not.
/// Its job is exclusion, so it is created with `CreateNew`: exactly one of two
/// racing clients gets the name. Create-temp-then-rename would clobber a live
/// lock instead of losing to it, which removes the mutex rather than making it
/// safe. What *is* judged carefully is its content: the gap between `CreateNew`
/// and the write of the pid is empty-file time, and an empty lock is judged by
/// its mtime age, not by retrying a fixed number of times.
///
/// `dump.json` — the process list, `env` included. `pm3.log` and `logs/*.log` are
/// the rotation policy's business, not the daemon's; they are `0600` like the rest
/// because the rule has no per-file exceptions.
///
/// The rotated archive follows the same shape for the same reason: the bytes go to
/// `<log>.log.gz.tmp` and the `.gz` name appears by rename, so a file carrying the
/// archive's name is an archive. Measured before this: a daemon frozen mid-stream
/// left a 556KB `.gz` that `gzip -t` rejects, and `prune` counted it as one of
/// `retain` — a partial file pushing a good archive out of the window it was born
/// in. A `.gz.tmp` under `logs/` is abandoned by definition (the encoder that owned
/// it died with its process), so `sweep_compress_temps` removes it at startup,
/// before any app runs and can start a new one.

///|
/// Ensure the pm3 home and log directories exist.
async fn ensure_dirs() -> Unit {
  // `0700` from the first syscall, not fixed afterwards: a directory that is
  // briefly `0755` is a directory another user can list, and a copy taken in
  // that window keeps the mode.
  @fs.mkdir(
    @pm3.pm3_state_dir(),
    recursive=true,
    allow_exist=true,
    permission=0o700,
  ) catch {
    _ => ()
  }
  @fs.mkdir(
    @pm3.pm3_log_dir(),
    recursive=true,
    allow_exist=true,
    permission=0o700,
  ) catch {
    _ => ()
  }
}

///|
/// Write `text` so that a reader sees either the old file or the new one.
///
/// `@fs.write_file` opens with `O_TRUNC` and then writes, so between those two
/// steps the file is empty. For `daemon.port` that empty file is not a partial
/// answer — it is the answer "no daemon", and a client that reads it in that
/// window spawns a second daemon. The write goes to `<path>.tmp` and is renamed
/// over, which is atomic within a directory, so a reader only ever sees a whole
/// file. `permission` is applied to the temporary file before the rename, so the
/// final name is never briefly world-readable.
///
/// Not used for `daemon.lock`: see the note above on why that one is the
/// exception.

///|
/// A counter behind the temporary name, so that two writers in the same daemon cannot
/// share one.
///
/// `dump.json` has more than one: `stop_managed` saves when an app stops, `supervise`
/// saves when one starts or exits, the monitor saves before a memory restart — and every
/// `@fs.write_file` and `@fs.rename` below is an await point, so they interleave. With a
/// fixed `<path>.tmp` the second writer truncates the file the first is about to rename,
/// and the rename then publishes an empty or half-written dump. Measured over 548 000
/// reads while the daemon was saving: 36 709 saw a 0-byte `dump.json` (6.7%).
let temp_seq : Ref[Int32] = Ref(0)

///|
pub async fn write_file_atomic(
  path : String,
  text : String,
  permission~ : Int32 = 0o600,
) -> Bool {
  temp_seq.val = temp_seq.val + 1
  let temp = "\{path}.tmp.\{pm3_getpid()}.\{temp_seq.val}"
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
  // Answered rather than swallowed: a caller whose file is the process list has to be able to
  // say that the copy on disk is stale.
  written
}
