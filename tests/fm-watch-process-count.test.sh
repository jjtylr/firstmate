#!/usr/bin/env bash
# tests/fm-watch-process-count.test.sh - how many processes the watcher starts.
#
# The watcher restarts after nearly every turn and polls on, so its start-up
# and its idle cycle are paid many times a minute across homes. This runs one
# real bin/fm-watch.sh on a fixed small home - five idle tmux tasks behind a fake
# tmux, a fake current-state reader, every status already seen - and counts
# every fork and spawn of the watcher and the processes it starts, through a
# small preloaded library compiled here. It fails when an idle cycle or the
# start-up (which includes the first cycle) starts more than the stated number.
# The counter needs a C compiler and a Bash that keeps a preloaded library
# (on macOS a Bash outside the system folders); without both the case says so
# and skips rather than passing over nothing.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-process-count)

# A case this host cannot measure reports why, as a TAP skip, never a pass.
skip_case() {
  printf 'ok - %s # SKIP\n' "$1"
}
WATCH="$ROOT/bin/fm-watch.sh"

# Measured 2026-12-21 on macOS with Bash 5.3: 201 per idle cycle and 675 for
# start-up with its first cycle, down from 670 and 1401 before the watcher's
# lookups stopped forking. The limits leave room for a slower or busier host.
IDLE_CYCLE_LIMIT=300
STARTUP_LIMIT=1000
POLL_SECONDS=5
RUN_SECONDS=24

# Build the counting library: every successful fork or spawn appends
# "<epoch.ms> <pid>" to $FORKCOUNT_FILE. On macOS a script started through
# /usr/bin/env would lose the library, so such scripts run on this Bash directly.
build_counter() {  # <dir> <bash-path> -> echoes the library path
  local dir=$1 bash_path=$2 src lib
  src="$dir/forkcount.c"
  cat > "$src" <<'C'
#define _GNU_SOURCE
#include <unistd.h>
#include <spawn.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#ifndef __APPLE__
#include <dlfcn.h>
#endif
static void note(void) {
  const char *f = getenv("FORKCOUNT_FILE");
  if (!f) return;
  int fd = open(f, O_WRONLY | O_APPEND | O_CREAT, 0644);
  if (fd < 0) return;
  struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts);
  char b[64]; int n = snprintf(b, sizeof b, "%ld.%03ld %d\n", (long)ts.tv_sec, ts.tv_nsec / 1000000, (int)getpid());
  if (write(fd, b, n) < 0) {}
  close(fd);
}
#ifdef __APPLE__
#define INTERPOSE(r, e) __attribute__((used)) static struct { const void *a; const void *b; } _i_##e \
  __attribute__((section("__DATA,__interpose"))) = { (const void *)(unsigned long)&r, (const void *)(unsigned long)&e };
static pid_t c_fork(void) { pid_t p = fork(); if (p > 0) note(); return p; }
static int c_spawn(pid_t *p, const char *a, const posix_spawn_file_actions_t *b, const posix_spawnattr_t *c, char *const d[], char *const e[]) {
  int r = posix_spawn(p, a, b, c, d, e); if (!r) note(); return r; }
static int c_spawnp(pid_t *p, const char *a, const posix_spawn_file_actions_t *b, const posix_spawnattr_t *c, char *const d[], char *const e[]) {
  int r = posix_spawnp(p, a, b, c, d, e); if (!r) note(); return r; }
static int c_execve(const char *path, char *const argv[], char *const envp[]) {
  int fd = open(path, O_RDONLY);
  if (fd >= 0) {
    char h[64] = {0}; int n = (int)read(fd, h, sizeof h - 1); close(fd);
    if (n > 0 && !strncmp(h, "#!/usr/bin/env bash\n", 20)) {
      int c = 0; while (argv[c]) c++;
      char **na = malloc(sizeof(char *) * (c + 3));
      na[0] = "bash"; na[1] = (char *)path;
      for (int i = 1; i <= c; i++) na[i + 1] = argv[i];
      return execve(COUNTED_BASH, na, envp);
    }
  }
  return execve(path, argv, envp);
}
INTERPOSE(c_fork, fork)
INTERPOSE(c_spawn, posix_spawn)
INTERPOSE(c_spawnp, posix_spawnp)
INTERPOSE(c_execve, execve)
#else
pid_t fork(void) {
  static pid_t (*real)(void);
  if (!real) real = (pid_t (*)(void))dlsym(RTLD_NEXT, "fork");
  pid_t p = real(); if (p > 0) note(); return p;
}
#endif
C
  if [ "$(uname -s)" = Darwin ]; then
    lib="$dir/forkcount.dylib"
    cc -dynamiclib -DCOUNTED_BASH="\"$bash_path\"" -o "$lib" "$src" 2>/dev/null || return 1
  else
    lib="$dir/forkcount.so"
    cc -shared -fPIC -o "$lib" "$src" -ldl 2>/dev/null || return 1
  fi
  printf '%s\n' "$lib"
}

# counted <lib> <log> <command...>: run a command with the counter preloaded.
counted() {
  local lib=$1 log=$2
  shift 2
  if [ "$(uname -s)" = Darwin ]; then
    FORKCOUNT_FILE="$log" DYLD_INSERT_LIBRARIES="$lib" "$@"
  else
    FORKCOUNT_FILE="$log" LD_PRELOAD="$lib" "$@"
  fi
}

# A fixed small home: five idle ship tasks on tmux, each status already seen.
make_small_home() {  # <dir>
  local dir=$1 i
  mkdir -p "$dir/home/state" "$dir/home/config" "$dir/home/data" "$dir/fakebin"
  printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$dir/home/data/backlog.md"
  for i in 1 2 3 4 5; do
    mkdir -p "$dir/wt/task-$i"
    fm_write_meta "$dir/home/state/task-$i.meta" \
      "window=firstmate:fm-task-$i" "endpoint_task_id=task-$i" "worktree=$dir/wt/task-$i" \
      "project=$dir/proj" "harness=claude" "kind=ship" "mode=local-only" "yolo=off" "tasktmp="
    printf 'working [at=%s]: setup done\n' "$(date +%s)" > "$dir/home/state/task-$i.status"
    prime_status_seen "$dir/home/state" "$dir/home/state/task-$i.status"
  done
  cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows) for i in 1 2 3 4 5; do echo "fm-task-$i"; done ;;
  capture-pane) printf 'working on it\n> \n' ;;
  display-message) case "$*" in *pane_current_command*) echo claude ;; *) echo 1 ;; esac ;;
esac
exit 0
SH
  cat > "$dir/fakebin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
echo "state: working · source: pane · fixture"
SH
  chmod +x "$dir/fakebin/tmux" "$dir/fakebin/fm-crew-state.sh"
}

# The bursts of process starts, split at quiet gaps of three seconds or more:
# the first is start-up with its first cycle, each later one an idle cycle.
bursts() {  # <log>
  awk '{ print $1 }' "$1" | sort -n | awk '
    NR == 1 { n = 1; prev = $1; next }
    { if ($1 - prev >= 3) { printf "%d ", n; n = 0 } n++; prev = $1 }
    END { if (NR) printf "%d\n", n }'
}

test_idle_cycle_and_startup_process_counts() {
  local dir="$TMP_ROOT/small" bash_path lib calib log pid counts startup i n max_cycle=0 cycles=0
  bash_path=$(command -v bash)
  if ! command -v cc >/dev/null 2>&1; then
    skip_case "process count skipped: no C compiler to build the counter"
    return 0
  fi
  mkdir -p "$dir/counter"
  if ! lib=$(build_counter "$dir/counter" "$bash_path"); then
    skip_case "process count skipped: the counter did not build"
    return 0
  fi
  calib="$dir/counter/calibration"
  # shellcheck disable=SC2016 # The command substitutions run in the counted Bash.
  counted "$lib" "$calib" "$bash_path" -c 'x=$(date); y=$(date); :' >/dev/null 2>&1
  if [ "$(wc -l < "$calib" 2>/dev/null | tr -d ' ')" != 2 ]; then
    skip_case "process count skipped: $bash_path does not keep a preloaded library"
    return 0
  fi

  make_small_home "$dir"
  log="$dir/forks.log"
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_POLL="$POLL_SECONDS" counted "$lib" "$log" "$bash_path" "$WATCH" > "$dir/watch.out" 2>&1 &
  pid=$!
  fm_test_track_watcher_state "$dir/home/state"
  sleep "$RUN_SECONDS"
  kill -TERM "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  [ ! -s "$dir/watch.out" ] || fail "the idle watcher surfaced a wake or an error: $(cat "$dir/watch.out")"

  counts=$(bursts "$log")
  # shellcheck disable=SC2086 # One count per word.
  set -- $counts
  [ "$#" -ge 3 ] || fail "too few watcher cycles to judge: $counts"
  startup=$1
  shift
  # The last burst is the stop, so only the cycles between start-up and it count.
  i=1
  for n in "$@"; do
    [ "$i" -lt "$#" ] || break
    cycles=$((cycles + 1))
    [ "$n" -le "$max_cycle" ] || max_cycle=$n
    i=$((i + 1))
  done
  [ "$cycles" -ge 1 ] || fail "no whole idle cycle was counted: $counts"
  printf '# process starts: start-up %s, idle cycles up to %s (bursts: %s)\n' "$startup" "$max_cycle" "$counts"
  [ "$max_cycle" -le "$IDLE_CYCLE_LIMIT" ] \
    || fail "an idle watcher cycle started $max_cycle processes, over the limit of $IDLE_CYCLE_LIMIT (bursts: $counts)"
  [ "$startup" -le "$STARTUP_LIMIT" ] \
    || fail "watcher start-up started $startup processes, over the limit of $STARTUP_LIMIT (bursts: $counts)"
  pass "an idle cycle on a five-task home starts at most $IDLE_CYCLE_LIMIT processes and start-up at most $STARTUP_LIMIT"
}

fm_test_run test_idle_cycle_and_startup_process_counts
