/* Linux-only qualification shim, never linked into the application.
   LD_PRELOAD plus EIO_BACKEND=posix intercepts actual libc persistence calls.
   An external arm file enables one matching interception before or after the
   syscall. A .fired marker proves the boundary was reached. The pause and
   pause-error actions wait for a .release file alongside the arm file. The
   pause-twice and pause-then-error actions also wait for .second.release at
   twice the selected occurrence, or at a separately configured second
   boundary after the first pause is released. This models an in-flight
   operation, error return, or process exit. */
#define _GNU_SOURCE
#define _FILE_OFFSET_BITS 64
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

static const char *arm_path, *match_path, *phase_name, *when_name, *action_name;
static const char *second_match_path, *second_phase_name, *second_when_name;
static const char *sync_trace, *sync_trace_root;
static int error_number, exact_path, occurrence, pause_twice, fail_second;
static int second_exact_path, second_occurrence;
static atomic_int fired, hits, second_armed, second_hits;

__attribute__((constructor)) static void initialize(void) {
  arm_path = getenv("WG_FAULT_ARM");
  match_path = getenv("WG_FAULT_MATCH");
  phase_name = getenv("WG_FAULT_PHASE");
  when_name = getenv("WG_FAULT_WHEN");
  action_name = getenv("WG_FAULT_ACTION");
  fail_second = action_name && !strcmp(action_name, "pause-then-error");
  pause_twice = fail_second || (action_name && !strcmp(action_name, "pause-twice"));
  const char *error = getenv("WG_FAULT_ERRNO");
  error_number = error ? atoi(error) : EIO;
  exact_path = getenv("WG_FAULT_EXACT") != NULL;
  const char *nth = getenv("WG_FAULT_N");
  occurrence = nth ? atoi(nth) : 1;
  second_phase_name = getenv("WG_FAULT_SECOND_PHASE");
  sync_trace = getenv("WG_FAULT_SYNC_TRACE");
  sync_trace_root = getenv("WG_FAULT_SYNC_TRACE_ROOT");
  second_match_path = getenv("WG_FAULT_SECOND_MATCH");
  second_when_name = getenv("WG_FAULT_SECOND_WHEN");
  second_exact_path = getenv("WG_FAULT_SECOND_EXACT") != NULL;
  const char *second_nth = getenv("WG_FAULT_SECOND_N");
  second_occurrence = second_nth ? atoi(second_nth) : 1;
}

static int fd_path(int fd, char *result) {
  char proc[64];
  snprintf(proc, sizeof proc, "/proc/self/fd/%d", fd);
  ssize_t n = readlink(proc, result, PATH_MAX - 1);
  if (n < 0) return 0;
  result[n] = '\0';
  return 1;
}

static int at_path(int fd, const char *name, char *result) {
  if (name[0] == '/') {
    return snprintf(result, PATH_MAX, "%s", name) < PATH_MAX;
  }
  char base[PATH_MAX];
  if (fd == AT_FDCWD) {
    if (!getcwd(base, sizeof base)) return 0;
  } else if (!fd_path(fd, base)) return 0;
  return snprintf(result, PATH_MAX, "%s/%s", base, name) < PATH_MAX;
}

static void wait_for_release(int second) {
  char path[PATH_MAX];
  if (snprintf(path, sizeof path, "%s%s.release", arm_path, second ? ".second" : "") >= (int)sizeof path)
    _exit(89);
  const struct timespec interval = { .tv_nsec = 10000000 };
  for (int attempt = 0; attempt < 6000; ++attempt) {
    if (access(path, F_OK) == 0) return;
    if (errno != ENOENT) break;
    nanosleep(&interval, NULL);
  }
  _exit(89);
}

static int inject(const char *phase, const char *path, const char *when) {
  int saved_errno = errno;
  int explicit_second = second_phase_name && atomic_load(&second_armed);
  const char *target_phase = explicit_second ? second_phase_name : phase_name;
  const char *target_path = explicit_second ? second_match_path : match_path;
  const char *target_when = explicit_second ? second_when_name : when_name;
  int target_exact = explicit_second ? second_exact_path : exact_path;
  if (!arm_path || !target_path || !target_phase || !target_when ||
      (!pause_twice && atomic_load(&fired)) || strcmp(target_phase, phase) || strcmp(target_when, when) ||
      (target_exact ? strcmp(path, target_path) != 0 : strstr(path, target_path) == NULL) ||
      access(arm_path, F_OK) != 0) {
    errno = saved_errno;
    return 0;
  }
  int hit = atomic_fetch_add(explicit_second ? &second_hits : &hits, 1) + 1;
  int second = explicit_second || (pause_twice && !second_phase_name && hit == 2 * occurrence);
  int target_occurrence = explicit_second ? second_occurrence : (second ? 2 * occurrence : occurrence);
  if (hit != target_occurrence) {
    errno = saved_errno;
    return 0;
  }
  int expected = 0;
  if (!second && !atomic_compare_exchange_strong(&fired, &expected, 1)) {
    errno = saved_errno;
    return 0;
  }
  char marker[PATH_MAX];
  if (snprintf(marker, sizeof marker, "%s%s.fired", arm_path, second ? ".second" : "") >= (int)sizeof marker)
    _exit(87);
  int fd = open(marker, O_CREAT | O_EXCL | O_WRONLY, 0600);
  if (fd < 0) _exit(88);
  close(fd);
  if (action_name && !strcmp(action_name, "exit")) _exit(86);
  if (action_name &&
      (pause_twice || !strcmp(action_name, "pause") || !strcmp(action_name, "pause-error"))) {
    wait_for_release(second);
    if (!second && second_phase_name) atomic_store(&second_armed, 1);
    if ((pause_twice && !(second && fail_second)) || !strcmp(action_name, "pause")) {
      errno = saved_errno;
      return 0;
    }
  }
  errno = error_number;
  return 1;
}

/* Optional test evidence. Trace only successful sync calls below the armed
   workspace so fixture setup, unrelated sockets and registry I/O stay out. */
static void trace_sync(const char *phase, const char *path) {
  int saved_errno = errno;
  if (sync_trace && sync_trace_root && arm_path && access(arm_path, F_OK) == 0) {
    size_t root_length = strlen(sync_trace_root);
    if (strncmp(path, sync_trace_root, root_length) == 0 &&
        (path[root_length] == '/' || path[root_length] == '\0')) {
      char line[PATH_MAX + 32];
      int n = snprintf(line, sizeof line, "%s %s\n", phase, path);
      int fd = open(sync_trace, O_CREAT | O_WRONLY | O_APPEND, 0600);
      ssize_t (*real_write)(int, const void *, size_t) = dlsym(RTLD_NEXT, "write");
      if (fd < 0 || n < 0 || n >= (int)sizeof line || real_write(fd, line, (size_t)n) != n)
        _exit(90);
      close(fd);
    }
  }
  errno = saved_errno;
}

int fsync(int fd) {
  int (*real_fn)(int) = dlsym(RTLD_NEXT, "fsync");
  char path[PATH_MAX];
  struct stat st;
  if (!fd_path(fd, path) || fstat(fd, &st)) return real_fn(fd);
  const char *phase = S_ISDIR(st.st_mode) ? "directory_sync" : "file_sync";
  if (inject(phase, path, "before")) return -1;
  int result = real_fn(fd);
  if (!result) {
    trace_sync(phase, path);
    if (inject(phase, path, "after")) return -1;
  }
  return result;
}

ssize_t writev(int fd, const struct iovec *iov, int count) {
  ssize_t (*real_fn)(int, const struct iovec *, int) = dlsym(RTLD_NEXT, "writev");
  char path[PATH_MAX];
  if (!fd_path(fd, path)) return real_fn(fd, iov, count);
  if (inject("write", path, "before")) return -1;
  ssize_t result = real_fn(fd, iov, count);
  if (result >= 0 && inject("write", path, "after")) return -1;
  return result;
}

ssize_t pwritev(int fd, const struct iovec *iov, int count, off_t offset) {
  ssize_t (*real_fn)(int, const struct iovec *, int, off_t) = dlsym(RTLD_NEXT, "pwritev64");
  char path[PATH_MAX];
  if (!fd_path(fd, path)) return real_fn(fd, iov, count, offset);
  if (inject("write", path, "before")) return -1;
  ssize_t result = real_fn(fd, iov, count, offset);
  if (result >= 0 && inject("write", path, "after")) return -1;
  return result;
}

ssize_t write(int fd, const void *buffer, size_t count) {
  ssize_t (*real_fn)(int, const void *, size_t) = dlsym(RTLD_NEXT, "write");
  char path[PATH_MAX];
  if (!fd_path(fd, path)) return real_fn(fd, buffer, count);
  if (inject("write", path, "before")) return -1;
  ssize_t result = real_fn(fd, buffer, count);
  if (result >= 0 && inject("write", path, "after")) return -1;
  return result;
}

int renameat(int oldfd, const char *oldname, int newfd, const char *newname) {
  int (*real_fn)(int, const char *, int, const char *) = dlsym(RTLD_NEXT, "renameat");
  char path[PATH_MAX];
  if (!at_path(newfd, newname, path)) return real_fn(oldfd, oldname, newfd, newname);
  if (inject("rename", path, "before")) return -1;
  int result = real_fn(oldfd, oldname, newfd, newname);
  if (!result && inject("rename", path, "after")) return -1;
  return result;
}
