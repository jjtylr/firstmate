#!/usr/bin/env bash
# tests/fm-watch-process-count.test.sh - how many processes the watcher and the
# work it starts on every turn end start.
#
# The watcher restarts after nearly every turn and polls on, so its start-up
# and its idle cycle are paid many times a minute across homes. This runs one
# real bin/fm-watch.sh on a fixed small home - five idle tmux tasks behind a fake
# tmux, a fake current-state reader, every status already seen - and counts
# every fork and spawn of the watcher and the processes it starts, through a
# small preloaded library compiled here. It fails when an idle cycle or the
# start-up (which includes the first cycle) starts more than the stated number.
# Two more cases count one run of work the watcher, spawn, teardown, and
# session start each start: the home summary refresh on the same five-task
# home, and the inactive reconcile scan on a second mate home whose twelve
# children went quiet an hour ago, both its due scan and the scan every later
# poll makes.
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
# Measured 2026-12-21 on macOS with Bash 5.3, counting through env as below:
# the home summary refresh 316 (850 before its row builder, timeout runner, and
# library loading stopped forking); the inactive reconcile scan 835 when due
# and 55 on a later poll (1605 and 361 before it read records in Bash and
# skipped the lock for a child whose log states no finished outcome).
HOME_SUMMARY_LIMIT=500
INACTIVE_DUE_SCAN_LIMIT=1200
INACTIVE_POLL_SCAN_LIMIT=150

# Build the counting library: every successful fork or spawn appends
# "<epoch.ms> <pid>" to $FORKCOUNT_FILE. On macOS a script started through
# /usr/bin/env would lose the library, so such scripts run on this Bash directly,
# and an exec of /usr/bin/env itself (`env NAME=value command`) is done here,
# because the protected env drops the library from everything it starts.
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
static int c_execve(const char *path, char *const argv[], char *const envp[]);
static int c_env(char *const argv[], char *const envp[]) {
  int n = 0, m = 0, k = 1;
  while (envp[n]) n++;
  char **ne = malloc(sizeof(char *) * (n + 64));
  for (int i = 0; i < n; i++) ne[m++] = envp[i];
  for (; argv[k]; k++) {
    if (!strcmp(argv[k], "-i") || !strcmp(argv[k], "-")) { m = 0; continue; }
    if (!strcmp(argv[k], "-u") && argv[k + 1]) {
      const char *u = argv[++k]; size_t l = strlen(u); int j = 0;
      for (int i = 0; i < m; i++) if (!(strncmp(ne[i], u, l) == 0 && ne[i][l] == '=')) ne[j++] = ne[i];
      m = j; continue;
    }
    if (!strcmp(argv[k], "--")) { k++; break; }
    char *eq = strchr(argv[k], '=');
    if (!eq || argv[k][0] == '-' || m >= n + 63) break;
    size_t l = (size_t)(eq - argv[k]) + 1; int j = 0;
    for (int i = 0; i < m; i++) if (strncmp(ne[i], argv[k], l)) ne[j++] = ne[i];
    m = j; ne[m++] = argv[k];
  }
  ne[m] = 0;
  if (!argv[k]) return execve("/usr/bin/env", argv, envp);
  if (strchr(argv[k], '/')) return c_execve(argv[k], argv + k, ne);
  const char *p = NULL;
  for (int i = 0; i < m; i++) if (!strncmp(ne[i], "PATH=", 5)) p = ne[i] + 5;
  if (!p) p = "/usr/bin:/bin";
  char buf[4096];
  while (*p) {
    const char *e = strchr(p, ':'); size_t l = e ? (size_t)(e - p) : strlen(p);
    snprintf(buf, sizeof buf, "%.*s/%s", (int)l, p, argv[k]);
    if (access(buf, X_OK) == 0) return c_execve(buf, argv + k, ne);
    if (!e) break;
    p = e + 1;
  }
  return execve("/usr/bin/env", argv, envp);
}
static int c_execve(const char *path, char *const argv[], char *const envp[]) {
  if (!strcmp(path, "/usr/bin/env")) return c_env(argv, envp);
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

# counter_ready: build the counter once for this file and check this Bash keeps
# it. Sets COUNTER_LIB and COUNTER_BASH, or prints why the host cannot count to
# COUNTER_SKIP and returns 1.
COUNTER_LIB=
COUNTER_BASH=
COUNTER_SKIP=
counter_ready() {
  local dir="$TMP_ROOT/counter" calib
  [ -z "$COUNTER_LIB" ] || return 0
  [ -z "$COUNTER_SKIP" ] || return 1
  COUNTER_BASH=$(command -v bash)
  if ! command -v cc >/dev/null 2>&1; then
    COUNTER_SKIP="no C compiler to build the counter"
    return 1
  fi
  mkdir -p "$dir"
  if ! COUNTER_LIB=$(build_counter "$dir" "$COUNTER_BASH"); then
    COUNTER_LIB=
    COUNTER_SKIP="the counter did not build"
    return 1
  fi
  calib="$dir/calibration"
  # shellcheck disable=SC2016 # The command substitutions run in the counted Bash.
  counted "$COUNTER_LIB" "$calib" "$COUNTER_BASH" -c 'x=$(date); y=$(date); :' >/dev/null 2>&1
  if [ "$(wc -l < "$calib" 2>/dev/null | tr -d ' ')" != 2 ]; then
    COUNTER_LIB=
    COUNTER_SKIP="$COUNTER_BASH does not keep a preloaded library"
    return 1
  fi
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
  local dir="$TMP_ROOT/small" bash_path lib log pid counts startup i n max_cycle=0 cycles=0
  if ! counter_ready; then
    skip_case "process count skipped: $COUNTER_SKIP"
    return 0
  fi
  lib=$COUNTER_LIB
  bash_path=$COUNTER_BASH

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

# One home summary refresh on the five-task home: the side-band publication
# the watcher, spawn, teardown, and session start each run.
test_home_summary_refresh_process_count() {
  local dir="$TMP_ROOT/summary" log n
  if ! counter_ready; then
    skip_case "home summary process count skipped: $COUNTER_SKIP"
    return 0
  fi
  make_small_home "$dir"
  log="$dir/forks.log"
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    counted "$COUNTER_LIB" "$log" "$COUNTER_BASH" "$ROOT/bin/fm-home-summary-refresh.sh" \
    > "$dir/refresh.out" 2>&1 || fail "the home summary refresh failed: $(cat "$dir/refresh.out")"
  jq -e '.schema == "fm-secondmate-home-summary.v1" and (.endpoints | length) == 5' \
    "$dir/home/state/home-summary.json" >/dev/null \
    || fail "the counted refresh did not publish the five-task summary"
  n=$(wc -l < "$log" | tr -d ' ')
  printf '# process starts: home summary refresh %s\n' "$n"
  [ "$n" -le "$HOME_SUMMARY_LIMIT" ] \
    || fail "one home summary refresh started $n processes, over the limit of $HOME_SUMMARY_LIMIT"
  pass "one home summary refresh on a five-task home starts at most $HOME_SUMMARY_LIMIT processes"
}

# A second mate home whose twelve direct children went quiet an hour ago: one
# ended with a failed line, one with a done line, the rest still working.
make_quiet_secondmate_home() {  # <dir>
  local dir=$1 old i id kind stamp
  old=$(( $(date +%s) - 3600 ))
  if ! stamp=$(date -r "$old" +%Y%m%d%H%M.%S 2>/dev/null); then
    stamp=$(date -d "@$old" +%Y%m%d%H%M.%S)
  fi
  mkdir -p "$dir/home/state" "$dir/home/config" "$dir/home/data" "$dir/parent/state" "$dir/fakebin" "$dir/proj"
  printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$dir/home/data/backlog.md"
  printf 'sm-count\n' > "$dir/home/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$dir/parent" > "$dir/home/.fm-secondmate-parent"
  for i in 01 02 03 04 05 06 07 08 09 10 11 12; do
    id=child-$i
    kind=ship
    case "$i" in 03|06|09|12) kind=scout ;; esac
    mkdir -p "$dir/wt/$id"
    fm_write_meta "$dir/home/state/$id.meta" \
      "window=firstmate:fm-$id" "endpoint_task_id=$id" "worktree=$dir/wt/$id" \
      "project=$dir/proj" "harness=claude" "kind=$kind" "mode=no-mistakes" "yolo=off" \
      "spawn_gen=s$((old - 100)).$i" "tasktmp="
    case "$i" in
      01) printf 'working [at=%s]: setup done\nfailed [at=%s]: tests broke\n' "$old" "$old" ;;
      02) printf 'working [at=%s]: setup done\ndone [at=%s]: report ready\n' "$old" "$old" ;;
      *) printf 'working [at=%s]: setup done\n' "$old" ;;
    esac > "$dir/home/state/$id.status"
    touch -t "$stamp" "$dir/home/state/$id.meta" "$dir/home/state/$id.status"
  done
  cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$dir/fakebin/tmux"
}

# The inactive reconcile scan in that home: the due scan, which delivers the
# two finished outcomes upward, and the scan every later watcher poll makes.
test_inactive_reconcile_scan_process_counts() {
  local dir="$TMP_ROOT/inactive" due poll
  if ! counter_ready; then
    skip_case "inactive reconcile process count skipped: $COUNTER_SKIP"
    return 0
  fi
  make_quiet_secondmate_home "$dir"
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    counted "$COUNTER_LIB" "$dir/due.log" "$COUNTER_BASH" "$ROOT/bin/fm-inactive-reconcile.sh" scan \
    > "$dir/due.out" 2>&1 || fail "the due inactive reconcile scan failed: $(cat "$dir/due.out")"
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    counted "$COUNTER_LIB" "$dir/poll.log" "$COUNTER_BASH" "$ROOT/bin/fm-inactive-reconcile.sh" scan \
    > "$dir/poll.out" 2>&1 || fail "the polled inactive reconcile scan failed: $(cat "$dir/poll.out")"
  [ "$(grep -c 'child-outcome-child-0[12]-' "$dir/parent/state/sm-count.status" 2>/dev/null)" = 2 ] \
    || fail "the due scan did not deliver the two finished children upward exactly once"
  due=$(wc -l < "$dir/due.log" | tr -d ' ')
  poll=$(wc -l < "$dir/poll.log" | tr -d ' ')
  printf '# process starts: inactive reconcile scan due %s, later poll %s\n' "$due" "$poll"
  [ "$due" -le "$INACTIVE_DUE_SCAN_LIMIT" ] \
    || fail "a due inactive reconcile scan started $due processes, over the limit of $INACTIVE_DUE_SCAN_LIMIT"
  [ "$poll" -le "$INACTIVE_POLL_SCAN_LIMIT" ] \
    || fail "a polled inactive reconcile scan started $poll processes, over the limit of $INACTIVE_POLL_SCAN_LIMIT"
  pass "an inactive reconcile scan of twelve quiet children starts at most $INACTIVE_DUE_SCAN_LIMIT when due and $INACTIVE_POLL_SCAN_LIMIT on a later poll"
}

fm_test_run test_idle_cycle_and_startup_process_counts \
  test_home_summary_refresh_process_count \
  test_inactive_reconcile_scan_process_counts
