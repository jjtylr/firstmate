#!/usr/bin/env bash
# fm-lint.sh - the single owner of firstmate's lint definition.
#
# Runs its file set with ShellCheck's default severity, extended analysis,
# ambient configuration disabled, and one exact ShellCheck version. CI selects
# canonical partitions; no-mistakes invokes the context-selected default, so
# both use this owner without duplicating lint configuration.
# The explicit --fast mode is local-only and disables ShellCheck's extended
# dataflow analysis while preserving ordinary shell lint checks and source
# following. CI, main, and merge-base-less runs attempt --norc
# --external-sources with full dataflow for each canonical root. An ordinary
# local branch (changed-file mode, including the no-mistakes lint step) drops
# --external-sources, keeps dataflow, and excludes SC1091, SC2034, SC2153,
# and SC2329, the codes that need library context. CI checks those codes
# on source-following attempts (see the memory fallback below). Explicit
# paths attempt --external-sources with the selected dataflow mode.
# Tests stop source analysis at imported production modules because CI analyzes
# every production shell separately as a canonical, source-aware root.
# The default (no explicit-path) path also runs bin/fm-lint-workflows.sh so a
# malformed GitHub workflow, including a self-broken ci.yml, fails locally
# before merge instead of only failing to run as CI.
#
# With no explicit paths, the file set and source-following posture depend
# on context:
#   - In CI without --changed, on the main branch, or when no merge-base
#     against origin/main (or local main) can be found, it lints the full
#     canonical set: bin/*.sh bin/backends/*.sh tests/*.sh, with
#     --external-sources and full dataflow first. Main-push CI and any run
#     that changes lint tooling keep this full gate; memory failures may take
#     the narrower retry below.
#   - --changed (CI pull requests) lints only the canonical-set files changed
#     since the merge-base, still with --external-sources and full dataflow, so
#     the PR gate stays source-aware on the files it checks. If a lint-definition
#     file changed (including a delete or rename of fm-lint.sh,
#     fm-lint-workflows.sh, a pinned installer, or fm-timeout-lib.sh), or a
#     changed, deleted, or renamed file is sourced by another canonical script
#     (via `# shellcheck source=` on the merge-base tree), selection upgrades
#     to the full canonical set.
#   - Otherwise (an ordinary local branch with a real merge-base) it lints
#     only the canonical-set files changed since that merge-base, including
#     uncommitted local edits, via plain local `git diff` (no network, no
#     `gh`). That local pass drops --external-sources and excludes SC1091,
#     SC2034, SC2153, and SC2329. A branch with zero matching changed files
#     skips ShellCheck and prints a "no changed lint targets" note, then
#     still runs the backend-purity check and validates workflows.
# Explicit paths always bypass this file-set selection and lint exactly the
# given paths, matching the same config, without the workflow YAML check.
# Explicit core bin/ and bin/backends/ scripts still receive the
# backend-purity check. The backend-purity check rejects direct Beads CLI
# invocations in the core bin/ and bin/backends/ scripts so every configured
# backlog backend follows the same tasks-axi lifecycle path.
#
# Lint defaults to two concurrency-limited workers over two stable logical
# shards, and each worker runs ONE canonical root per ShellCheck process, so a
# run holds at most JOBS concurrent ShellCheck processes. Diagnostics replay
# in stable shard/root order. FM_LINT_JOBS=1 changes concurrency, not diagnostics
# or exit selection.
# --partition <k>of<n> splits the selected inventory across n CI runners,
# each with those same concurrency-limited workers. Partitions of the full
# canonical set are complete, disjoint, and byte-weight balanced; --list-files
# exposes their actual roots. --changed --partition splits only the changed
# roots the same way, and an empty partition is a successful no-op for
# ShellCheck while still running workflow lint and backend-purity checks.
# Partition mode does not accept --fast or explicit paths. Each partition also
# runs workflow lint and backend-purity checks, keeping either invocation
# independently useful.
#
# Every per-root ShellCheck process runs under an enforced envelope on macOS
# by default, and elsewhere with FM_LINT_REQUIRE_BOUNDS=1, which CI sets: a
# wall deadline (FM_LINT_ROOT_SECONDS), a terminate-then-kill cleanup grace
# (FM_LINT_ROOT_GRACE, default 5), and a per-process memory limit
# (FM_LINT_ROOT_MEMORY_KIB). Off macOS the memory limit is an address-space
# rlimit (ulimit -v), default 12582912 KiB = 12 GiB of virtual address space,
# with a 1200s deadline; it is not a resident-memory ceiling, so check
# aggregate runner RSS in CI. macOS does not apply ulimit -v, and resident
# size there hides compressed memory, so the shared watchdog instead reads
# the physical footprint of the root's whole process group and ends it past
# the limit; the macOS defaults and their sizing sit beside ROOT_MEMORY_KIB
# below. The watchdog uses the shared bin/fm-timeout-lib.sh group-kill
# pattern, so a deadline, a memory limit, or an interrupt removes the owned
# process group. A bounded run proves the watchdog can actually bound a probe
# command, and off macOS that the host accepts the memory limit, BEFORE any
# root starts; when either check fails the run refuses with a named error, so
# a bounded run never lints uncapped. A root whose footprint cannot be read is
# ended rather than linted unmeasured. Off macOS without the flag (a local
# developer lint) each root still runs in its own ShellCheck process with
# identical diagnostics, just unbounded.
#
# A root ended by a limit (deadline, memory, unreadable footprint) is never a
# pass: the output names the file, the limit it met, and "not checked", a
# closing list repeats every such file, and the run exits nonzero while the
# other roots go on.
#
# If a source-following root exits with a memory failure, it is retried once
# without --external-sources under the same memory limit and only the time
# left in that root's original deadline; with under a second left, the
# memory failure stands without a retry. A memory-limit ending on macOS is
# retried the same way. A clean retry passes with an explicit
# memory-fallback reason and a warning naming what it did not check (the
# files the root sources and the cross-file codes); only the same
# cross-file-dependent codes omitted in local no-source lint are excluded.
# Other findings and failed retries still fail lint. The retry's diagnostics
# replace the failed attempt's output; peak RSS is the maximum of both attempts.
#
# Per-root evidence is incremental: workers append begin/end records (root,
# mode, shard, start, end, duration, final exit status, reason, peak RSS when
# measured, and whether the final attempt followed sources) to a roots log
# as each root completes, so a mid-run kill still leaves the completed record
# and names the root in flight as begun-but-unfinished. With --telemetry the
# log is retained at
# <telemetry-without-.tsv>.roots.tsv (or <telemetry>.roots.tsv if there is no
# .tsv suffix); otherwise it lives only in the
# run's scratch dir. Reason values are ok, findings, memory-fallback,
# timeout, memory, memory-limit (the macOS footprint limit),
# memory-unreadable, signal:<sig>, limit-unavailable, or error:<rc>. On
# macOS each end record also carries the root's peak footprint in KiB.
# Memory requires process-level evidence (a GHC exhaustion status or runtime
# error on stderr), not an echoed source excerpt or an OOM phrase in a
# filename. In partition mode begin/end
# lines also stream to stderr, and an abnormal root end is always reported
# there.
#
# Optional quiet telemetry writes one bounded TSV snapshot of content and source
# graph identity, wall/CPU/RSS, shard load, and competing ShellCheck processes.
# source_followed_directives counts directives only for roots whose final
# attempt followed sources, not roots that passed or failed a no-source retry.
#
# Usage:
#   fm-lint.sh                         lint the context-selected file set (see above)
#   fm-lint.sh --fast [path]...       local lint with extended analysis disabled
#   fm-lint.sh <path>...               lint explicit roots with the same config
#   fm-lint.sh --jobs <1|2> [path]...  override concurrent worker count
#   fm-lint.sh --partition <k>of<n>     lint one canonical CI partition (see fallback above)
#   fm-lint.sh --changed ...            lint changed canonical roots (CI pull requests keep source-aware analysis; sourced helpers and lint-definition files upgrade to the full set)
#   fm-lint.sh --telemetry <path> ...  write a quiet metrics snapshot
#   fm-lint.sh --required-version      print the ShellCheck pin
#   fm-lint.sh --list-files            print the file set that would be linted
#   fm-lint.sh --help                  print this usage
set -u

REQUIRED_SHELLCHECK=0.11.0
# Cross-file codes that need --external-sources. No-source checks (local
# changed-file mode and memory fallback) cannot judge them.
LOCAL_NOX_EXCLUDE=SC1091,SC2034,SC2153,SC2329
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SELF="$SELF_DIR/fm-lint.sh"
ROOT="$(cd "$SELF_DIR/.." && pwd -P)"
cd "$ROOT" || exit 1

# The sibling timeout library supplies the shared group-kill watchdog that
# bounds each root when FM_LINT_REQUIRE_BOUNDS=1 requires it; without the
# library a required-bounds run refuses in preflight rather than lint uncapped.
if [ -r "$SELF_DIR/fm-timeout-lib.sh" ]; then
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SELF_DIR/fm-timeout-lib.sh"
fi

FM_LINT_WORKER_RUN_PID=
FM_LINT_WORKER_ARGS=()
# shellcheck disable=SC2329 # Registered by the private worker's signal traps.
fm_lint_worker_stop() {
  [ -n "$FM_LINT_WORKER_RUN_PID" ] || return 0
  kill "$FM_LINT_WORKER_RUN_PID" 2>/dev/null || true
  wait "$FM_LINT_WORKER_RUN_PID" 2>/dev/null || true
  FM_LINT_WORKER_RUN_PID=
}

# EPOCHREALTIME's decimal separator follows the locale - ".", ",", or the
# Arabic "٫" - so the two digit runs are split on whatever separates them. An
# arithmetic error here would abort a private worker mode and fall through into
# a full owner run that spawns workers again.
fm_lint_now_ms() {
  local raw=${EPOCHREALTIME:-} seconds micros
  seconds=${raw%%[!0-9]*}
  micros=${raw##*[!0-9]}
  if [ -n "$seconds" ] && [ -n "$micros" ] && [ "$seconds" != "$raw" ]; then
    micros="${micros}000"
    printf '%s\n' "$((10#$seconds * 1000 + 10#${micros:0:3}))"
  else
    printf '%s\n' "$(($(date +%s) * 1000))"
  fi
}

# Names are listed only for signal numbers that agree on Linux and macOS; any
# other number reports itself.
fm_lint_signal_name() {  # <signal-number>
  case "$1" in
    1) printf 'HUP\n' ;; 2) printf 'INT\n' ;; 3) printf 'QUIT\n' ;;
    6) printf 'ABRT\n' ;; 8) printf 'FPE\n' ;; 9) printf 'KILL\n' ;;
    11) printf 'SEGV\n' ;; 13) printf 'PIPE\n' ;; 14) printf 'ALRM\n' ;;
    15) printf 'TERM\n' ;; 24) printf 'XCPU\n' ;; 25) printf 'XFSZ\n' ;;
    *) printf '%s\n' "$1" ;;
  esac
}

# Peak RSS of a finished root process: GNU time writes max_rss_kib=<KiB> while
# BSD time -l writes "maximum resident set size" in bytes.
fm_lint_root_rss() {  # <rss-file>
  local file=$1 kib
  kib=$(awk '
    /^max_rss_kib=/ { value = substr($0, 13) + 0; found = 1 }
    /maximum resident set size/ { value = int($1 / 1024); found = 1 }
    END { if (found) print value }
  ' "$file" 2>/dev/null)
  printf '%s\n' "${kib:-unavailable}"
}

fm_lint_max_root_rss() {  # <rss-kib> <rss-kib>
  local first=$1 second=$2
  case "$first" in ''|unavailable|*[!0-9]*) printf '%s\n' "$second"; return ;; esac
  case "$second" in ''|unavailable|*[!0-9]*) printf '%s\n' "$first"; return ;; esac
  if [ "$first" -gt "$second" ]; then
    printf '%s\n' "$first"
  else
    printf '%s\n' "$second"
  fi
}

# Peak physical footprint of a finished root process: BSD time -l on macOS
# writes "peak memory footprint" in bytes; elsewhere it is unavailable.
fm_lint_root_footprint() {  # <rss-file>
  local file=$1 kib
  kib=$(awk '
    /peak memory footprint/ { value = int($1 / 1024); found = 1 }
    END { if (found) print value }
  ' "$file" 2>/dev/null)
  printf '%s\n' "${kib:-unavailable}"
}

# The plain-words reason a root's result is not a lint verdict, or nothing
# when ShellCheck finished (clean, with findings, or through a passing retry).
fm_lint_not_checked_reason() {  # <reason>
  case "$1" in
    ok|findings|memory-fallback) ;;
    timeout) printf 'ended at its %ss deadline (FM_LINT_ROOT_SECONDS)\n' "${FM_LINT_INTERNAL_ROOT_SECS:-?}" ;;
    memory-limit) printf 'ended at its memory limit of %s KiB of footprint (FM_LINT_ROOT_MEMORY_KIB)\n' "${FM_LINT_INTERNAL_MEMORY_KIB:-?}" ;;
    memory-unreadable) printf 'its memory footprint could not be read, so it was ended rather than linted unbounded\n' ;;
    memory) printf 'ran out of memory under its limit of %s KiB (FM_LINT_ROOT_MEMORY_KIB)\n' "${FM_LINT_INTERNAL_MEMORY_KIB:-?}" ;;
    limit-unavailable) printf 'its memory limit could not be applied, so it was not linted unbounded\n' ;;
    *) printf 'ShellCheck did not finish (reason=%s)\n' "$1" ;;
  esac
}

# Map a root's exit status onto the reported reason vocabulary without
# pretending every signal or nonzero exit is a memory kill: only process-level
# memory-failure evidence earns the memory reason - GHC's heap-exhaustion
# status 251, or a complete runtime memory-error line on the root's stderr -
# and that evidence is checked before a generic findings or signal reason.
# Diagnostics and their echoed source excerpts are on stdout and never count,
# and each stderr form is matched whole to its line end, so a root path that
# merely contains OOM words inside a file error never counts either.
fm_lint_classify_root() {  # <rc> <root-stderr-file>
  local rc=$1 err=$2
  case "$rc" in
    0) printf 'ok\n'; return 0 ;;
    97) printf 'limit-unavailable\n'; return 0 ;;
    251) printf 'memory\n'; return 0 ;;
  esac
  if [ "${FM_LINT_INTERNAL_BOUNDED:-none}" != none ] && [ "$rc" = 124 ]; then
    printf 'timeout\n'; return 0
  fi
  # The footprint watchdog's own endings (bin/fm-timeout-lib.sh): 123 is the
  # memory limit reached, 122 a footprint it could not read.
  if [ "${FM_LINT_INTERNAL_BOUNDED:-none}" != none ] \
    && [ "${FM_LINT_INTERNAL_MEMORY_KIND:-}" = footprint ]; then
    case "$rc" in
      123) printf 'memory-limit\n'; return 0 ;;
      122) printf 'memory-unreadable\n'; return 0 ;;
    esac
  fi
  if grep -qE '^[^[:space:]:]+: (out of memory \(requested [0-9]+ bytes\)|Heap exhausted;)$|: resource exhausted \((Cannot allocate memory|out of memory)\)$' "$err" 2>/dev/null; then
    printf 'memory\n'; return 0
  fi
  if [ "$rc" = 1 ]; then
    printf 'findings\n'; return 0
  fi
  if [ "${FM_LINT_INTERNAL_BOUNDED:-none}" != none ]; then
    case "$rc" in
      137)
        # The perl watchdog exits 124 on its own bound, so a bare 137 is a real
        # SIGKILL of the child; GNU/BSD timeout instead report 137 when their
        # configured kill had to fire at the bound.
        if [ "${FM_LINT_INTERNAL_BOUNDED:-}" = perl ]; then
          printf 'signal:KILL\n'; return 0
        fi
        printf 'timeout\n'; return 0
        ;;
    esac
  fi
  case "$rc" in
    ''|*[!0-9]*) printf 'error\n' ;;
    *)
      if [ "$rc" -gt 128 ]; then
        printf 'signal:%s\n' "$(fm_lint_signal_name "$((rc - 128))")"
      else
        printf 'error:%s\n' "$rc"
      fi
      ;;
  esac
}

# Run one ShellCheck invocation under the given deadline and the per-root
# memory limit (an address-space rlimit, or on macOS the watchdog's footprint
# limit), returning its exit status in FM_LINT_LAST_RC.
fm_lint_exec_root() {  # <path> <stdout-file> <stderr-file> <rss-file> <seconds> <args...>
  local path=$1 root_out=$2 root_err=$3 rss_file=$4 seconds=$5 invocation_rc=0
  shift 5
  if [ "${FM_LINT_INTERNAL_BOUNDED:-none}" != none ]; then
    # The watchdog runs in a process group of its own (the same setpgrp hop the
    # workers use), so the owner's TERM-then-KILL group sweep cannot kill it
    # before it has forwarded the signal to the root's own group. If the worker
    # dies before its trap can signal the watchdog, the watchdog's parent-death
    # check still starts the same terminate-then-kill escalation; the worker
    # names itself as that owner before the launch, so a worker that dies while
    # the watchdog is still starting is detected too.
    local footprint_kib=0
    [ "${FM_LINT_INTERNAL_MEMORY_KIND:-}" != footprint ] || footprint_kib=$FM_LINT_INTERNAL_MEMORY_KIB
    ( FM_EXEC_TIMED_OWNER_PID=$$ FM_EXEC_TIMED_FOOTPRINT_KIB=$footprint_kib \
      exec "${FM_LINT_PERL_BIN:-perl}" -e 'setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"' \
        "${BASH:-bash}" "$SELF" --internal-timed \
        "$seconds" "$FM_LINT_INTERNAL_GRACE" \
        "${BASH:-bash}" "$SELF" --internal-root "$rss_file" "$FM_LINT_INTERNAL_MEMORY_KIB" \
        "$FM_LINT_SHELLCHECK" "$@" -- "$path" ) > "$root_out" 2> "$root_err" &
    FM_LINT_WORKER_RUN_PID=$!
    wait "$FM_LINT_WORKER_RUN_PID" || invocation_rc=$?
    FM_LINT_WORKER_RUN_PID=
  else
    "$FM_LINT_SHELLCHECK" "$@" -- "$path" > "$root_out" 2> "$root_err" &
    FM_LINT_WORKER_RUN_PID=$!
    wait "$FM_LINT_WORKER_RUN_PID" || invocation_rc=$?
    FM_LINT_WORKER_RUN_PID=
  fi
  FM_LINT_LAST_RC=$invocation_rc
}

# Run one selected root, retry memory failures without source following, record
# its lifecycle in the roots log, and append the final diagnostics.
fm_lint_run_root() {  # <index> <path> <output-dir> <shard-index>
  local index=$1 path=$2 output_dir=$3 shard_index=$4
  local root_out="$output_dir/root.$shard_index.$index.out"
  local root_err="$output_dir/root.$shard_index.$index.err"
  local rss_file="$output_dir/root.$shard_index.$index.rss"
  local fallback_out="$output_dir/root.$shard_index.$index.fallback.out"
  local fallback_err="$output_dir/root.$shard_index.$index.fallback.err"
  local fallback_rss="$output_dir/root.$shard_index.$index.fallback.rss"
  local start_ms end_ms duration_ms invocation_rc=0 reason rss_kib initial_rc initial_reason
  local fallback_secs memory_failure footprint_kib not_checked ended_kib final_err=$root_err
  local final_follow_sources=${FM_LINT_INTERNAL_FOLLOW_SOURCES:-1}
  local -a fallback_args
  start_ms=$(fm_lint_now_ms)
  if [ -n "${FM_LINT_INTERNAL_ROOTS_LOG:-}" ]; then
    printf 'begin\t%s\t%s\t%s\t%s\t%s\n' \
      "$index" "$path" "$shard_index" "${FM_LINT_INTERNAL_MODE:-}" "$start_ms" \
      >> "$FM_LINT_INTERNAL_ROOTS_LOG"
  fi
  if [ "${FM_LINT_INTERNAL_PROGRESS:-0}" = 1 ]; then
    printf 'fm-lint: begin %s (shard %s, %s mode)\n' \
      "$path" "$shard_index" "${FM_LINT_INTERNAL_MODE:-unknown}" >&2
  fi
  fm_lint_exec_root "$path" "$root_out" "$root_err" "$rss_file" \
    "$FM_LINT_INTERNAL_ROOT_SECS" "${FM_LINT_WORKER_ARGS[@]}"
  invocation_rc=$FM_LINT_LAST_RC
  reason=$(fm_lint_classify_root "$invocation_rc" "$root_err")
  initial_rc=$invocation_rc
  initial_reason=$reason
  # Side by side, a root gets only its share of the run's memory budget. One
  # that passes its share is not judged here: it runs again alone, after the
  # shared roots, with the whole budget.
  if [ "$reason" = memory-limit ] && [ "${FM_LINT_INTERNAL_SHARED:-0}" = 1 ]; then
    printf '%s\t%s\n' "$index" "$path" >> "$output_dir/deferred.$shard_index"
    printf 'fm-lint: %s passed its %s KiB share of the memory budget beside another file; ran it again alone\n' \
      "$path" "$FM_LINT_INTERNAL_MEMORY_KIB" >> "$output_dir/alone-notes.$shard_index"
    end_ms=$(fm_lint_now_ms)
    if [ -n "${FM_LINT_INTERNAL_ROOTS_LOG:-}" ]; then
      printf 'end\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$index" "$path" "$shard_index" "${FM_LINT_INTERNAL_MODE:-}" \
        "$start_ms" "$end_ms" "$((end_ms - start_ms))" "$invocation_rc" shared-limit \
        "$(fm_lint_root_rss "$rss_file")" "$final_follow_sources" "$(fm_lint_root_footprint "$rss_file")" \
        >> "$FM_LINT_INTERNAL_ROOTS_LOG"
    fi
    return 0
  fi
  # The retry spends what is left of this root's one deadline rather than a
  # fresh one, so both attempts together still fit the budget CI sized its job
  # timeout around.
  fallback_secs=$(( (start_ms + FM_LINT_INTERNAL_ROOT_SECS * 1000 - $(fm_lint_now_ms)) / 1000 ))
  case "$reason" in memory|memory-limit) memory_failure=1 ;; *) memory_failure=0 ;; esac
  if [ "$memory_failure" -eq 1 ] \
    && [ "${FM_LINT_INTERNAL_FOLLOW_SOURCES:-1}" -eq 1 ] \
    && [ "${FM_LINT_INTERNAL_BOUNDED:-none}" != none ] \
    && [ "$fallback_secs" -lt 1 ]; then
    printf 'fm-lint: %s hit the memory ceiling with --external-sources (reason=%s rc=%s); no time left in its %ss deadline to retry without it\n' \
      "$path" "$initial_reason" "$initial_rc" "$FM_LINT_INTERNAL_ROOT_SECS" >> "$output_dir/shard.$shard_index.out"
    rss_kib=$(fm_lint_root_rss "$rss_file")
    footprint_kib=$(fm_lint_root_footprint "$rss_file")
    cat "$root_out" "$root_err" >> "$output_dir/shard.$shard_index.out"
  elif [ "$memory_failure" -eq 1 ] \
    && [ "${FM_LINT_INTERNAL_FOLLOW_SOURCES:-1}" -eq 1 ]; then
    fallback_args=()
    for arg in "${FM_LINT_WORKER_ARGS[@]}"; do
      [ "$arg" = --external-sources ] || fallback_args+=("$arg")
    done
    [ -z "$LOCAL_NOX_EXCLUDE" ] || fallback_args+=("--exclude=$LOCAL_NOX_EXCLUDE")
    fm_lint_exec_root "$path" "$fallback_out" "$fallback_err" "$fallback_rss" \
      "$fallback_secs" "${fallback_args[@]}"
    final_follow_sources=0
    final_err=$fallback_err
    invocation_rc=$FM_LINT_LAST_RC
    reason=$(fm_lint_classify_root "$invocation_rc" "$fallback_err")
    rss_kib=$(fm_lint_max_root_rss \
      "$(fm_lint_root_rss "$rss_file")" "$(fm_lint_root_rss "$fallback_rss")")
    footprint_kib=$(fm_lint_max_root_rss \
      "$(fm_lint_root_footprint "$rss_file")" "$(fm_lint_root_footprint "$fallback_rss")")
    printf 'fm-lint: %s hit the memory ceiling with --external-sources (reason=%s rc=%s); retried without it' \
      "$path" "$initial_reason" "$initial_rc" >> "$output_dir/shard.$shard_index.out"
    if [ "$reason" = ok ]; then
      reason=memory-fallback
      invocation_rc=0
      printf '; fallback passed with cross-file codes excluded (%s); not checked by that retry: the files it sources and those cross-file codes\n' "$LOCAL_NOX_EXCLUDE" \
        >> "$output_dir/shard.$shard_index.out"
    else
      printf '; fallback reason=%s rc=%s\n' "$reason" "$invocation_rc" \
        >> "$output_dir/shard.$shard_index.out"
    fi
    cat "$fallback_out" "$fallback_err" >> "$output_dir/shard.$shard_index.out"
  else
    rss_kib=$(fm_lint_root_rss "$rss_file")
    footprint_kib=$(fm_lint_root_footprint "$rss_file")
    cat "$root_out" "$root_err" >> "$output_dir/shard.$shard_index.out"
  fi
  end_ms=$(fm_lint_now_ms)
  duration_ms=$((end_ms - start_ms))
  not_checked=$(fm_lint_not_checked_reason "$reason")
  if [ "$reason" = memory-limit ]; then
    # The watchdog's own reading when it ended the root, from the last attempt.
    ended_kib=$(sed -n 's/.* reached a memory footprint of \([0-9][0-9]*\) KiB, over its limit.*/\1/p' \
      "$final_err" 2>/dev/null | tail -n 1)
    [ -z "$ended_kib" ] || not_checked="$not_checked; ended at a reading of $ended_kib KiB"
  fi
  if [ -n "$not_checked" ]; then
    printf 'fm-lint: %s not checked: %s\n' "$path" "$not_checked" \
      >> "$output_dir/shard.$shard_index.out"
    # A limit that ended the root must never read as a pass.
    [ "$invocation_rc" -ne 0 ] || invocation_rc=2
  fi
  if [ -n "${FM_LINT_INTERNAL_ROOTS_LOG:-}" ]; then
    printf 'end\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$index" "$path" "$shard_index" "${FM_LINT_INTERNAL_MODE:-}" \
      "$start_ms" "$end_ms" "$duration_ms" "$invocation_rc" "$reason" "$rss_kib" "$final_follow_sources" \
      "$footprint_kib" >> "$FM_LINT_INTERNAL_ROOTS_LOG"
  fi
  if [ "${FM_LINT_INTERNAL_PROGRESS:-0}" = 1 ] || [ -n "$not_checked" ]; then
    printf 'fm-lint: end %s reason=%s rc=%s duration_ms=%s rss_kib=%s footprint_kib=%s\n' \
      "$path" "$reason" "$invocation_rc" "$duration_ms" "$rss_kib" "$footprint_kib" >&2
  fi
  return "$invocation_rc"
}

fm_lint_worker() {  # <manifest> <output-dir> <shard-index>
  local manifest=$1 output_dir=$2 shard_index=$3 tab entry index path output invocation_rc rc=0
  local -a root_entries
  root_entries=()
  tab=$(printf '\t')
  while IFS="$tab" read -r index path || [ -n "${index:-}${path:-}" ]; do
    [ -n "${index:-}" ] || continue
    root_entries+=("$index	$path")
  done < "$manifest"
  output="$output_dir/shard.$shard_index"
  if [ "${#root_entries[@]}" -gt 0 ]; then
    trap 'fm_lint_worker_stop; exit 129' HUP
    trap 'fm_lint_worker_stop; exit 130' INT
    trap 'fm_lint_worker_stop; exit 143' TERM
    FM_LINT_WORKER_ARGS=(--norc)
    if [ "${FM_LINT_INTERNAL_FOLLOW_SOURCES:-1}" -eq 1 ]; then
      FM_LINT_WORKER_ARGS+=(--external-sources)
    fi
    if [ -n "${FM_LINT_INTERNAL_EXCLUDE:-}" ]; then
      FM_LINT_WORKER_ARGS+=(--exclude="$FM_LINT_INTERNAL_EXCLUDE")
    fi
    if [ "${FM_LINT_INTERNAL_FAST:-0}" -eq 1 ]; then
      FM_LINT_WORKER_ARGS+=(--extended-analysis=false)
    fi
    : > "$output.out"
    for entry in "${root_entries[@]}"; do
      index=${entry%%"$tab"*}
      path=${entry#*"$tab"}
      invocation_rc=0
      fm_lint_run_root "$index" "$path" "$output_dir" "$shard_index" || invocation_rc=$?
      if [ "$rc" -eq 0 ] && [ "$invocation_rc" -ne 0 ]; then
        rc=$invocation_rc
      fi
    done
    trap - HUP INT TERM
  else
    : > "$output.out"
  fi
  printf '%s\n' "$rc" > "$output.rc"
  return "$rc"
}

# Private subprocess mode used only by the bounded parent above.
if [ "${1:-}" = "--internal-worker" ]; then
  [ "${FM_LINT_INTERNAL:-}" = 1 ] || {
    printf 'fm-lint.sh: --internal-worker is private to the lint owner.\n' >&2
    exit 2
  }
  [ "$#" -eq 4 ] && [ -n "${FM_LINT_SHELLCHECK:-}" ] || exit 2
  fm_lint_worker "$2" "$3" "$4"
  exit $?
fi

# Private per-root payload mode used only by the bounded runner above: apply
# the per-process address-space limit (a positive KiB count), then exec
# /usr/bin/time for the per-root peak-RSS record when it is available, else the
# tool itself. A limit the host cannot apply exits 97 so the parent reports
# limit-unavailable instead of running uncapped.
if [ "${1:-}" = "--internal-root" ]; then
  [ "${FM_LINT_INTERNAL:-}" = 1 ] || {
    printf 'fm-lint.sh: --internal-root is private to the lint owner.\n' >&2
    exit 2
  }
  [ "$#" -ge 4 ] || exit 2
  internal_rss_file=$2
  internal_memory_kib=$3
  shift 3
  case "$internal_memory_kib" in
    ''|0*|*[!0-9]*)
      printf 'fm-lint.sh: --internal-root memory limit must be a positive KiB count, got %s\n' \
        "$internal_memory_kib" >&2
      exit 2
      ;;
  esac
  # On macOS the watchdog above this process limits the group's footprint,
  # because the host does not apply an address-space limit.
  if [ "${FM_LINT_INTERNAL_MEMORY_KIND:-}" != footprint ]; then
    ulimit -v "$internal_memory_kib" 2>/dev/null || {
      printf 'fm-lint.sh: per-root memory limit %s KiB is not enforceable on this host\n' \
        "$internal_memory_kib" >&2
      exit 97
    }
  fi
  if [ -x /usr/bin/time ]; then
    if [ "$(uname)" = Darwin ]; then
      exec /usr/bin/time -l -o "$internal_rss_file" "$@"
    fi
    exec /usr/bin/time -f 'max_rss_kib=%M' -o "$internal_rss_file" "$@"
  fi
  exec "$@"
fi

# Private bounded-run mode used only by the per-root runner above: the caller
# has already moved this process into its own group, so re-enter through SELF
# keeps the watchdog out of the worker's killable group while resolving the
# shared fm_exec_timed implementation through the same source path.
if [ "${1:-}" = "--internal-timed" ]; then
  [ "${FM_LINT_INTERNAL:-}" = 1 ] || {
    printf 'fm-lint.sh: --internal-timed is private to the lint owner.\n' >&2
    exit 2
  }
  [ "$#" -ge 4 ] || exit 2
  declare -F fm_exec_timed >/dev/null 2>&1 || {
    printf 'fm-lint.sh: fm-timeout-lib.sh is required for bounded runs.\n' >&2
    exit 127
  }
  fm_exec_timed "$2" "$3" "${@:4}"
fi

# A private mode must never reach the owner body below. Bash answers an
# expansion error inside a top-level compound command by discarding that whole
# command, its trailing `exit` included, and resuming at the next one, so a
# worker that hit one would run as a fresh owner, launch workers of its own,
# and fork without bound. This separate top-level command stops that.
case "${1:-}" in
  --internal-*)
    printf 'fm-lint.sh: private mode %s did not exit; refusing to continue as the lint owner\n' "$1" >&2
    exit 70
    ;;
esac

if [ "${1:-}" = "--required-version" ]; then
  printf '%s\n' "$REQUIRED_SHELLCHECK"
  exit 0
fi

fm_lint_usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$SELF"
}

# Default no-args lint also validates GitHub workflows. Explicit paths stay a
# ShellCheck-only override so callers can target one shell root.
fm_lint_run_workflows() {
  [ "$EXPLICIT_PATHS" -eq 0 ] || return 0
  "$SELF_DIR/fm-lint-workflows.sh"
}

# Backend adapters belong behind tasks-axi. Keep direct Beads CLI invocations
# out of firstmate's core scripts so every configured backend follows the same
# lifecycle path.
fm_lint_run_backend_purity() {
  local findings path canonical
  local -a purity_roots
  purity_roots=()
  if [ "$EXPLICIT_PATHS" -eq 0 ]; then
    purity_roots=(bin/*.sh bin/backends/*.sh)
  else
    for path in "${ROOTS[@]}"; do
      [ -f "$path" ] || continue
      # shellcheck disable=SC2016 # Perl, not the shell, expands $ARGV.
      canonical=$("$PERL_BIN" -MCwd=realpath -e '
        my $resolved = realpath($ARGV[0]);
        exit 1 unless defined $resolved;
        print $resolved;
      ' "$path" 2>/dev/null) || continue
      case "$canonical" in
        "$ROOT"/bin/*.sh|"$ROOT"/bin/backends/*.sh)
          purity_roots+=("$canonical")
          ;;
      esac
    done
  fi
  [ "${#purity_roots[@]}" -gt 0 ] || return 0
  findings=$(LC_ALL=C awk '
    function hex_value(character) {
      return index("0123456789abcdef", tolower(character)) - 1
    }
    function ansi_number(digits, base,    i, value) {
      value=0
      for (i=1; i <= length(digits); i++) value=value * base + hex_value(substr(digits, i, 1))
      return value
    }
    # Non-printable and non-ASCII bytes can never spell the bd command, so a
    # placeholder keeps them from colliding into it.
    function ansi_character(value) {
      if (value < 32 || value > 126) return "?"
      return sprintf("%c", value)
    }
    function invokes_bd(segment) {
      sub(/^[[:space:]]+/, "", segment)
      while (1) {
        previous=segment
        sub(/^(if|then|elif|else|while|until|do)[[:space:]]+/, "", segment)
        sub(/^![[:space:]]+/, "", segment)
        sub(/^(command|exec)[[:space:]]+/, "", segment)
        sub(/^[[:alpha:]_][[:alnum:]_]*=[^[:space:]]+[[:space:]]+/, "", segment)
        if (segment ~ /^env[[:space:]]+/) {
          sub(/^env[[:space:]]+/, "", segment)
          while (1) {
            if (segment ~ /^--[[:space:]]+/) {
              sub(/^--[[:space:]]+/, "", segment)
              break
            }
            if (segment ~ /^(-u|--unset|-C|--chdir|-S|--split-string|--argv0)[[:space:]]+[^[:space:]]+[[:space:]]+/) {
              sub(/^(-u|--unset|-C|--chdir|-S|--split-string|--argv0)[[:space:]]+[^[:space:]]+[[:space:]]+/, "", segment)
              continue
            }
            if (segment ~ /^--(unset|chdir|split-string|argv0)=[^[:space:]]+[[:space:]]+/) {
              sub(/^--(unset|chdir|split-string|argv0)=[^[:space:]]+[[:space:]]+/, "", segment)
              continue
            }
            if (segment ~ /^(-i|--ignore-environment|-0|--null|-v|--debug)[[:space:]]+/) {
              sub(/^(-i|--ignore-environment|-0|--null|-v|--debug)[[:space:]]+/, "", segment)
              continue
            }
            if (segment ~ /^[[:alpha:]_][[:alnum:]_]*=[^[:space:]]+[[:space:]]+/) {
              sub(/^[[:alpha:]_][[:alnum:]_]*=[^[:space:]]+[[:space:]]+/, "", segment)
              continue
            }
            break
          }
        }
        if (segment == previous) break
      }
      command_word=""
      quote=""
      ansi=0
      for (position=1; position <= length(segment); position++) {
        character=substr(segment, position, 1)
        if (quote == "") {
          if (character ~ /[[:space:]]/) break
          if (character == "$" && position < length(segment)) {
            next_character=substr(segment, position + 1, 1)
            if (next_character == "\"" || next_character == sprintf("%c", 39)) {
              position++
              quote=next_character
              ansi=(next_character == sprintf("%c", 39)) ? 1 : 0
              continue
            }
          }
          if (character == "\"" || character == sprintf("%c", 39)) {
            quote=character
            ansi=0
            continue
          }
          if (character == "\\") {
            position++
            if (position > length(segment)) return 0
            character=substr(segment, position, 1)
          }
          command_word=command_word character
          continue
        }
        if (character == quote) {
          quote=""
          ansi=0
          continue
        }
        if (character == "\\" && (quote == "\"" || ansi)) {
          position++
          if (position > length(segment)) return 0
          escape=substr(segment, position, 1)
          if (ansi) {
            # ANSI-C quoting decodes escapes, so an encoded spelling of the
            # command still runs bd and must be decoded here to be caught.
            value=-1
            if (escape == "x" || escape == "u" || escape == "U") {
              max_digits=2
              if (escape == "u") max_digits=4
              if (escape == "U") max_digits=8
              digits=""
              while (length(digits) < max_digits && position < length(segment)) {
                digit=substr(segment, position + 1, 1)
                if (digit !~ /[0-9A-Fa-f]/) break
                digits=digits digit
                position++
              }
              if (digits == "") {
                # An escape prefix with no digits yields the prefix character.
                command_word=command_word escape
                continue
              }
              value=ansi_number(digits, 16)
            } else if (escape ~ /[0-7]/) {
              digits=escape
              while (length(digits) < 3 && position < length(segment)) {
                digit=substr(segment, position + 1, 1)
                if (digit !~ /[0-7]/) break
                digits=digits digit
                position++
              }
              value=ansi_number(digits, 8)
            }
            if (value >= 0) {
              if (value == 0) {
                # NUL truncates the bash word.
                quote=""
                break
              }
              command_word=command_word ansi_character(value)
              continue
            }
            if (escape == "c") {
              # Control characters can never spell the bd command.
              if (position < length(segment)) position++
              command_word=command_word "?"
              continue
            }
            if (escape ~ /^[abeEfnrtv]$/) {
              command_word=command_word "?"
              continue
            }
            # Remaining ANSI-C escapes keep their character, and bash drops
            # the backslash before any other character.
            command_word=command_word escape
            continue
          }
          character=escape
        }
        command_word=command_word character
      }
      if (quote != "") return 0
      return command_word ~ /(^|\/)bd$/
    }
    function split_commands(line, segments,   position, character, quote, current, count) {
      delete segments
      count=0
      current=""
      quote=""
      for (position=1; position <= length(line); position++) {
        character=substr(line, position, 1)
        if (quote != "") {
          current=current character
          if (character == quote) {
            quote=""
          } else if (quote == "\"" && character == "\\") {
            position++
            if (position <= length(line)) current=current substr(line, position, 1)
          }
          continue
        }
        if (character == "\\") {
          current=current character
          position++
          if (position <= length(line)) current=current substr(line, position, 1)
          continue
        }
        if (character == "\"" || character == sprintf("%c", 39)) {
          quote=character
          current=current character
          continue
        }
        if (character ~ /[();|&{}]/) {
          segments[++count]=current
          current=""
          continue
        }
        current=current character
      }
      if (quote != "") return split(line, segments, /[();|&{}]+/)
      segments[++count]=current
      return count
    }
    /^[[:space:]]*#/ { next }
    {
      count=split_commands($0, segments)
      for (i=1; i<=count; i++) {
        if (invokes_bd(segments[i])) {
          print FILENAME ":" FNR ": direct Beads CLI invocation bypasses tasks-axi"
          break
        }
      }
    }
  ' "${purity_roots[@]}")
  [ -z "$findings" ] || {
    printf '%s\n' "$findings" >&2
    return 1
  }
}

JOBS=${FM_LINT_JOBS:-2}
TELEMETRY=${FM_LINT_TELEMETRY:-}
FAST=0
ANALYSIS_MODE=full
PARTITION=
PARTITION_REQUESTED=0
FORCE_CHANGED=0
LIST_FILES=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --jobs)
      [ "$#" -ge 2 ] || { printf 'fm-lint.sh: --jobs requires 1 or 2.\n' >&2; exit 2; }
      JOBS=$2
      shift 2
      ;;
    --jobs=*)
      JOBS=${1#*=}
      shift
      ;;
    --telemetry)
      [ "$#" -ge 2 ] || { printf 'fm-lint.sh: --telemetry requires a path.\n' >&2; exit 2; }
      TELEMETRY=$2
      shift 2
      ;;
    --telemetry=*)
      TELEMETRY=${1#*=}
      shift
      ;;
    --partition)
      [ "$#" -ge 2 ] || { printf 'fm-lint.sh: --partition requires <k>of<n>.\n' >&2; exit 2; }
      PARTITION=$2
      PARTITION_REQUESTED=1
      shift 2
      ;;
    --partition=*)
      PARTITION=${1#*=}
      PARTITION_REQUESTED=1
      shift
      ;;
    --changed)
      FORCE_CHANGED=1
      shift
      ;;
    --fast)
      FAST=1
      ANALYSIS_MODE=fast
      shift
      ;;
    --list-files)
      LIST_FILES=1
      shift
      ;;
    --help|-h)
      fm_lint_usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    *) break ;;
  esac
done

case "$JOBS" in
  1|2) ;;
  *) printf 'fm-lint.sh: jobs must be 1 or 2, got %s.\n' "$JOBS" >&2; exit 2 ;;
esac

PARTITION_INDEX=
PARTITION_COUNT=
case "$PARTITION" in
  '')
    if [ "$PARTITION_REQUESTED" -eq 1 ]; then
      printf 'fm-lint.sh: --partition requires <k>of<n>.\n' >&2
      exit 2
    fi
    ;;
  *of*)
    PARTITION_INDEX=${PARTITION%%of*}
    PARTITION_COUNT=${PARTITION#*of}
    case "$PARTITION_INDEX" in ''|*[!0-9]*|0) PARTITION_INDEX=invalid ;; esac
    case "$PARTITION_COUNT" in ''|*[!0-9]*|0) PARTITION_COUNT=invalid ;; esac
    if [ "$PARTITION_INDEX" = invalid ] || [ "$PARTITION_COUNT" = invalid ] \
      || [ "$PARTITION_INDEX" -gt "$PARTITION_COUNT" ]; then
      printf 'fm-lint.sh: --partition must be <k>of<n> with 1 <= k <= n, got %s.\n' "$PARTITION" >&2
      exit 2
    fi
    if [ "$FAST" -eq 1 ] || [ "$#" -gt 0 ]; then
      printf 'fm-lint.sh: --partition cannot combine with --fast or explicit paths.\n' >&2
      exit 2
    fi
    ;;
  *) printf 'fm-lint.sh: --partition must be <k>of<n>, got %s.\n' "$PARTITION" >&2; exit 2 ;;
esac

if [ "$FAST" -eq 1 ] && { [ "${GITHUB_ACTIONS:-}" = true ] || [ "${CI:-}" = true ]; }; then
  printf 'fm-lint.sh: --fast is local-only; CI uses full ShellCheck analysis.\n' >&2
  exit 2
fi

# fm_lint_changed_base_ref prints the ref to diff the working branch against:
# the local origin/main tracking ref when present, else local main. Returns
# nonzero when neither is resolvable, which the caller treats as "no
# merge-base found" and falls back to a full lint.
fm_lint_changed_base_ref() {
  if git rev-parse --verify -q origin/main >/dev/null 2>&1; then
    printf 'origin/main\n'
    return 0
  fi
  if git rev-parse --verify -q main >/dev/null 2>&1; then
    printf 'main\n'
    return 0
  fi
  return 1
}

# fm_lint_is_canonical_root tests membership in the canonical set (a direct
# *.sh child of bin/, bin/backends/, or tests/) without the shell case
# statement's non-pathname wildcard matching a path separator by accident.
fm_lint_is_canonical_root() {
  local path=$1 dir base
  case "$path" in
    */*) dir=${path%/*}; base=${path##*/} ;;
    *) dir=; base=$path ;;
  esac
  case "$base" in
    *.sh) : ;;
    *) return 1 ;;
  esac
  case "$dir" in
    bin|bin/backends|tests) return 0 ;;
    *) return 1 ;;
  esac
}

CHANGED_MODE=0
EXPLICIT_PATHS=0
FOLLOW_SOURCES=1
EXCLUDE_CODES=
fm_lint_collect_changed_roots() {  # <merge-base>
  local merge_base=$1 changed_path
  ROOTS=()
  while IFS= read -r -d '' changed_path; do
    fm_lint_is_canonical_root "$changed_path" || continue
    [ -f "$changed_path" ] || continue
    ROOTS+=("$changed_path")
  done < <(git diff --name-only --diff-filter=ACMR -z "$merge_base" -- 2>/dev/null | LC_ALL=C sort -z)
}

# git diff --name-only drops a rename's old path, and --diff-filter=ACMR drops
# deletions, so both upgrade checks walk name-status ACDMR and treat a rename
# or copy as both of its paths.
fm_lint_changed_paths() {  # <merge-base>
  local merge_base=$1 status p1 p2
  while IFS=$'\t' read -r status p1 p2; do
    [ -n "$status" ] || continue
    case "$status" in
      R*|C*)
        [ -n "$p1" ] && printf '%s\n' "$p1"
        [ -n "$p2" ] && printf '%s\n' "$p2"
        ;;
      *)
        [ -n "$p1" ] && printf '%s\n' "$p1"
        ;;
    esac
  done < <(git diff --name-status --diff-filter=ACDMR "$merge_base" -- 2>/dev/null)
}

# Changing the lint owner, its pinned installers, or the bounds watchdog is a
# definition change: a PR that only lists those files still needs the full
# canonical, source-aware gate rather than a changed-file subset. A delete or
# rename of any of those paths counts, including the old name of a rename.
fm_lint_is_definition_path() {  # <path>
  case "$1" in
    bin/fm-lint.sh|bin/fm-lint-workflows.sh|bin/fm-install-shellcheck.sh|bin/fm-install-actionlint.sh|bin/fm-timeout-lib.sh)
      return 0
      ;;
  esac
  return 1
}

fm_lint_definition_changed() {  # <merge-base>
  local merge_base=$1 path
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    fm_lint_is_definition_path "$path" && return 0
  done < <(fm_lint_changed_paths "$merge_base")
  return 1
}

# A changed canonical file that another canonical script sources (via a
# `# shellcheck source=` directive) can introduce a ShellCheck finding only in
# that unchanged consumer. Changed-file lint would miss it and leave main's
# full gate red, so those PRs take the full set like a lint-definition change.
# Resolve targets lexically so a deleted or renamed-away helper still matches;
# walk the merge-base source graph when git can list that tree.
fm_lint_resolve_source_target() {  # <consumer> <target>
  local consumer=$1 target=$2 dir
  case "$target" in
    ''|/dev/null|/*) return 1 ;;
  esac
  case "$target" in
    */*)
      printf '%s\n' "$target"
      return 0
      ;;
  esac
  dir=$(dirname "$consumer")
  printf '%s/%s\n' "$dir" "$target"
}

fm_lint_source_targets_from_text() {
  awk '
    /^[[:space:]]*# shellcheck source=/ {
      target=$0
      sub(/^[[:space:]]*# shellcheck source=/, "", target)
      sub(/[[:space:]].*$/, "", target)
      print target
    }
  '
}

fm_lint_sourced_helper_changed() {  # <merge-base>
  local merge_base=$1 consumer target resolved changed consumers body
  changed=$(fm_lint_changed_paths "$merge_base") || return 1
  [ -n "$changed" ] || return 1
  consumers=$(git ls-tree -r --name-only "$merge_base" 2>/dev/null \
    | grep -E '^(bin/[^/]+\.sh|bin/backends/[^/]+\.sh|tests/[^/]+\.sh)$' || true)
  if [ -z "$consumers" ]; then
    consumers=$(printf '%s\n' bin/*.sh bin/backends/*.sh tests/*.sh)
  fi
  while IFS= read -r consumer; do
    [ -n "$consumer" ] || continue
    if ! body=$(git show "$merge_base:$consumer" 2>/dev/null); then
      [ -f "$consumer" ] || continue
      body=$(cat "$consumer")
    fi
    while IFS= read -r target; do
      resolved=$(fm_lint_resolve_source_target "$consumer" "$target") || continue
      [ "$resolved" != "$consumer" ] || continue
      printf '%s\n' "$changed" | grep -Fxq "$resolved" || continue
      return 0
    done < <(printf '%s\n' "$body" | fm_lint_source_targets_from_text)
  done <<EOF
$consumers
EOF
  return 1
}

if [ "$#" -gt 0 ]; then
  EXPLICIT_PATHS=1
  ROOTS=("$@")
else
  full_lint=1
  merge_base=
  want_changed=0
  if [ "$FORCE_CHANGED" -eq 1 ]; then
    want_changed=1
  elif [ -z "$PARTITION" ] && [ "${GITHUB_ACTIONS:-}" != true ] && [ "${CI:-}" != true ] \
    && command -v git >/dev/null 2>&1 \
    && git rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    && [ "$(git rev-parse --abbrev-ref HEAD 2>/dev/null)" != main ]; then
    want_changed=1
  fi
  if [ "$want_changed" -eq 1 ]; then
    base_ref=$(fm_lint_changed_base_ref) || base_ref=
    [ -z "$base_ref" ] || merge_base=$(git merge-base "$base_ref" HEAD 2>/dev/null) || merge_base=
    if [ -n "$merge_base" ]; then
      if fm_lint_definition_changed "$merge_base"; then
        printf 'fm-lint.sh: lint definition files changed; using full canonical lint\n' >&2
        full_lint=1
      elif fm_lint_sourced_helper_changed "$merge_base"; then
        printf 'fm-lint.sh: a sourced helper changed; using full canonical lint\n' >&2
        full_lint=1
      else
        full_lint=0
      fi
    elif [ "$FORCE_CHANGED" -eq 1 ]; then
      printf 'fm-lint.sh: --changed needs a merge-base against origin/main or main.\n' >&2
      exit 2
    fi
  fi

  if [ "$full_lint" -eq 1 ]; then
    ROOTS=(bin/*.sh bin/backends/*.sh tests/*.sh)
  else
    CHANGED_MODE=1
    fm_lint_collect_changed_roots "$merge_base"
  fi
fi
if [ "$CHANGED_MODE" -eq 1 ] && [ "$FAST" -eq 0 ] && [ "$FORCE_CHANGED" -eq 0 ]; then
  FOLLOW_SOURCES=0
  EXCLUDE_CODES=$LOCAL_NOX_EXCLUDE
  ANALYSIS_MODE=local
fi
# Stable largest-first packing is shared by cross-runner partition selection
# and the two local workers. Weights are a scheduling proxy, never a skip rule.
TAB=$(printf '\t')
fm_lint_root_weights() {
  local index=1 path weight
  for path in "${ROOTS[@]}"; do
    case "$path" in
      *"$TAB"*|*$'\n'*)
        printf 'fm-lint.sh: paths containing tabs or newlines are not supported: %s\n' "$path" >&2
        return 2
        ;;
    esac
    weight=1
    if [ -f "$path" ]; then
      weight=$(wc -c < "$path" 2>/dev/null | tr -d '[:space:]')
    fi
    case "$weight" in ''|*[!0-9]*) weight=1 ;; esac
    printf '%s\t%s\t%s\n' "$weight" "$index" "$path"
    index=$((index + 1))
  done
}

if [ -n "$PARTITION" ] && [ "${#ROOTS[@]}" -gt 0 ]; then
  PARTITION_ROOTS=()
  partition_weights=$(fm_lint_root_weights) || exit $?
  while IFS="$TAB" read -r index path; do
    PARTITION_ROOTS+=("$path")
  done < <(printf '%s\n' "$partition_weights" | LC_ALL=C sort -t "$TAB" -k1,1nr -k2,2n | awk -F '\t' -v want="$PARTITION_INDEX" -v n="$PARTITION_COUNT" '
    {
      best = 1
      for (i = 2; i <= n; i++) {
        if (load[i] + 0 < load[best] + 0) best = i
      }
      load[best] += $1
      if (best == want) print $2 "\t" $3
    }
  ' | LC_ALL=C sort -t "$TAB" -k1,1n)
  if [ "${#PARTITION_ROOTS[@]}" -gt 0 ]; then
    ROOTS=("${PARTITION_ROOTS[@]}")
  else
    ROOTS=()
  fi
fi
ROOT_COUNT=${#ROOTS[@]}

if [ "$LIST_FILES" -eq 1 ]; then
  [ "$#" -eq 0 ] || {
    printf 'fm-lint.sh: --list-files does not accept explicit paths.\n' >&2
    exit 2
  }
  [ "$ROOT_COUNT" -eq 0 ] || printf '%s\n' "${ROOTS[@]}"
  exit 0
fi

if ! command -v shellcheck >/dev/null 2>&1; then
  printf 'fm-lint.sh: ShellCheck not found; install ShellCheck %s with bin/fm-install-shellcheck.sh <destination-directory> and put that directory on PATH.\n' \
    "$REQUIRED_SHELLCHECK" >&2
  exit 1
fi
unset SHELLCHECK_OPTS
SHELLCHECK_BIN=$(command -v shellcheck)
if ! PERL_BIN=$(command -v perl); then
  printf 'fm-lint.sh: perl is required for bounded worker cleanup.\n' >&2
  exit 127
fi
resolved=$("$SHELLCHECK_BIN" --version | awk '/^version:/ {print $2; exit}')
printf 'fm-lint.sh: ShellCheck %s (pinned %s)\n' "$resolved" "$REQUIRED_SHELLCHECK" >&2
if [ "$resolved" != "$REQUIRED_SHELLCHECK" ]; then
  printf 'fm-lint.sh: ShellCheck %s required for CI parity, found %s. Install %s with bin/fm-install-shellcheck.sh <destination-directory>.\n' \
    "$REQUIRED_SHELLCHECK" "$resolved" "$REQUIRED_SHELLCHECK" >&2
  exit 1
fi
if [ "$FAST" -eq 1 ]; then
  printf 'fm-lint.sh: fast local mode; ShellCheck extended analysis disabled\n' >&2
elif [ "$FOLLOW_SOURCES" -eq 0 ]; then
  printf 'fm-lint.sh: local changed-file mode; ShellCheck source following disabled\n' >&2
else
  printf 'fm-lint.sh: full ShellCheck extended analysis enabled\n' >&2
fi

if [ "$ROOT_COUNT" -eq 0 ]; then
  if [ -n "$PARTITION" ]; then
    printf 'fm-lint.sh: no lint targets in this partition\n'
  elif [ "$CHANGED_MODE" -eq 1 ]; then
    printf 'fm-lint.sh: no changed lint targets\n'
  else
    printf 'fm-lint.sh: no lint targets\n'
  fi
fi

if [ -n "$TELEMETRY" ]; then
  telemetry_parent=$(dirname "$TELEMETRY")
  [ -d "$telemetry_parent" ] || {
    printf 'fm-lint.sh: telemetry directory does not exist: %s\n' "$telemetry_parent" >&2
    exit 2
  }
fi

# Per-root bounded-execution envelope. On macOS every root is bounded by
# default; elsewhere only under FM_LINT_REQUIRE_BOUNDS=1. A bounded run probes
# the watchdog, and off macOS checks that the host accepts ulimit -v, before
# any root starts; failed checks refuse with a named error, so a bounded run
# never lints uncapped. An unbounded run (off macOS without the flag) still
# runs each root alone in its own ShellCheck process.
ROOT_GRACE=${FM_LINT_ROOT_GRACE:-5}
if [ "$(uname -s)" = Darwin ]; then
  # macOS does not apply ulimit -v, and resident size hides compressed
  # memory, so the watchdog limits each root's physical footprint instead
  # (bin/fm-timeout-lib.sh). Here FM_LINT_ROOT_MEMORY_KIB is the budget of
  # one whole run, default 8 GiB: roots side by side share it equally (4 GiB
  # each with the two default workers), and a root that passes its share
  # runs again alone with all of it. So one run never holds more than 8 GiB
  # of a 24 GB Mac, leaving two thirds of it for other work. Readings on a
  # 24 GB Mac with sources followed: bin/fm-spawn.sh about 21 GB,
  # bin/fm-watch.sh about 11 GB, tests/fm-progress-sweep.test.sh about 34 GB.
  # Those cannot fit any budget that leaves the Mac room, so past the budget
  # they take the no-source retry below, and a root that fails that too is
  # reported as not checked with the reading at which it was ended. The 600s
  # deadline is about 4.5 times the slowest root logged on a Mac, 134s for
  # bin/fm-spawn.sh.
  # Raise the budget only on a Mac with memory to spare.
  MEMORY_KIND=footprint
  ROOT_MEMORY_DEFAULT=8388608
  ROOT_SECONDS_DEFAULT=600
  REQUIRE_BOUNDS=1
else
  # 12 GiB of virtual address space per analysis process. ulimit -v caps
  # address space, not resident memory; ShellCheck's GHC runtime reserves about
  # a third of that space, leaving ~8 GiB usable heap per root. Measured x86_64
  # demand for the heaviest roots is near 5.5-6 GiB: the 8 GiB address-space
  # cap's ~5.33 GiB wall caught bin/fm-spawn.sh, bin/fm-teardown.sh,
  # tests/fm-pending-reply.test.sh, and
  # tests/fm-launch-prompt-signals-live-e2e.test.sh. CI runs one root per
  # lint job, so worst-case resident demand is ~8 GiB plus runner overhead,
  # inside the 16 GiB runner. Local lint defaults to two workers; two such
  # caps allow ~16 GiB resident plus host overhead, so use FM_LINT_JOBS=1 on
  # smaller local machines. A root that exceeds its cap fails by name.
  # Never disable, narrow, or redirect source-following to fit a root under
  # the cap. The roots sidecar records each root's peak RSS; roots peaking
  # above about 3 GiB resident are reduction candidates,
  # bin/fm-pending-reply-lib.sh first (its separate dedup fix is PR 5753).
  MEMORY_KIND=address-space
  ROOT_MEMORY_DEFAULT=12582912
  ROOT_SECONDS_DEFAULT=1200
  REQUIRE_BOUNDS=${FM_LINT_REQUIRE_BOUNDS:-0}
fi
ROOT_SECONDS=${FM_LINT_ROOT_SECONDS:-$ROOT_SECONDS_DEFAULT}
ROOT_MEMORY_KIB=${FM_LINT_ROOT_MEMORY_KIB:-$ROOT_MEMORY_DEFAULT}
for bound_pair in \
  "FM_LINT_ROOT_SECONDS=$ROOT_SECONDS" \
  "FM_LINT_ROOT_GRACE=$ROOT_GRACE" \
  "FM_LINT_ROOT_MEMORY_KIB=$ROOT_MEMORY_KIB"; do
  case "${bound_pair#*=}" in
    ''|0*|*[!0-9]*)
      printf 'fm-lint.sh: %s must be a positive integer, got %s.\n' \
        "${bound_pair%%=*}" "${bound_pair#*=}" >&2
      exit 2
      ;;
  esac
done

BOUND_MECH=none
if [ "$ROOT_COUNT" -gt 0 ] && [ "$REQUIRE_BOUNDS" = 1 ]; then
  bounds_problems=()
  if declare -F fm_exec_timed >/dev/null 2>&1; then
    # perl is mandatory above, so fm_exec_timed always takes its perl watchdog.
    BOUND_MECH=perl
  else
    bounds_problems+=('bin/fm-timeout-lib.sh is missing beside fm-lint.sh, so no watchdog is available')
  fi
  if [ "$BOUND_MECH" != none ]; then
    # Exercise the real bound end to end before any root starts: a clean probe
    # must exit 0 and an over-deadline probe must come back as a timeout, so a
    # watchdog that cannot actually bound a command (a perl without
    # Time::HiRes, say) refuses the run here instead of failing every root at
    # run time. A footprint that cannot be read is not refused here: each
    # root then ends by name as not checked.
    probe_rc=0
    ( fm_exec_timed 30 1 true ) >/dev/null 2>&1 || probe_rc=$?
    if [ "$probe_rc" -ne 0 ]; then
      bounds_problems+=("the timeout watchdog could not run a probe command (rc=$probe_rc)")
    else
      probe_rc=0
      ( fm_exec_timed 2 1 sleep 30 ) >/dev/null 2>&1 || probe_rc=$?
      case "$probe_rc" in
        124|137) : ;;
        *) bounds_problems+=("the timeout watchdog did not bound an over-deadline probe (rc=$probe_rc)") ;;
      esac
    fi
  fi
  if [ "$MEMORY_KIND" = address-space ]; then
    ( ulimit -v "$ROOT_MEMORY_KIB" ) 2>/dev/null \
      || bounds_problems+=("per-root memory limit FM_LINT_ROOT_MEMORY_KIB=$ROOT_MEMORY_KIB KiB is not enforceable on this host (ulimit -v)")
  fi
  if [ "${#bounds_problems[@]}" -gt 0 ]; then
    for problem in "${bounds_problems[@]}"; do
      printf 'fm-lint.sh: bounds required but %s.\n' "$problem" >&2
    done
    printf 'fm-lint.sh: refusing to lint uncapped.\n' >&2
    exit 2
  fi
fi

PROGRESS=0
if [ -n "$PARTITION" ]; then
  PROGRESS=1
fi

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-lint.XXXXXX") || exit 1
ACTIVE_PIDS=()
# shellcheck disable=SC2329 # Registered by the EXIT and signal traps below.
fm_lint_cleanup() {
  local pid
  for pid in "${ACTIVE_PIDS[@]:-}"; do
    [ -n "$pid" ] || continue
    kill -TERM -- "-$pid" 2>/dev/null || true
    kill -TERM "$pid" 2>/dev/null || true
  done
  for pid in "${ACTIVE_PIDS[@]:-}"; do
    [ -n "$pid" ] || continue
    kill -KILL -- "-$pid" 2>/dev/null || true
    kill -KILL "$pid" 2>/dev/null || true
  done
  for pid in "${ACTIVE_PIDS[@]:-}"; do
    [ -n "$pid" ] && wait "$pid" 2>/dev/null || true
  done
  rm -rf "$TMP_ROOT"
}
trap fm_lint_cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

WEIGHTS="$TMP_ROOT/weights"
OUTPUT_DIR="$TMP_ROOT/output"
mkdir -p "$OUTPUT_DIR"

# The roots log is the retained per-root lifecycle sidecar; beside --telemetry
# it survives as ${TELEMETRY%.tsv}.roots.tsv even when a run is killed
# mid-flight.
if [ -n "$TELEMETRY" ]; then
  ROOTS_LOG=${TELEMETRY%.tsv}.roots.tsv
else
  ROOTS_LOG=$TMP_ROOT/roots.tsv
fi
: > "$ROOTS_LOG"
if [ "$BOUND_MECH" != none ]; then
  bounds_applied=1
  root_deadline_meta=$ROOT_SECONDS
  root_grace_meta=$ROOT_GRACE
  root_memory_meta=$ROOT_MEMORY_KIB
  root_memory_kind_meta=$MEMORY_KIND
else
  bounds_applied=0
  root_deadline_meta=unbounded
  root_grace_meta=unbounded
  root_memory_meta=unbounded
  root_memory_kind_meta=unbounded
fi
{
  printf 'format\t%s\n' 'fm-lint-roots-v1'
  printf 'meta\t%s\t%s\n' 'shellcheck_version' "$resolved"
  printf 'meta\t%s\t%s\n' 'platform' "$(uname -s) $(uname -m)"
  printf 'meta\t%s\t%s\n' 'image_os' "${ImageOS:-unknown}"
  printf 'meta\t%s\t%s\n' 'image_version' "${ImageVersion:-unknown}"
  printf 'meta\t%s\t%s\n' 'mode' "$ANALYSIS_MODE"
  printf 'meta\t%s\t%s\n' 'partition' "${PARTITION:-all}"
  printf 'meta\t%s\t%s\n' 'jobs' "$JOBS"
  printf 'meta\t%s\t%s\n' 'bounds_enforced' "$bounds_applied"
  printf 'meta\t%s\t%s\n' 'root_deadline_seconds' "$root_deadline_meta"
  printf 'meta\t%s\t%s\n' 'root_kill_grace_seconds' "$root_grace_meta"
  printf 'meta\t%s\t%s\n' 'root_memory_limit_kib' "$root_memory_meta"
  printf 'meta\t%s\t%s\n' 'root_memory_limit_kind' "$root_memory_kind_meta"
  printf 'meta\t%s\t%s\n' 'timing_mechanism' "$BOUND_MECH"
} >> "$ROOTS_LOG"

SHARD_COUNT=2
worker=0
while [ "$worker" -lt "$SHARD_COUNT" ]; do
  : > "$TMP_ROOT/manifest.$worker"
  worker=$((worker + 1))
done

WORKER_LOADS=(0 0)
if [ "$ROOT_COUNT" -gt 0 ]; then
  fm_lint_root_weights > "$WEIGHTS" || exit $?

  # Largest-first deterministic greedy assignment balances the two worker
  # queues without affecting replay order. Direct bytes are a stable portable
  # proxy after the expensive dynamic adapter source fan-out is cut.
  LC_ALL=C sort -t "$TAB" -k1,1nr -k2,2n "$WEIGHTS" > "$WEIGHTS.sorted"
  while IFS="$TAB" read -r weight index path; do
    worker=0
    if [ "${WORKER_LOADS[1]}" -lt "${WORKER_LOADS[0]}" ]; then
      worker=1
    fi
    printf '%s\t%s\n' "$index" "$path" >> "$TMP_ROOT/manifest.$worker"
    WORKER_LOADS[worker]=$((WORKER_LOADS[worker] + weight))
  done < "$WEIGHTS.sorted"
  worker=0
  while [ "$worker" -lt "$SHARD_COUNT" ]; do
    LC_ALL=C sort -t "$TAB" -k1,1n "$TMP_ROOT/manifest.$worker" > "$TMP_ROOT/manifest.$worker.sorted"
    mv "$TMP_ROOT/manifest.$worker.sorted" "$TMP_ROOT/manifest.$worker"
    worker=$((worker + 1))
  done
else
  : > "$WEIGHTS"
fi

fm_lint_shellcheck_count() {
  if command -v pgrep >/dev/null 2>&1; then
    pgrep -x shellcheck 2>/dev/null | wc -l | tr -d '[:space:]'
  else
    printf 'unavailable'
  fi
}

fm_lint_load_average() {
  if [ -r /proc/loadavg ]; then
    awk '{print $1 "/" $2 "/" $3}' /proc/loadavg
  elif command -v sysctl >/dev/null 2>&1; then
    sysctl -n vm.loadavg 2>/dev/null | awk '{gsub(/[{}]/, ""); print $1 "/" $2 "/" $3}' || printf 'unavailable'
  else
    printf 'unavailable'
  fi
}

fm_lint_aggregate_cpu() {
  LC_ALL=C ps -A -o %cpu= 2>/dev/null | LC_ALL=C awk '{sum += $1} END {printf "%.2f", sum + 0}'
}

TELEMETRY_START_EPOCH=0
TELEMETRY_SHELLCHECK_START=unavailable
TELEMETRY_LOAD_START=unavailable
TELEMETRY_CPU_START=unavailable
if [ -n "$TELEMETRY" ]; then
  TELEMETRY_START_EPOCH=$(date +%s)
  TELEMETRY_SHELLCHECK_START=$(fm_lint_shellcheck_count)
  TELEMETRY_LOAD_START=$(fm_lint_load_average)
  TELEMETRY_CPU_START=$(fm_lint_aggregate_cpu)
fi

# /usr/bin/time writes its decimal separator in the caller's locale, and on
# macOS truncates a multibyte one such as the Arabic "٫" to its first byte,
# so the summaries read bytes in the C locale and treat any non-digit run
# between the digits as the decimal point.
fm_lint_timing_summary() {  # <timing-file>...
  if [ "$(uname)" = Darwin ]; then
    LC_ALL=C awk '
      function num(s) { gsub(/[^0-9]+/, ".", s); return s + 0 }
      /^real / {v = num($2); wall += v; if (v > max_wall) max_wall=v}
      /^user / {user += num($2)}
      /^sys / {sys_cpu += num($2)}
      /maximum resident set size/ {
        rss=$1 / 1024
        rss_sum += rss
        if (rss > max_rss) max_rss=rss
      }
      END {printf "%.2f %.2f %.2f %.0f %.0f %.2f", user, sys_cpu, wall, max_rss, rss_sum, max_wall}
    ' "$@"
  else
    LC_ALL=C awk -F= '
      function num(s) { gsub(/[^0-9]+/, ".", s); return s + 0 }
      $1 == "wall_seconds" {v = num($2); wall += v; if (v > max_wall) max_wall=v}
      $1 == "user_seconds" {user += num($2)}
      $1 == "system_seconds" {sys_cpu += num($2)}
      $1 == "max_rss_kib" {rss_sum += $2; if ($2 > max_rss) max_rss=$2}
      END {printf "%.2f %.2f %.2f %.0f %.0f %.2f", user, sys_cpu, wall, max_rss, rss_sum, max_wall}
    ' "$@"
  fi
}

fm_lint_run_worker() {  # <worker-index>
  local worker_index=$1 manifest timing
  local -a worker_env
  manifest="$TMP_ROOT/manifest.$worker_index"
  timing="$TMP_ROOT/timing.$worker_index"
  worker_env=(
    FM_LINT_INTERNAL=1
    FM_LINT_INTERNAL_FAST="$FAST"
    FM_LINT_INTERNAL_FOLLOW_SOURCES="$FOLLOW_SOURCES"
    FM_LINT_INTERNAL_EXCLUDE="$EXCLUDE_CODES"
    FM_LINT_INTERNAL_BOUNDED="$BOUND_MECH"
    FM_LINT_INTERNAL_MEMORY_KIB="$WORKER_MEMORY_KIB"
    FM_LINT_INTERNAL_SHARED="$WORKER_SHARED"
    FM_LINT_INTERNAL_MEMORY_KIND="$MEMORY_KIND"
    FM_LINT_INTERNAL_ROOT_SECS="$ROOT_SECONDS"
    FM_LINT_INTERNAL_GRACE="$ROOT_GRACE"
    FM_LINT_INTERNAL_ROOTS_LOG="$ROOTS_LOG"
    FM_LINT_INTERNAL_MODE="$ANALYSIS_MODE"
    FM_LINT_INTERNAL_PROGRESS="$PROGRESS"
    FM_LINT_SHELLCHECK="$SHELLCHECK_BIN"
    FM_LINT_PERL_BIN="$PERL_BIN"
  )
  if [ -n "$TELEMETRY" ] && [ -x /usr/bin/time ]; then
    if [ "$(uname)" = Darwin ]; then
      exec "$PERL_BIN" -e 'setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"' \
        /usr/bin/time -lp -o "$timing" \
        env "${worker_env[@]}" \
        "${BASH:-bash}" "$SELF" --internal-worker "$manifest" "$OUTPUT_DIR" "$worker_index"
    else
      exec "$PERL_BIN" -e 'setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"' \
        /usr/bin/time -f 'wall_seconds=%e\nuser_seconds=%U\nsystem_seconds=%S\nmax_rss_kib=%M' -o "$timing" \
        env "${worker_env[@]}" \
        "${BASH:-bash}" "$SELF" --internal-worker "$manifest" "$OUTPUT_DIR" "$worker_index"
    fi
  else
    [ -z "$TELEMETRY" ] || printf 'timing_unavailable=1\n' > "$timing"
    exec "$PERL_BIN" -e 'setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"' \
      env "${worker_env[@]}" \
      "${BASH:-bash}" "$SELF" --internal-worker "$manifest" "$OUTPUT_DIR" "$worker_index"
  fi
}

fm_lint_start_worker() {
  fm_lint_run_worker "$1" &
  ACTIVE_PIDS+=("$!")
}

fm_lint_wait_workers() {
  local pid
  while [ "${#ACTIVE_PIDS[@]}" -gt 0 ]; do
    pid=${ACTIVE_PIDS[0]}
    wait "$pid" 2>/dev/null || true
    ACTIVE_PIDS=("${ACTIVE_PIDS[@]:1}")
  done
}

# On macOS FM_LINT_ROOT_MEMORY_KIB is the budget of the whole run: roots that
# run side by side share it equally, and a root that passes its share runs
# again alone with all of it, so the run's footprint never passes the budget.
WORKER_MEMORY_KIB=$ROOT_MEMORY_KIB
WORKER_SHARED=0
if [ "$MEMORY_KIND" = footprint ] && [ "$BOUND_MECH" != none ] \
  && [ "$JOBS" -gt 1 ] && [ "$ROOT_COUNT" -gt 1 ]; then
  WORKER_MEMORY_KIB=$((ROOT_MEMORY_KIB / JOBS))
  WORKER_SHARED=1
fi
ALONE_SHARD=$SHARD_COUNT
REPLAY_COUNT=$SHARD_COUNT

overall_rc=0
if [ "$ROOT_COUNT" -gt 0 ]; then
  if [ "$JOBS" -eq 1 ]; then
    worker=0
    while [ "$worker" -lt "$SHARD_COUNT" ]; do
      fm_lint_start_worker "$worker"
      fm_lint_wait_workers
      worker=$((worker + 1))
    done
  else
    worker=0
    while [ "$worker" -lt "$SHARD_COUNT" ]; do
      fm_lint_start_worker "$worker"
      worker=$((worker + 1))
    done
    fm_lint_wait_workers
  fi

  if [ "$WORKER_SHARED" = 1 ] && cat "$OUTPUT_DIR"/deferred.* > "$TMP_ROOT/manifest.$ALONE_SHARD" 2>/dev/null \
    && [ -s "$TMP_ROOT/manifest.$ALONE_SHARD" ]; then
    LC_ALL=C sort -t "$TAB" -k1,1n "$TMP_ROOT/manifest.$ALONE_SHARD" > "$TMP_ROOT/manifest.$ALONE_SHARD.sorted"
    mv "$TMP_ROOT/manifest.$ALONE_SHARD.sorted" "$TMP_ROOT/manifest.$ALONE_SHARD"
    WORKER_MEMORY_KIB=$ROOT_MEMORY_KIB
    WORKER_SHARED=0
    fm_lint_start_worker "$ALONE_SHARD"
    fm_lint_wait_workers
    cat "$OUTPUT_DIR"/alone-notes.* >> "$OUTPUT_DIR/shard.$ALONE_SHARD.notes" 2>/dev/null || true
    REPLAY_COUNT=$((ALONE_SHARD + 1))
  fi

  # Replay the stable shards, then any roots that ran alone, in deterministic
  # order and select the first nonzero shard status. ShellCheck processes every root in a shard after earlier findings.
  worker=0
  while [ "$worker" -lt "$REPLAY_COUNT" ]; do
    output="$OUTPUT_DIR/shard.$worker"
    [ ! -f "$output.notes" ] || cat "$output.notes"
    [ ! -f "$output.out" ] || cat "$output.out"
    if [ -f "$output.rc" ]; then
      rc=$(cat "$output.rc" 2>/dev/null || printf '2')
      case "$rc" in ''|*[!0-9]*) rc=2 ;; esac
    else
      printf 'fm-lint.sh: worker produced no result for shard %s.\n' "$worker" >&2
      rc=2
    fi
    if [ "$overall_rc" -eq 0 ] && [ "$rc" -ne 0 ]; then
      overall_rc=$rc
    fi
    worker=$((worker + 1))
  done
fi

# Close the roots log with completion counts so a mid-run kill leaves
# begun-but-unfinished roots attributable by name. result_exit is appended
# after the purity and workflow checks so it records the run's final status.
if [ -s "$ROOTS_LOG" ]; then
  read -r roots_completed roots_unfinished roots_begun <<EOF
$(awk -F '\t' '
  $1 == "begin" { begun[$2 FS $3] = 1; total++ }
  $1 == "end" { ended[$2 FS $3] = 1; done_count++ }
  END { unfinished = 0; for (key in begun) if (!(key in ended)) unfinished++
        printf "%d %d %d\n", done_count + 0, unfinished, total + 0 }
' "$ROOTS_LOG")
EOF
  {
    printf 'meta\t%s\t%s\n' 'roots_begun' "$roots_begun"
    printf 'meta\t%s\t%s\n' 'roots_completed' "$roots_completed"
    printf 'meta\t%s\t%s\n' 'roots_unfinished' "$roots_unfinished"
  } >> "$ROOTS_LOG"
fi

# Repeat every root a limit ended in one closing list, so a long replay cannot
# bury a file that was not checked; such a run already exits nonzero.
if [ -s "$ROOTS_LOG" ]; then
  not_checked_list=$(awk -F '\t' '
    $1 == "end" && $10 != "ok" && $10 != "findings" && $10 != "memory-fallback" && $10 != "shared-limit" { print "  " $3 " (" $10 ")" }
  ' "$ROOTS_LOG")
  if [ -n "$not_checked_list" ]; then
    printf 'fm-lint: not checked, never counted as passed:\n%s\n' "$not_checked_list" >&2
  fi
fi

purity_rc=0
fm_lint_run_backend_purity || purity_rc=$?
if [ "$overall_rc" -eq 0 ] && [ "$purity_rc" -ne 0 ]; then
  overall_rc=$purity_rc
fi

if [ "$overall_rc" -eq 0 ]; then
  fm_lint_run_workflows || overall_rc=$?
else
  fm_lint_run_workflows || true
fi

if [ -n "$TELEMETRY" ]; then
  TELEMETRY_END_EPOCH=$(date +%s)
  TELEMETRY_SHELLCHECK_END=$(fm_lint_shellcheck_count)
  TELEMETRY_LOAD_END=$(fm_lint_load_average)
  TELEMETRY_CPU_END=$(fm_lint_aggregate_cpu)

  direct_lines=0
  if [ "$ROOT_COUNT" -gt 0 ]; then
    direct_lines=$(awk 'END {print NR + 0}' "${ROOTS[@]}" 2>/dev/null || printf 'unavailable')
  fi
  direct_bytes=0
  : > "$TMP_ROOT/content-cksums"
  : > "$TMP_ROOT/source-targets"
  source_directives=0
  source_boundaries=0
  source_followed=0
  awk -F '\t' '$1 == "end" && $12 == 0 { print $2 }' "$ROOTS_LOG" > "$TMP_ROOT/no-source-indices"
  root_index=0
  if [ "$ROOT_COUNT" -gt 0 ]; then
    for path in "${ROOTS[@]}"; do
      root_index=$((root_index + 1))
      if [ -f "$path" ]; then
        bytes=$(wc -c < "$path" 2>/dev/null | tr -d '[:space:]')
        case "$bytes" in ''|*[!0-9]*) bytes=0 ;; esac
        direct_bytes=$((direct_bytes + bytes))
        cksum "$path" >> "$TMP_ROOT/content-cksums" 2>/dev/null || true
        awk '
          /^[[:space:]]*# shellcheck source=/ {
            target=$0
            sub(/^[[:space:]]*# shellcheck source=/, "", target)
            sub(/[[:space:]].*$/, "", target)
            print target
          }
        ' "$path" > "$TMP_ROOT/root-source-targets"
        cat "$TMP_ROOT/root-source-targets" >> "$TMP_ROOT/source-targets"
        if [ "$FOLLOW_SOURCES" -eq 1 ] \
          && ! grep -qx "$root_index" "$TMP_ROOT/no-source-indices"; then
          followed_here=$(grep -cv '^/dev/null$' "$TMP_ROOT/root-source-targets" || true)
          source_followed=$((source_followed + followed_here))
        fi
      fi
    done
  fi
  source_directives=$(wc -l < "$TMP_ROOT/source-targets" | tr -d '[:space:]')
  source_boundaries=$(grep -c '^/dev/null$' "$TMP_ROOT/source-targets" 2>/dev/null || true)
  case "$source_boundaries" in ''|*[!0-9]*) source_boundaries=0 ;; esac
  source_targets=$(LC_ALL=C sort -u "$TMP_ROOT/source-targets" | wc -l | tr -d '[:space:]')
  content_cksum=$(cksum "$TMP_ROOT/content-cksums" | awk '{print $1 "-" $2}')
  git_head=$(git rev-parse HEAD 2>/dev/null || printf 'unavailable')

  if [ -x /usr/bin/time ]; then
    timing_summary=$(fm_lint_timing_summary "$TMP_ROOT"/timing.*)
    read -r timing_user timing_system timing_worker_wall max_worker_rss worker_rss_sum max_worker_wall <<EOF
$timing_summary
EOF
  else
    timing_user=unavailable
    timing_system=unavailable
    timing_worker_wall=unavailable
    max_worker_rss=unavailable
    worker_rss_sum=unavailable
    max_worker_wall=unavailable
  fi

  telemetry_tmp="$TMP_ROOT/telemetry.tsv"
  {
    printf 'format\tfm-lint-telemetry-v1\n'
    printf 'git_head\t%s\n' "$git_head"
    printf 'content_cksum\t%s\n' "$content_cksum"
    printf 'shellcheck_version\t%s\n' "$resolved"
    printf 'analysis_mode\t%s\n' "$ANALYSIS_MODE"
    printf 'partition\t%s\n' "${PARTITION:-all}"
    printf 'jobs\t%s\n' "$JOBS"
    printf 'root_bounds_enforced\t%s\n' "$bounds_applied"
    printf 'root_deadline_seconds\t%s\n' "$root_deadline_meta"
    printf 'root_kill_grace_seconds\t%s\n' "$root_grace_meta"
    printf 'root_memory_limit_kib\t%s\n' "$root_memory_meta"
    printf 'root_timing_mechanism\t%s\n' "$BOUND_MECH"
    printf 'root_count\t%s\n' "$ROOT_COUNT"
    printf 'direct_lines\t%s\n' "$direct_lines"
    printf 'direct_bytes\t%s\n' "$direct_bytes"
    printf 'source_directives\t%s\n' "$source_directives"
    printf 'source_boundary_directives\t%s\n' "$source_boundaries"
    printf 'source_followed_directives\t%s\n' "$source_followed"
    printf 'source_target_count\t%s\n' "$source_targets"
    printf 'shard_1_weight_bytes\t%s\n' "${WORKER_LOADS[0]}"
    printf 'shard_2_weight_bytes\t%s\n' "${WORKER_LOADS[1]:-0}"
    printf 'wall_seconds\t%s\n' "$((TELEMETRY_END_EPOCH - TELEMETRY_START_EPOCH))"
    printf 'worker_wall_sum_seconds\t%s\n' "$timing_worker_wall"
    printf 'max_worker_wall_seconds\t%s\n' "$max_worker_wall"
    printf 'user_seconds\t%s\n' "$timing_user"
    printf 'system_seconds\t%s\n' "$timing_system"
    printf 'max_worker_rss_kib\t%s\n' "$max_worker_rss"
    printf 'worker_rss_sum_kib\t%s\n' "$worker_rss_sum"
    printf 'shellcheck_processes_start\t%s\n' "$TELEMETRY_SHELLCHECK_START"
    printf 'shellcheck_processes_end\t%s\n' "$TELEMETRY_SHELLCHECK_END"
    printf 'load_average_start\t%s\n' "$TELEMETRY_LOAD_START"
    printf 'load_average_end\t%s\n' "$TELEMETRY_LOAD_END"
    printf 'aggregate_cpu_percent_start\t%s\n' "$TELEMETRY_CPU_START"
    printf 'aggregate_cpu_percent_end\t%s\n' "$TELEMETRY_CPU_END"
    printf 'result_exit\t%s\n' "$overall_rc"
  } > "$telemetry_tmp"
  if ! mv -f "$telemetry_tmp" "$TELEMETRY"; then
    printf 'fm-lint.sh: could not write telemetry to %s.\n' "$TELEMETRY" >&2
    [ "$overall_rc" -ne 0 ] || overall_rc=2
  fi
fi

if [ -s "$ROOTS_LOG" ]; then
  printf 'meta\t%s\t%s\n' 'result_exit' "$overall_rc" >> "$ROOTS_LOG"
fi

exit "$overall_rc"
