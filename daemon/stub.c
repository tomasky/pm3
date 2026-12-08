/*
 * Small POSIX shims for the pm3 daemon.
 *
 * Everything here is a thin wrapper over libc; the daemon uses it for
 * process-group detaching, liveness probes, timezone offsets and machine
 * detection.
 */

#define _GNU_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <moonbit.h>
#include <signal.h>
#include <stdint.h>
#include <string.h>
#if defined(__linux__)
#include <sys/prctl.h>
#endif
#include <sys/stat.h>
#include <sys/wait.h>
#include <sys/utsname.h>
#include <time.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <crt_externs.h>
#else
/* glibc and musl both expose the original argv[0] under this name. */
extern char *program_invocation_name;
extern char **environ;
#endif

MOONBIT_FFI_EXPORT
int32_t pm3_pagesize(void) {
  return (int32_t)sysconf(_SC_PAGESIZE);
}

MOONBIT_FFI_EXPORT
int32_t pm3_clk_tck(void) {
  return (int32_t)sysconf(_SC_CLK_TCK);
}

MOONBIT_FFI_EXPORT
int32_t pm3_setsid(void) {
  return (int32_t)setsid();
}

MOONBIT_FFI_EXPORT
int32_t pm3_getpid(void) {
  return (int32_t)getpid();
}

/*
 * Become the subreaper for this process tree: a process that loses its parent
 * underneath us is reparented to us instead of to pid 1. That is what makes an
 * app's orphans visible — measured, a worker whose root exited came back with
 * `ppid == <our pid>` — and it is also what makes them our job to reap.
 *
 * Refuses on a kernel without `PR_SET_CHILD_SUBREAPER`, which answers `EINVAL`;
 * the caller reports the mode rather than pretending.
 */
#if defined(__linux__)
MOONBIT_FFI_EXPORT
int32_t pm3_prctl_set_child_subreaper(void) {
  return (int32_t)prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0);
}
#else
/*
 * Not Linux: there is no `PR_SET_CHILD_SUBREAPER`, so there is nothing to ask for. The same
 * symbol exists with the same signature and answers `ENOTSUP`, and the caller already reports
 * the mode it got rather than pretending — measured on macOS, the build failed here instead:
 *
 *   daemon/stub.c:17:10: fatal error: 'sys/prctl.h' file not found
 *
 * which is a missing header on a platform this project says it supports, not a missing feature.
 */
MOONBIT_FFI_EXPORT
int32_t pm3_prctl_set_child_subreaper(void) {
  errno = ENOTSUP;
  return -1;
}
#endif

/*
 * Reap one child, by pid, without blocking. `waitpid(-1, …)` would also collect
 * the exit status of a process a supervisor is waiting for — measured: a blind
 * reaper took a child that exited 42, and its waiter was left with `ECHILD`.
 * A pid is only ever reaped here after `/proc` said that pid is our zombie and
 * that no supervisor owns it.
 *
 * Answers 1 when it reaped, 0 when the pid is not reapable (or not ours), -1 on
 * other errors.
 */
MOONBIT_FFI_EXPORT
int32_t pm3_reap_pid(int32_t pid) {
  int status;
  pid_t ret = waitpid((pid_t)pid, &status, WNOHANG);
  if (ret == (pid_t)pid)
    return 1;
  if (ret == 0)
    return 0;
  return -1;
}

MOONBIT_FFI_EXPORT
int32_t pm3_kill(int32_t pid, int32_t sig) {
  return (int32_t)kill((pid_t)pid, sig);
}

/* Return non-zero when `pid` exists and we may signal it. */
MOONBIT_FFI_EXPORT
int32_t pm3_pid_alive(int32_t pid) {
  if (pid <= 0) {
    return 0;
  }
  if (kill((pid_t)pid, 0) == 0) {
    return 1;
  }
  /* EPERM means the process exists but belongs to another user. */
  return errno == EPERM ? 1 : 0;
}

/* Seconds east of UTC for the system timezone at `epoch_secs`. */
MOONBIT_FFI_EXPORT
int32_t pm3_local_offset(int64_t epoch_secs) {
  time_t t = (time_t)epoch_secs;
  struct tm tm;
  if (localtime_r(&t, &tm) == NULL) {
    return 0;
  }
  return (int32_t)tm.tm_gmtoff;
}

/* The `uname(2)` machine, classified the way Node names `process.arch`
 * (what PM2 prints as "Current arch" in its daemon banner). */
MOONBIT_FFI_EXPORT
int32_t pm3_uname_machine(void) {
  struct utsname u;
  if (uname(&u) != 0) {
    return 0;
  }
  if (strcmp(u.machine, "x86_64") == 0 || strcmp(u.machine, "amd64") == 0) {
    return 1;
  }
  if (strcmp(u.machine, "aarch64") == 0 || strcmp(u.machine, "arm64") == 0) {
    return 2;
  }
  if (strncmp(u.machine, "armv", 4) == 0 || strcmp(u.machine, "arm") == 0) {
    return 3;
  }
  if (strcmp(u.machine, "i386") == 0 || strcmp(u.machine, "i686") == 0) {
    return 4;
  }
  if (strncmp(u.machine, "ppc64", 5) == 0) {
    return 5;
  }
  if (strcmp(u.machine, "s390x") == 0) {
    return 6;
  }
  if (strncmp(u.machine, "riscv64", 7) == 0) {
    return 7;
  }
  return 0;
}

/* Rewrite this process's command line so `ps` shows `title`.
 *
 * The kernel renders the visible command line from the argv strings it copied
 * onto the stack at exec, so a process renames itself by overwriting that
 * memory in place — the same trick libuv performs for Node's `process.title`,
 * which is how PM2's `God Daemon` title reaches `ps`. We copy the title over
 * argv[0] and NUL-fill the rest of the argument block, stopping right before
 * the first environment string so `environ` stays intact. A title that does
 * not fit the original argument block is truncated. */
MOONBIT_FFI_EXPORT
void pm3_set_process_title(moonbit_bytes_t title) {
#if defined(__linux__) || defined(__APPLE__)
  int32_t len = Moonbit_array_length(title);
#if defined(__APPLE__)
  char *start = (*_NSGetArgv())[0];
  char **env = *_NSGetEnviron();
#else
  char *start = program_invocation_name;
  char **env = environ;
#endif
  if (start == NULL || len <= 0) {
    return;
  }
  uintptr_t limit = 0;
  for (char **e = env; e != NULL && *e != NULL; e++) {
    uintptr_t addr = (uintptr_t)*e;
    if (addr > (uintptr_t)start && (limit == 0 || addr < limit)) {
      limit = addr;
    }
  }
  if (limit == 0) {
    return;
  }
  size_t avail = (size_t)(limit - (uintptr_t)start);
  size_t n = (size_t)len < avail ? (size_t)len : avail - 1;
  memcpy(start, (const char *)title, n);
  memset(start + n, 0, avail - n);
#else
  (void)title;
#endif
}

/* Point fd 2 at `path`, so the daemon's stderr follows its log across a
 * rotation. The client that spawned the daemon opened `pm3.log` on that
 * descriptor; rotating renames the file, and this reopens the fresh one. */
MOONBIT_FFI_EXPORT
void pm3_reopen_stderr(moonbit_bytes_t path) {
  int fd = open((const char *)path, O_WRONLY | O_APPEND | O_CREAT, 0644);
  if (fd < 0) {
    return;
  }
  if (fd != STDERR_FILENO) {
    dup2(fd, STDERR_FILENO);
    close(fd);
  }
}

/* Permission bits of `path`, or -1 when it cannot be stated.
 *
 * The daemon needs this to tell a `daemon.token` it wrote (`0600`) from one that was put
 * there by someone else: a token file the whole machine can read is a token the whole
 * machine knows, and adopting it hands the daemon to whoever wrote it. Measured, a
 * world-writable state directory let a second user replace the file with a `0644` one
 * between two daemon starts, and the next daemon adopted it. */
MOONBIT_FFI_EXPORT
int32_t pm3_file_mode(unsigned char *path) {
  struct stat st;
  if (stat((const char *)path, &st) != 0) {
    return -1;
  }
  return (int32_t)(st.st_mode & 07777);
}

/* Owner uid of `path`, or -1 when it cannot be stated. */
MOONBIT_FFI_EXPORT
int32_t pm3_file_uid(unsigned char *path) {
  struct stat st;
  if (stat((const char *)path, &st) != 0) {
    return -1;
  }
  return (int32_t)st.st_uid;
}

/* The daemon's effective uid: the owner a token file has to have to be ours. */
MOONBIT_FFI_EXPORT
int32_t pm3_geteuid(void) {
  return (int32_t)geteuid();
}

/* Remove `path` when it is a symlink, and answer 1 when one was removed.
 *
 * A managed log is opened by path on every rotation, and `open(2)` follows a symlink: measured,
 * with a state directory other users could reach and a `logs/` they could write, a planted
 * `a-out.log -> /root/authorized_keys` took the app's output into that file. Removing the link
 * before opening makes the file this daemon's own again; the alternative, `O_NOFOLLOW`, would
 * also refuse a symlink a user placed on purpose, so it is only the managed paths that get this
 * treatment. Returns 0 for "not a symlink", -1 when lstat failed. */
MOONBIT_FFI_EXPORT
int32_t pm3_remove_symlink(unsigned char *path) {
  struct stat st;
  if (lstat((const char *)path, &st) != 0) {
    return -1;
  }
  if (!S_ISLNK(st.st_mode)) {
    return 0;
  }
  return unlink((const char *)path) == 0 ? 1 : -1;
}

/* Whether `path` is a symlink: 1 or 0, -1 when lstat failed. */
MOONBIT_FFI_EXPORT
int32_t pm3_is_symlink(unsigned char *path) {
  struct stat st;
  if (lstat((const char *)path, &st) != 0) {
    return -1;
  }
  return S_ISLNK(st.st_mode) ? 1 : 0;
}

/* Owner of the link itself, or -1 when `path` is not a symlink.
 *
 * `stat` follows the link, so `pm3_file_uid` answers the *target's* owner — which made a link
 * planted by another user look like this daemon's own when the target was root-owned. `lstat`
 * is what names the account that created the link. */
MOONBIT_FFI_EXPORT
int32_t pm3_link_uid(unsigned char *path) {
  struct stat st;
  if (lstat((const char *)path, &st) != 0 || !S_ISLNK(st.st_mode)) {
    return -1;
  }
  return (int32_t)st.st_uid;
}
