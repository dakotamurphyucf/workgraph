/* Linux-only diagnostic for bench/planning_sync.py, never linked into Workgraph.
   Once armed, record successful fsync duration and path. Timing excludes tracing. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

static int (*real_fsync)(int);
static const char *trace;
static const char *arm;
static int timestamps;

__attribute__((constructor)) static void initialize(void) {
  real_fsync = dlsym(RTLD_NEXT, "fsync");
  trace = getenv("WG_SYNC_TRACE");
  arm = getenv("WG_SYNC_ARM");
  timestamps = getenv("WG_SYNC_TIMESTAMPS") != NULL;
}

int fsync(int fd) {
  if (!trace || !arm || access(arm, F_OK) != 0) return real_fsync(fd);
  struct timespec start, end;
  clock_gettime(CLOCK_MONOTONIC, &start);
  int result = real_fsync(fd);
  int saved = errno;
  clock_gettime(CLOCK_MONOTONIC, &end);
  if (result == 0) {
    char link[64], path[PATH_MAX], line[PATH_MAX + 96];
    snprintf(link, sizeof(link), "/proc/self/fd/%d", fd);
    ssize_t length = readlink(link, path, sizeof(path) - 1);
    if (length >= 0) {
      path[length] = '\0';
      long long ns = (end.tv_sec - start.tv_sec) * 1000000000LL + end.tv_nsec - start.tv_nsec;
      long long started = start.tv_sec * 1000000000LL + start.tv_nsec;
      int size = timestamps
        ? snprintf(line, sizeof(line), "%lld\t%lld\t%s\n", ns, started, path)
        : snprintf(line, sizeof(line), "%lld\t%s\n", ns, path);
      int out = open(trace, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
      if (out >= 0) {
        (void)write(out, line, (size_t)size);
        close(out);
      }
    }
  }
  errno = saved;
  return result;
}
