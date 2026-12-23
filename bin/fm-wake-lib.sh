#!/usr/bin/env bash
# Shared durable wake queue and portable lock helpers.
# docs/watcher-continuity.md owns the recovery-episode state contract.

FM_WAKE_LIB_DIR=${BASH_SOURCE[0]%/*}
# An absolute folder with no ".", "..", or doubled slash is already what
# cd and the logical pwd would print, so only another shape forks for it.
case "$FM_WAKE_LIB_DIR/" in
  /|/*//*|*/./*|*/../*|//) FM_WAKE_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)" ;;
  /*) [ "$FM_WAKE_LIB_DIR" != "${BASH_SOURCE[0]}" ] || FM_WAKE_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)" ;;
  *) FM_WAKE_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)" ;;
esac
case "$FM_WAKE_LIB_DIR/" in
  /|/*//*|*/./*|*/../*|//) FM_WAKE_DEFAULT_ROOT="$(cd "$FM_WAKE_LIB_DIR/.." && pwd)" ;;
  /*) FM_WAKE_DEFAULT_ROOT=${FM_WAKE_LIB_DIR%/*}; FM_WAKE_DEFAULT_ROOT=${FM_WAKE_DEFAULT_ROOT:-/} ;;
  *) FM_WAKE_DEFAULT_ROOT="$(cd "$FM_WAKE_LIB_DIR/.." && pwd)" ;;
esac
FM_ROOT="${FM_ROOT_OVERRIDE:-${FM_ROOT:-$FM_WAKE_DEFAULT_ROOT}}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-${STATE:-$FM_HOME/state}}"
FM_WAKE_QUEUE="${FM_WAKE_QUEUE:-$STATE/.wake-queue}"
FM_WAKE_QUEUE_LOCK="${FM_WAKE_QUEUE_LOCK:-$STATE/.wake-queue.lock}"
FM_LOCK_STALE_AFTER="${FM_LOCK_STALE_AFTER:-2}"
# shellcheck source=bin/fm-path-lib.sh
. "$FM_WAKE_LIB_DIR/fm-path-lib.sh"
# Resolved once at source time: fm_pid_identity and fm_path_mtime run inside 0.2s
# confirm and 0.5s attach polls, and forking uname per call is a measurable cost on
# the platform (Git Bash/MSYS) that already pays the highest fork price.
_FM_UNAME=$(uname 2>/dev/null || echo unknown)
[ -d "$STATE" ] || mkdir -p "$STATE"

# Most wake-library consumers need only queue and lock primitives, including
# deliberately minimal recovery fixtures and remote installations.
# Load the classifier only when a status presentation helper is actually used.
_fm_wake_require_classify() {
  command -v status_observed_signature >/dev/null 2>&1 && return 0
  # shellcheck source=bin/fm-classify-lib.sh
  . "$FM_WAKE_LIB_DIR/fm-classify-lib.sh"
}

# Load the bounded-execution owner only for callers that use the presentation
# lock deadline. Most wake-library consumers need no timeout machinery.
_fm_wake_require_timeout() {
  command -v fm_run_timed >/dev/null 2>&1 && return 0
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$FM_WAKE_LIB_DIR/fm-timeout-lib.sh"
}

# Load the session-lock identity owner only for the auto-arm claim helpers,
# which read the trusted session id beside state/.lock. Sourcing it eagerly
# would pull harness identity machinery into every wake-library consumer.
_fm_wake_require_session_lock() {
  command -v fm_session_lock_recorded_session_id >/dev/null 2>&1 && return 0
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$FM_WAKE_LIB_DIR/fm-session-lock-lib.sh"
}

# Ring the opt-in fast-wake doorbell after a durable wake row is committed.
# Lazy-loaded so minimal recovery or remote fixtures that stage only wake-queue
# primitives pay nothing and need no extra file when fast-wake is off.
_fm_wake_ring_doorbell() {
  local cfg=${CONFIG:-${FM_CONFIG_OVERRIDE:-${FM_HOME:+$FM_HOME/config}}}
  if ! declare -F fm_watcher_ring_doorbell >/dev/null 2>&1; then
    [ -f "$FM_WAKE_LIB_DIR/fm-watch-doorbell.sh" ] || return 0
    # shellcheck source=bin/fm-watch-doorbell.sh
    . "$FM_WAKE_LIB_DIR/fm-watch-doorbell.sh" || return 0
  fi
  fm_watcher_ring_doorbell "$STATE" "$cfg" || true
}

# `rm -f <path>...` that skips the exec when no path exists, for per-poll
# clean-ups of markers that are normally absent. Same status as rm -f: 0 when
# nothing exists, otherwise rm's own. A dangling symlink still counts as present.
fm_rm_present() {  # <path>...
  local fm_rm_path
  for fm_rm_path in "$@"; do
    if [ -e "$fm_rm_path" ] || [ -L "$fm_rm_path" ]; then
      rm -f "$@"
      return
    fi
  done
  return 0
}

# Pass a variable name to capture this frame's pid without forking it in $().
# On Bash 3.2, exec a child shell so its PPID identifies this frame, unlike $$.
fm_current_pid() {  # [output-variable]
  local fm_pid
  fm_pid=${BASHPID:-$(exec sh -c 'printf "%s\n" "$PPID"')} || return 1
  case "$fm_pid" in ''|*[!0-9]*|0) return 1 ;; esac
  if [ "$#" -gt 0 ]; then
    printf -v "$1" '%s' "$fm_pid"
  else
    printf '%s\n' "$fm_pid"
  fi
}

# Fork-free stand-in for `$(date +%s)` on the watcher, drain, and lock paths
# that read the clock every cycle.
# EPOCHREALTIME (Bash 5.0+) reads the realtime clock like date; printf's
# %(%s)T -1 does not before Bash 5.3: it reads time(3), which lags file
# mtimes just after a second boundary. Older Bash, stock macOS 3.2 included,
# still forks date. EPOCHREALTIME's decimal separator follows the locale
# (".", ",", or the multibyte Arabic U+066B), so keep only the leading digits.
if [ "${BASH_VERSINFO[0]}" -ge 5 ]; then
  fm_epoch_seconds_to() { printf -v "$1" '%s' "${EPOCHREALTIME%%[!0-9]*}"; }
else
  fm_epoch_seconds_to() { printf -v "$1" '%s' "$(date +%s)"; }
fi

fm_pid_alive() {
  local pid=$1
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  kill -0 "$pid" 2>/dev/null
}

# Store field 22 of a Linux-compatible /proc stat file (the process start in
# clock ticks since boot) in the named variable.
# Locals carry a private prefix so printf -v reaches the caller's variable.
_fm_proc_starttime_to() {  # <output-variable> <proc-root> <pid>
  local _fm_pst_line _fm_pst_value
  local -a _fm_pst_fields
  fm_file_to _fm_pst_line "$2/$3/stat" || return 1
  # After the final comm delimiter, array index 19 is proc stat field 22.
  read -r -a _fm_pst_fields <<< "${_fm_pst_line##*)}"
  [ "${#_fm_pst_fields[@]}" -ge 20 ] || return 1
  _fm_pst_value=${_fm_pst_fields[19]}
  case "$_fm_pst_value" in
    ''|*[!0-9]*) return 1 ;;
  esac
  printf -v "$1" '%s' "$_fm_pst_value"
}

# On macOS ps intermittently reports a signal status (139) right after printing
# a complete answer for a just-started process (issue #9056), so its exit status
# alone must not discard that answer. fm_pid_start_time shares the rule because
# the lock records read it on the same watcher-start path.
# Succeeds only when the reported status is above 128 and the output is exactly
# one well-formed line: an lstart, followed by a command when the caller asked
# for one. The helper cannot prove how ps ended, only what status it reported.
# A real ps exits non-zero with no output for a missing pid, so that case still
# fails because there is no line to keep. A garbage line and a line cut off
# before its command also fail. A command cut off partway through cannot be told
# from a shorter one, so it would be read as a different identity.
_fm_ps_signal_salvage() {  # <ps-status> <output> <lstart|lstart-command>
  local re='^[[:space:]]*[[:upper:]][[:lower:]]{2} [[:upper:]][[:lower:]]{2} +[0-9]{1,2} [0-9]{2}:[0-9]{2}:[0-9]{2} [0-9]{4}'
  [ "$1" -gt 128 ] 2>/dev/null || return 1
  case "$2" in ''|*$'\n'*) return 1 ;; esac
  if [ "$3" = lstart-command ]; then
    re="${re}[[:space:]]+[^[:space:]]"
  else
    re="${re}[[:space:]]*\$"
  fi
  [[ $2 =~ $re ]]
}

# fm_pid_identity_to <output-variable> <pid>: fm_pid_identity without the
# command substitution a caller would otherwise fork around it.
# Locals carry a private prefix so printf -v reaches the caller's variable.
fm_pid_identity_to() {
  local _fm_pi_pid=$2 _fm_pi_out _fm_pi_proc_root _fm_pi_starttime _fm_pi_cmdline_hex _fm_pi_key _fm_pi_ps_rc=0
  case "$_fm_pi_pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  _fm_pi_proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  # Prefer a Linux-compatible /proc when present: stat field 22 (starttime, clock ticks since boot) is
  # immune to the wall-clock steps that re-render the ps lstart fallback's date
  # (observed as WSL2 btime drift) and would evict a live watcher; combining the
  # full NUL-separated cmdline keeps PID reuse a mismatch even on a tick collision.
  # Git Bash/MSYS exposes these compatible files but its Cygwin ps rejects the
  # portable fallback's -o fields, so capability detection must not key on uname.
  if [ -r "$_fm_pi_proc_root/$_fm_pi_pid/stat" ] && [ -r "$_fm_pi_proc_root/$_fm_pi_pid/cmdline" ]; then
    _fm_proc_starttime_to _fm_pi_starttime "$_fm_pi_proc_root" "$_fm_pi_pid" || return 1
    _fm_pi_cmdline_hex=$(od -An -v -tx1 "$_fm_pi_proc_root/$_fm_pi_pid/cmdline" 2>/dev/null | tr -d '[:space:]') || return 1
    [ -n "$_fm_pi_cmdline_hex" ] || return 1
    _fm_pi_key=proc-starttime
    [ "$_FM_UNAME" != Linux ] || _fm_pi_key=linux-starttime
    printf -v "$1" '%s=%s cmdline-hex=%s' "$_fm_pi_key" "$_fm_pi_starttime" "$_fm_pi_cmdline_hex"
    return 0
  fi
  # Pin LC_ALL=C so lstart's date format is locale-invariant: the identity is
  # written under one locale but re-read under the machine's ambient locale, which
  # would otherwise mismatch on a non-C locale (e.g. ko_KR) and reject a live watcher.
  # Pin COLUMNS wide so the command column is never cut to the ambient terminal
  # width: the identity is written from a wide shell but re-read inside a
  # narrow-COLUMNS hook, where a truncated command would likewise reject a live
  # watcher (issue #799). This mirrors fm_pending_reply_pid_identity, which pins the
  # same width for the same reason.
  # Pin TZ=UTC0 because lstart renders in local time: a supervision engine whose
  # launcher exports another TZ than the host's hooks would otherwise read the
  # host's grant owner as dead, discard the grant, and refuse its drain.
  # bin/fm-extension.mjs's pidIdentity pins the same zone. On a /proc-less host
  # outside UTC, an identity recorded before this pin may read as reused for one
  # upgrade window; this is an accepted bounded upgrade-window residual. The
  # watch lock's next claim clears it, because fm_lock_holder_alive reads that
  # watcher as dead and the replaced watcher stands down at its next poll. The
  # autoarm abandonment proof already reclaims a mismatched claim, at the cost of
  # the one-extra-continuation residual docs/turnend-guard.md describes. Only the
  # supervise-daemon lock (fm_afk_daemon_owns_supervision, daemon_pid_matches)
  # keeps the residual by design.
  { _fm_pi_out=$(COLUMNS=10000 LC_ALL=C TZ=UTC0 ps -p "$_fm_pi_pid" -o lstart= -o command=); } 2>/dev/null || _fm_pi_ps_rc=$?
  if [ "$_fm_pi_ps_rc" -ne 0 ]; then
    _fm_ps_signal_salvage "$_fm_pi_ps_rc" "$_fm_pi_out" lstart-command || return 1
  fi
  [ -n "$_fm_pi_out" ] || return 1
  _fm_pi_out=${_fm_pi_out#"${_fm_pi_out%%[![:space:]]*}"}
  printf -v "$1" '%s' "$_fm_pi_out"
}

fm_pid_identity() {
  local fm_identity
  fm_pid_identity_to fm_identity "$1" || return 1
  printf '%s\n' "$fm_identity"
}

# fm_pid_start_time <pid>
# Only the start-time half of fm_pid_identity, from the same sources and pins.
# exec keeps a process's pid and start time but replaces its command, so a
# record that must keep naming its holder across an exec compares this instead.
fm_pid_start_time() {
  local pid=$1 proc_root starttime out ps_rc=0
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  if [ -r "$proc_root/$pid/stat" ] && [ -r "$proc_root/$pid/cmdline" ]; then
    _fm_proc_starttime_to starttime "$proc_root" "$pid" || return 1
    printf 'proc-starttime=%s\n' "$starttime"
    return 0
  fi
  out=$(LC_ALL=C TZ=UTC0 ps -p "$pid" -o lstart= 2>/dev/null) || ps_rc=$?
  if [ "$ps_rc" -ne 0 ]; then
    _fm_ps_signal_salvage "$ps_rc" "$out" lstart || return 1
  fi
  out=${out#"${out%%[![:space:]]*}"}
  out=${out%"${out##*[![:space:]]}"}
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

fm_path_mtime() {
  if [ "$_FM_UNAME" = Darwin ]; then
    /usr/bin/stat -f %m "$1" 2>/dev/null
  else
    stat -c %Y "$1" 2>/dev/null
  fi
}

# fm_path_mtime_to <output-variable> <path>: fm_path_mtime with one fork (the
# stat itself) instead of two. Fails, leaving the variable empty, when stat does.
fm_path_mtime_to() {
  local _fm_pm_value _fm_pm_rc=0
  if [ "$_FM_UNAME" = Darwin ]; then
    { _fm_pm_value=$(/usr/bin/stat -f %m "$2"); } 2>/dev/null || _fm_pm_rc=$?
  else
    { _fm_pm_value=$(stat -c %Y "$2"); } 2>/dev/null || _fm_pm_rc=$?
  fi
  printf -v "$1" '%s' "$_fm_pm_value"
  return "$_fm_pm_rc"
}

# fm_path_age_to <output-variable> <path>: fm_path_age's answer, 999999 for a
# path whose mtime cannot be read.
fm_path_age_to() {
  local _fm_pa_m _fm_pa_now
  if ! fm_path_mtime_to _fm_pa_m "$2"; then
    printf -v "$1" '%s' 999999
    return 0
  fi
  fm_epoch_seconds_to _fm_pa_now
  printf -v "$1" '%s' "$(( _fm_pa_now - _fm_pa_m ))"
}

fm_path_age() {
  local fm_age
  fm_path_age_to fm_age "$1"
  echo "$fm_age"
}

# fm_poll_derived_grace [poll-seconds]
# Default guard-grace derivation: max(300, poll + 60). A watcher touches its
# liveness beacon at least once per poll cycle, with optional mid-cycle
# checkpoints, so a fixed 300s grace stops correctly bounding staleness once the
# poll cadence reaches or exceeds it; growing the default with the cadence while
# keeping the historical 300s floor for the common short-poll case fixes that
# without a caller-specific constant.
# Defaults to $FM_POLL (fm-watch.sh's own poll env var) when no argument is
# given, so a caller with no independent notion of the poll cadence still
# derives the same default fm-watch.sh itself would use.
# docs/turnend-guard.md "Guard grace and the poll cadence" is the single owner
# of the rationale; every FM_GUARD_GRACE default should derive from this.
fm_poll_derived_grace() {
  local poll=${1:-${FM_POLL:-15}} margin=60 derived
  case "$poll" in ''|*[!0-9]*) poll=15 ;; esac
  derived=$((poll + margin))
  [ "$derived" -ge 300 ] || derived=300
  printf '%s\n' "$derived"
}

# fm_watcher_stall_bound [poll-seconds]
# Hard bound on a live watcher holder's beacon age: FM_WATCHER_STALL_BOUND,
# defaulting to 3x the watcher's stale grace (FM_WATCHER_STALE_GRACE, else
# FM_GUARD_GRACE, else fm_poll_derived_grace). Under it a live holder with a
# stale beacon is a slow cycle; at or past it bin/fm-watch.sh evicts that holder
# and bin/fm-watch-arm.sh stops following it, so both read this one definition.
fm_watcher_stall_bound() {
  local poll=${1:-${FM_POLL:-15}} grace
  grace=${FM_WATCHER_STALE_GRACE:-${FM_GUARD_GRACE:-$(fm_poll_derived_grace "$poll")}}
  printf '%s\n' "${FM_WATCHER_STALL_BOUND:-$((grace * 3))}"
}

# fm_watcher_lock_unheld <state>
# True when the watcher lock or its symlinked owner directory is absent, or when
# the existing lock records no pid at all. Any non-empty pid remains held here;
# its syntax, liveness, ownership metadata, and identity are health concerns.
fm_watcher_lock_unheld() {
  local state=$1 lockdir pid
  lockdir="$state/.watch.lock"
  [ ! -e "$lockdir" ] && return 0
  [ ! -e "$lockdir/pid" ] && return 0
  fm_file_to pid "$lockdir/pid" || return 1
  [ -z "$pid" ]
}

FM_WATCHER_MATCHED_IDENTITY=
fm_watcher_lock_matches_pid() {
  local state=$1 watch_path=$2 pid=$3 home=${4:-$FM_HOME} lockdir lock_home lock_path lock_identity current_identity
  FM_WATCHER_MATCHED_IDENTITY=
  lockdir="$state/.watch.lock"
  fm_file_to lock_home "$lockdir/fm-home" || true
  fm_file_to lock_path "$lockdir/watcher-path" || true
  fm_file_to lock_identity "$lockdir/pid-identity" || true
  [ "$lock_home" = "$home" ] || return 1
  [ "$lock_path" = "$watch_path" ] || return 1
  [ -n "$lock_identity" ] || return 1
  fm_pid_identity_to current_identity "$pid" || return 1
  [ "$current_identity" = "$lock_identity" ] || return 1
  FM_WATCHER_MATCHED_IDENTITY=$lock_identity
}

FM_WATCHER_HEALTHY_PID=
FM_WATCHER_HEALTHY_IDENTITY=
FM_WATCHER_HEALTHY_BEAT_EPOCH=
fm_watcher_healthy() {
  local state=$1 watch_path=$2 grace=${3:-${FM_GUARD_GRACE:-300}} home=${4:-$FM_HOME} lockdir pid identity beat_epoch now recheck
  FM_WATCHER_HEALTHY_PID=
  FM_WATCHER_HEALTHY_IDENTITY=
  FM_WATCHER_HEALTHY_BEAT_EPOCH=
  lockdir="$state/.watch.lock"
  fm_file_to pid "$lockdir/pid" || true
  fm_pid_alive "$pid" || return 1
  fm_watcher_lock_matches_pid "$state" "$watch_path" "$pid" "$home" || return 1
  identity=$FM_WATCHER_MATCHED_IDENTITY
  fm_path_mtime_to beat_epoch "$state/.last-watcher-beat" || return 1
  fm_file_to recheck "$lockdir/pid" || true
  [ "$recheck" = "$pid" ] || return 1
  fm_file_to recheck "$lockdir/pid-identity" || true
  [ "$recheck" = "$identity" ] || return 1
  fm_epoch_seconds_to now
  [ "$((now - beat_epoch))" -lt "$grace" ] || return 1
  # shellcheck disable=SC2034 # Read by callers after fm_watcher_healthy returns.
  FM_WATCHER_HEALTHY_PID=$pid
  # shellcheck disable=SC2034 # Read by callers after fm_watcher_healthy returns.
  FM_WATCHER_HEALTHY_IDENTITY=$identity
  # shellcheck disable=SC2034
  FM_WATCHER_HEALTHY_BEAT_EPOCH=$beat_epoch
  return 0
}

# fm_watcher_healthy above is the PID-STRICT primitive: true only when a live,
# identity-matched watcher PROCESS holds this home's lock with a fresh beacon. The
# arm layer (bin/fm-watch-arm.sh, bin/fm-claude-stop-autoarm.sh) needs exactly
# that - it decides whether to start, attach to, or replace a real watcher
# process, so a leftover beacon must never satisfy it. bin/fm-turnend-guard.sh
# also keeps this strict check because it fires at the turn boundary where the
# auto-arm brings a fresh watcher up. The pull warning (bin/fm-guard.sh) fires
# mid-turn, where the auto-arm model runs no watcher at all, so it wants a
# different, model-aware question:

# fm_supervision_model
# Print the supervision model of this home's PRIMARY harness:
#   autoarm     Claude, Cursor, and opted-in native Codex Stop-hook parks: the
#               watcher is armed at each turn end and exits on its wake, so it
#               runs only BETWEEN turns. Mid-turn a fresh beacon with no live
#               watcher process is healthy, and a stale beacon is still healthy
#               while a Claude auto-arm generation explains the gap
#               (fm_autoarm_midturn_healthy).
#   extension   Pi (and pi-signed): .pi/extensions/fm-primary-pi-watch.ts owns
#               continuity. It tears the watcher down on every actionable wake and
#               spawns the replacement itself, so a genuinely unheld singleton lock
#               is healthy during that hand-off only with extension ownership and a
#               fresh beacon. Any held but unhealthy lock remains down.
#   persistent  every other harness (codex foreground checkpoint, opencode/grok
#               background arm, tmux, unknown): the watcher runs as a tracked live
#               process, so a live identity-matched pid is the real liveness signal.
# FM_SUPERVISION_MODEL overrides detection (tests, and callers that already know
# the harness). Otherwise bin/fm-harness.sh is the single detection owner, so this
# stays consistent with the harness-specific repair line the guards already emit.
fm_supervision_model() {
  local harness
  case "${FM_SUPERVISION_MODEL:-}" in
    autoarm|extension|persistent) printf '%s\n' "$FM_SUPERVISION_MODEL"; return 0 ;;
  esac
  harness=$("$FM_WAKE_LIB_DIR/fm-harness.sh" 2>/dev/null || printf unknown)
  case "$harness" in
    claude|cursor|agy) printf 'autoarm\n' ;;
    codex)
      if [ -x "$FM_WAKE_LIB_DIR/fm-codex-stop-park.sh" ] && "$FM_WAKE_LIB_DIR/fm-codex-stop-park.sh" --capable; then
        printf 'autoarm\n'
      else
        printf 'persistent\n'
      fi
      ;;
    pi|pi-signed|omp) printf 'extension\n' ;;
    *) printf 'persistent\n' ;;
  esac
}

# Pi primary supervision evidence. The Pi extensions record, in their state
# markers, the exact build they loaded and the session process that loaded it, so
# "a live Pi session owns supervision" is provable from durable state without a
# watcher process and without reading any vendor-rendered surface.
#
# fm_pi_extension_version <file>
# Print the marker version string the Pi extensions record for <file>. Must stay
# byte-identical to the "sha256:<hex>" digest .pi/extensions/fm-primary-pi-watch.ts
# and .pi/extensions/fm-primary-turnend-guard.ts compute for themselves; a host
# with no SHA-256 tool falls back to a form no marker can match, which keeps every
# consumer loud rather than silently satisfied.
fm_pi_extension_version() {
  local file=$1
  [ -f "$file" ] || return 1
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print "sha256:" $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print "sha256:" $1}'
  else
    cksum "$file" | awk '{print "cksum:" $1 ":" $2}'
  fi
}

# fm_pi_extension_loaded <marker> <expected-version> <session-lock> [active]
# True when <marker> records <expected-version> and names the session process in
# <session-lock>, i.e. the session holding this home loaded exactly this build.
# The Pi watcher marker additionally carries its generation phase. Requiring
# `active` rejects the handoff marker a retiring generation leaves behind, so a
# running Pi process whose replacement did not load the watcher extension can
# never vouch for an unheld watcher lock with stale load evidence.
fm_pi_extension_loaded() {
  local marker=$1 expected_version=$2 lock=$3 required_phase=${4:-} marker_version marker_pid lock_pid owner
  [ -f "$marker" ] && [ -f "$lock" ] && [ -n "$expected_version" ] || return 1
  marker_version=$(sed -n '1p' "$marker")
  marker_pid=$(sed -n '2p' "$marker")
  lock_pid=$(sed -n '1p' "$lock")
  [ -n "$marker_pid" ] || return 1
  [ "$marker_version" = "$expected_version" ] && [ "$marker_pid" = "$lock_pid" ] || return 1
  [ -z "$required_phase" ] && return 0
  owner=$(sed -n '3p' "$marker")
  case "$owner" in
    generation=*\ phase="$required_phase")
      owner=${owner#generation=}
      owner=${owner%% *}
      case "$owner" in ''|0|*[!0-9]*) return 1 ;; esac
      return 0
      ;;
    *) return 1 ;;
  esac
}

# fm_pi_extension_owns_supervision <state> <root>
# True when a LIVE Pi session owns supervision continuity for this home: both
# primary extensions are loaded at their current on-disk builds by the process
# recorded in this home's session lock, and that process is still alive.
# Requiring the turn-end guard extension too is deliberate - it is the structural
# backstop that catches a cycle the watch extension failed to restore, so a home
# missing it has no benign hand-off to tolerate.
fm_pi_extension_owns_supervision() {
  fm_extension_pair_owns_supervision "$1" "$2/.pi/extensions" \
    "fm-primary-pi-watch.ts:.pi-watch-extension-loaded:active" \
    "fm-primary-turnend-guard.ts:.pi-turnend-extension-loaded"
}

# fm_omp_extension_owns_supervision <state> <root>
# The omp (Oh My Pi) primary's proof, keyed on its own two tracked extensions
# under .omp/extensions/ and their own state markers. It is a separate proof on
# purpose: omp must never inherit the Pi tolerance by accident, and a Pi home
# never satisfies the omp markers. Both proofs bind to the pid in state/.lock,
# so a session on one harness cannot vouch for a home held by the other.
fm_omp_extension_owns_supervision() {
  fm_extension_pair_owns_supervision "$1" "$2/.omp/extensions" \
    "fm-primary-omp-watch.ts:.omp-watch-extension-loaded" \
    "fm-primary-turnend-guard.ts:.omp-turnend-extension-loaded"
}

# fm_extension_owns_supervision <state> <root>
# The extension-model proof the verdict below consults: whichever extension
# family's markers the lock-owning session recorded. Exactly one family can
# match because both bind to the same lock pid.
fm_extension_owns_supervision() {
  fm_pi_extension_owns_supervision "$1" "$2" || fm_omp_extension_owns_supervision "$1" "$2"
}

fm_extension_pair_owns_supervision() {  # <state> <extension-dir> <source:marker[:phase]>...
  local state=$1 dir=$2 lock session_pid pair source rest marker phase version
  shift 2
  lock="$state/.lock"
  for pair in "$@"; do
    source=${pair%%:*}
    rest=${pair#*:}
    marker=${rest%%:*}
    phase=
    [ "$marker" = "$rest" ] || phase=${rest#*:}
    version=$(fm_pi_extension_version "$dir/$source") || return 1
    fm_pi_extension_loaded "$state/$marker" "$version" "$lock" "$phase" || return 1
  done
  session_pid=$(sed -n '1p' "$lock" 2>/dev/null)
  # A Windows-tagged holder is outside this process table, so kill -0 cannot
  # see it. Only a win:-shaped value loads the session-lock library, so a POSIX
  # home's verdict stays exactly the local liveness test below.
  case "$session_pid" in
    win:*)
      if ! command -v fm_harness_pid_alive >/dev/null 2>&1; then
        # An analysis boundary, as in fm-lease-lib.sh: the session-lock library
        # is linted in its own right, and following it here would re-analyze it
        # for every consumer of this widely sourced library.
        # shellcheck source=/dev/null
        . "$FM_WAKE_LIB_DIR/fm-session-lock-lib.sh"
      fi
      fm_session_pid_valid "$session_pid" || return 1
      fm_harness_pid_alive "$session_pid"
      return
      ;;
  esac
  fm_pid_alive "$session_pid"
}

# Away-mode supervision evidence. While state/.afk exists the away-mode daemon
# (bin/fm-supervise-daemon.sh) owns supervision: it runs bin/fm-watch.sh
# one-shot, so the watcher exits on EVERY wake and the daemon starts its
# replacement. Between those cycles no watcher process holds the watch lock,
# with nothing at all wrong - the supervisor is the daemon, and the watcher is
# its restarting child.
#
# fm_afk_daemon_owns_supervision <state>
# True when away mode is active AND a live, identity-matched daemon holds this
# home's singleton daemon lock. The identity match is the same discipline the
# watcher lock uses (fm_watcher_lock_matches_pid): a recycled pid, a lock left
# by a killed daemon, or a daemon that never recorded its identity all fail it,
# so only a daemon process that is genuinely still running counts as ownership.
# This proves an OWNER, never freshness: callers keep their own beacon test, so
# a daemon that stops restarting its watcher still fails supervision once the
# beacon passes grace.
fm_afk_daemon_owns_supervision() {
  local state=$1 lockdir pid recorded current
  [ -e "$state/.afk" ] || return 1
  lockdir="$state/.supervise-daemon.lock"
  fm_file_to pid "$lockdir/pid" || return 1
  fm_pid_alive "$pid" || return 1
  fm_file_to recorded "$lockdir/pid-identity" || return 1
  [ -n "$recorded" ] || return 1
  current=$(fm_pid_identity "$pid" 2>/dev/null) || return 1
  [ -n "$current" ] || return 1
  [ "$current" = "$recorded" ]
}

# fm_afk_mode <state>
# The single owner of reading state/.afk's declared mode. Always prints
# exactly one of "away" or "quiet" and always succeeds - every caller gets a
# definitive answer, never an error to handle. Presence/liveness stays owned
# by fm_afk_daemon_owns_supervision and the raw `-e "$state/.afk"` checks
# throughout the tree; this is the mode of an ALREADY-present flag.
# "away" (today's return-on-any-unmarked-message behavior) is the safe
# default: missing, empty, unreadable, or unrecognized content, and the
# legacy bare-epoch-timestamp content written before mode existed, all read
# as "away". Only an exact first-line "quiet" ever reads as "quiet" -
# kunchenguid/firstmate#2356's standing captain-present quiet mode, entered
# only through /quiet and exited only through an explicit /quiet off
# (AGENTS.md section 8's away-mode stub).
fm_afk_mode() {
  local state=$1 mode
  mode=$(head -n 1 "$state/.afk" 2>/dev/null) || { printf '%s\n' away; return 0; }
  case "$mode" in
    quiet) printf '%s\n' quiet ;;
    *) printf '%s\n' away ;;
  esac
}

# fm_watcher_supervision_verdict <state> <watch-path> [grace] [home] [root]
# Model-aware "is supervision healthy right now" verdict for the pull warning
# guard (bin/fm-guard.sh), NOT the arm layer or the turn-end guard. Sets:
#   FM_WATCHER_VERDICT_OK      true when supervision is healthy for this model
#   FM_WATCHER_VERDICT_REASON  when not ok, the true failing condition:
#                              no-watcher   - a live watcher process is the real
#                                             signal for this model but none holds
#                                             the lock (the beacon is still fresh)
#                              stale-beacon - the beacon is stale beyond grace or
#                                             absent (a genuine supervision lapse)
# autoarm: a fresh beacon within grace is healthy even with no live watcher,
# because the watcher only runs between turns. A stale beacon is still healthy
# while fm_autoarm_midturn_healthy proves a Claude auto-arm generation
# explains the gap (a rewake bound to the current recovery generation and
# live session lock), because turn-end re-arms.
# Without that proof a stale or absent beacon is a genuine lapse.
# extension: a live identity-matched watcher is the ordinary healthy state, but a
# genuinely unheld lock is also healthy while the beacon is fresh AND a live Pi
# session provably owns continuity (fm_extension_owns_supervision: the Pi or the
# omp extension pair, whichever the lock-owning session recorded) - that is the
# extension's own tear-down-and-respawn hand-off, which it retries and escalates
# itself. A lock with any recorded pid remains down if the strict health check fails.
# Without ownership proof an unheld lock is down exactly as before, so an unloaded,
# version-drifted, or exited Pi session still alarms immediately, and a cycle the
# extension never restores still alarms once the beacon passes grace.
# persistent: require a live identity-matched watcher with a fresh beacon
# (fm_watcher_healthy); a fresh leftover beacon with no live watcher is still down.
# shellcheck disable=SC2034 # Read by callers after the function returns.
FM_WATCHER_VERDICT_OK=false
# shellcheck disable=SC2034 # Read by callers after the function returns.
FM_WATCHER_VERDICT_REASON=stale-beacon
fm_watcher_supervision_verdict() {
  local state=$1 watch=$2 grace=${3:-${FM_GUARD_GRACE:-300}} home=${4:-$FM_HOME}
  local root=${5:-$FM_ROOT}
  local beat age fresh=false model
  FM_WATCHER_VERDICT_OK=false
  FM_WATCHER_VERDICT_REASON=stale-beacon
  beat="$state/.last-watcher-beat"
  age=$(fm_path_age "$beat")
  # A beacon stamped slightly ahead of this clock read is fresh, as in fm_watcher_healthy.
  case "$age" in -[0-9]*) age=0 ;; esac
  case "$age" in
    ''|*[!0-9]*) ;;
    *) [ "$age" -lt "$grace" ] && fresh=true ;;
  esac
  model=$(fm_supervision_model)
  if [ "$model" = autoarm ]; then
    if [ "$fresh" = true ] || fm_autoarm_midturn_healthy "$state" "$grace"; then
      FM_WATCHER_VERDICT_OK=true
    fi
    return 0
  fi
  if fm_watcher_healthy "$state" "$watch" "$grace" "$home"; then
    # shellcheck disable=SC2034 # Read by callers after the function returns.
    FM_WATCHER_VERDICT_OK=true
  elif [ "$fresh" = true ]; then
    if [ "$model" = extension ] && fm_watcher_lock_unheld "$state" \
      && fm_extension_owns_supervision "$state" "$root"; then
      # shellcheck disable=SC2034 # Read by callers after the function returns.
      FM_WATCHER_VERDICT_OK=true
    else
      # shellcheck disable=SC2034 # Read by callers after the function returns.
      FM_WATCHER_VERDICT_REASON=no-watcher
    fi
  fi
  return 0
}

fm_lock_clean_known_files() {
  local lockdir=$1
  rm -f \
    "$lockdir/pid" \
    "$lockdir/pid".tmp.* \
    "$lockdir/fm-home" \
    "$lockdir/pid-identity" \
    "$lockdir/doorbell-identity" \
    "$lockdir/pid-start" \
    "$lockdir/role" \
    "$lockdir/watcher-path" \
    2>/dev/null || true
}

fm_lock_set_role() {
  local lockdir=$1 role=$2 current pid back
  case "$role" in
    autoarm|terminal-check|task-spawn|forced-teardown) : ;;
    *) return 1 ;;
  esac
  fm_current_pid current || return 1
  fm_file_to pid "$lockdir/pid" || true
  [ "$pid" = "$current" ] || return 1
  printf '%s\n' "$role" > "$lockdir/role" 2>/dev/null || return 1
  fm_file_to back "$lockdir/role" || true
  [ "$back" = "$role" ]
}

fm_lock_role() {
  cat "$1/role" 2>/dev/null
}

# The last directory fm_lock_abs_path_to resolved, and what it resolved to.
# A lock's parent directory is the same few state paths every poll, so the
# physical-path subshell runs once per directory and process. A process
# substitution inherits it, which is why fm_lock_try_create resolves first.
_FM_LOCK_ABS_DIR_KEY=
_FM_LOCK_ABS_DIR_VALUE=

# fm_lock_abs_path_to <output-variable> <path>: fm_lock_abs_path's answer.
fm_lock_abs_path_to() {
  local _fm_la_dir _fm_la_base
  fm_dirname_to _fm_la_dir "$2"
  fm_basename_to _fm_la_base "$2"
  if [ -z "$_FM_LOCK_ABS_DIR_KEY" ] || [ "$_fm_la_dir" != "$_FM_LOCK_ABS_DIR_KEY" ] \
    || [ ! -d "$_FM_LOCK_ABS_DIR_VALUE" ]; then
    _FM_LOCK_ABS_DIR_VALUE=$(cd "$_fm_la_dir" 2>/dev/null && pwd -P) || {
      _FM_LOCK_ABS_DIR_KEY=
      return 1
    }
    _FM_LOCK_ABS_DIR_KEY=$_fm_la_dir
  fi
  printf -v "$1" '%s/%s' "$_FM_LOCK_ABS_DIR_VALUE" "$_fm_la_base"
}

fm_lock_abs_path() {
  local fm_lock_abs
  fm_lock_abs_path_to fm_lock_abs "$1" || return 1
  printf '%s\n' "$fm_lock_abs"
}

fm_lock_owner_dir() {
  local lockdir=$1 lock_abs
  fm_lock_abs_path_to lock_abs "$lockdir" || return 1
  # An opted-in caller can recover its own staging directories even when a
  # signal interrupts this command substitution before it returns the path.
  mktemp -d "${lock_abs}.owner.${FM_LOCK_OWNER_SCOPE:+$FM_LOCK_OWNER_SCOPE.}XXXXXX" 2>/dev/null
}

# The acquiring process's own fm_pid_start_time, probed once per pid: a
# process's start time never changes, so a long-lived lock user pays it once.
_FM_LOCK_SELF_START_PID=
_FM_LOCK_SELF_START=

# Record the holder's pid and, when it can be probed, its start time, before
# the owner directory is published, so fm_lock_holder_alive can tell this
# holder from a later process that reuses its pid.
fm_lock_prepare_owner() {
  local ownerdir=$1 mypid back
  fm_current_pid mypid || return 1
  printf '%s\n' "$mypid" > "$ownerdir/pid" 2>/dev/null || return 1
  fm_file_to back "$ownerdir/pid" || true
  [ "$back" = "$mypid" ] || return 1
  if [ "$_FM_LOCK_SELF_START_PID" != "$mypid" ]; then
    _FM_LOCK_SELF_START=$(fm_pid_start_time "$mypid" 2>/dev/null || true)
    _FM_LOCK_SELF_START_PID=$mypid
  fi
  [ -z "$_FM_LOCK_SELF_START" ] \
    || printf '%s\n' "$_FM_LOCK_SELF_START" > "$ownerdir/pid-start" 2>/dev/null || true
}

# fm_lock_holder_alive <lockdir> <pid>
# True while the lock's recorded holder <pid> is alive. A record that carries
# the holder's start time is held only while that live pid still has it: macOS
# and Linux both hand a dead holder's pid to unrelated processes, and pid
# liveness alone would then read the lock as held forever. The watch lock is
# additionally held only while its recorded pid-identity still recomputes for
# the pid, so a watcher whose identity was recorded in a format this code no
# longer renders - the fm_pid_identity UTC-pin residual - is replaced rather
# than stranding every successor beside it. Only the watch lock gets that
# check because only the watcher stands down on its own once a successor owns
# its lock; the supervise daemon also records a pid-identity on its lock but
# never re-checks ownership, so reclaiming its lock would run two live daemons
# at once. A missing record, or a live pid whose value cannot be read
# right now, keeps the pid-liveness answer, so only a proven mismatch frees a
# lock.
fm_lock_holder_alive() {
  local lockdir=$1 pid=$2
  fm_pid_alive "$pid" || return 1
  _fm_lock_record_matches "$lockdir" "$pid" pid-start fm_pid_start_time || return 1
  [ "$lockdir" -ef "$STATE/.watch.lock" ] || return 0
  _fm_lock_record_matches "$lockdir" "$pid" pid-identity fm_pid_identity
}

# _fm_lock_record_matches <lockdir> <pid> <record-file> <probe-function>
# False only when <record-file> is recorded and <probe-function> <pid> now
# reads a different value. The pid is re-read after the record so a record
# rewritten in between (the bounded wait's handoff) is never judged against
# another holder's value.
_fm_lock_record_matches() {
  local lockdir=$1 pid=$2 record=$3 probe=$4 recorded current
  fm_file_to recorded "$lockdir/$record" || true
  [ -n "$recorded" ] || return 0
  [ "$(cat "$lockdir/pid" 2>/dev/null || true)" = "$pid" ] || return 0
  current=$("$probe" "$pid" 2>/dev/null) || return 0
  [ -n "$current" ] || return 0
  [ "$current" = "$recorded" ]
}

# fm_lock_link_owner_to <output-variable> <lockdir>: fm_lock_link_owner's
# answer with one fork (the readlink) instead of two.
fm_lock_link_owner_to() {
  local _fm_lo_owner _fm_lo_dir
  printf -v "$1" '%s' ''
  { _fm_lo_owner=$(readlink "$2"); } 2>/dev/null || return 1
  [ -n "$_fm_lo_owner" ] || return 1
  case "$_fm_lo_owner" in
    /*) printf -v "$1" '%s' "$_fm_lo_owner" ;;
    *)
      fm_dirname_to _fm_lo_dir "$2"
      printf -v "$1" '%s/%s' "$_fm_lo_dir" "$_fm_lo_owner"
      ;;
  esac
}

fm_lock_link_owner() {
  local fm_lock_owner
  fm_lock_link_owner_to fm_lock_owner "$1" || return 1
  printf '%s\n' "$fm_lock_owner"
}

# A lock link names its owner directory by the exact path the acquirer linked,
# so a link that resolves to that directory answers without forking readlink.
# Anything else - a dangling link, a plain directory, a different target - still
# gets the exact text comparison.
fm_lock_points_to_owner() {
  local lockdir=$1 ownerdir=$2 actual
  [ -n "$ownerdir" ] && [ -L "$lockdir" ] && [ -d "$ownerdir" ] && [ ! -L "$ownerdir" ] \
    && [ "$lockdir" -ef "$ownerdir" ] && return 0
  { actual=$(readlink "$lockdir"); } 2>/dev/null || return 1
  [ "$actual" = "$ownerdir" ]
}

fm_lock_discard_owner() {
  local ownerdir=$1
  [ -n "$ownerdir" ] || return 0
  fm_lock_clean_known_files "$ownerdir"
  rmdir "$ownerdir" 2>/dev/null || true
}

# Discard only this caller's unpublished staging directories. A foreign
# acquirer uses a different scope; a published owner remains lock evidence.
fm_lock_discard_staged_owners() {
  local lockdir=$1 scope=$2 mypid=$3 owner pid
  for owner in "$lockdir.owner.$scope."*; do
    [ -d "$owner" ] && [ ! -L "$owner" ] || continue
    fm_lock_points_to_owner "$lockdir" "$owner" && continue
    fm_file_to pid "$owner/pid" || true
    [ -z "$pid" ] || [ "$pid" = "$mypid" ] || continue
    fm_lock_discard_owner "$owner"
  done
}

fm_lock_remove_stray_owner_link() {
  local lockdir=$1 ownerdir=$2 stray
  stray="$lockdir/$(basename "$ownerdir")"
  if [ -L "$stray" ] && [ "$(readlink "$stray" 2>/dev/null || true)" = "$ownerdir" ]; then
    rm -f "$stray" 2>/dev/null || true
  fi
}

fm_lock_claim_blocked_by_steal() {
  local lockdir=$1 allowed_steal_owner=${2:-} steal
  steal="$lockdir.steal"
  [ -e "$steal" ] || [ -L "$steal" ] || return 1
  if [ -n "$allowed_steal_owner" ] && fm_lock_points_to_owner "$steal" "$allowed_steal_owner"; then
    return 1
  fi
  return 0
}

fm_lock_claim() {
  local lockdir=$1 ownerdir=$2 allowed_steal_owner=${3:-} mypid back
  fm_current_pid mypid || return 1
  # The pid write goes through a same-directory rename: a plain truncating
  # redirect killed mid-write would leave the linked owner dir with an empty
  # pid, which every other contender then defers to as a fresh mid-acquire
  # lock for a whole freshness window before it can be stolen.
  if ! { printf '%s\n' "$mypid" > "$ownerdir/pid.tmp.${BASHPID:-$$}" \
      && mv -f "$ownerdir/pid.tmp.${BASHPID:-$$}" "$ownerdir/pid"; } 2>/dev/null; then
    rm -f "$ownerdir/pid.tmp.${BASHPID:-$$}" 2>/dev/null || true
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  fm_file_to back "$ownerdir/pid" || true
  if [ "$back" != "$mypid" ]; then
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  if ! fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  if fm_lock_claim_blocked_by_steal "$lockdir" "$allowed_steal_owner"; then
    if fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
      rm -f "$lockdir" 2>/dev/null || true
    fi
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  return 0
}

# A fatal signal can enter EXIT while an external filesystem command is still
# running. The acquiring frame exposes its pending child through dynamically
# scoped locals so cleanup can join it before releasing/sweeping ownership.
# $! covers the small window between launch and recording the child's pid;
# the previous value distinguishes a signal that arrived before launch.
fm_lock_wait_pending_mutation() {
  [ "${FM_LOCK_PENDING_PREVIOUS_PID+x}" = x ] || return 0
  local pending=${FM_LOCK_PENDING_PID:-}
  if [ -z "$pending" ]; then
    pending=$(set +u; printf '%s' "$!")
  fi
  [ -n "$pending" ] || return 0
  [ "$pending" != "$FM_LOCK_PENDING_PREVIOUS_PID" ] || return 0
  # During an interrupted read, bash has not yet registered its process
  # substitution as waitable. It still exposes $!, and reaps it on SIGCHLD.
  # Join that child by liveness if wait cannot join it yet.
  if ! wait "$pending" 2>/dev/null; then
    while kill -0 "$pending" 2>/dev/null; do sleep 0.01; done
  fi
}

fm_lock_try_create() {
  local lockdir=$1 allowed_steal_owner=${2:-} ownerdir='' lock_abs=''
  local FM_LOCK_PENDING_PREVIOUS_PID FM_LOCK_PENDING_PID=
  FM_LOCK_OWNER_DIR=
  if [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
    # This bash also applies nounset to ${!:-}; isolate the safe probe.
    FM_LOCK_PENDING_PREVIOUS_PID=$(set +u; printf '%s' "$!")
    # Bash 3.2 defers fatal signals until command substitutions finish, and
    # does not expose a process substitution's pid through $!.
    if ! ownerdir=$(fm_lock_owner_dir "$lockdir"); then
      fm_lock_discard_owner "$ownerdir"
      return 1
    fi
  else
    FM_LOCK_PENDING_PREVIOUS_PID=${!:-}
    # Resolving the lock's folder here, where it is remembered, lets the
    # process substitution run mktemp itself instead of a shell around it.
    fm_lock_abs_path_to lock_abs "$lockdir" 2>/dev/null || lock_abs=
    # Newer bash can enter EXIT before the child finishes. A process
    # substitution exposes its pid even before read returns the owner path.
    if [ -n "$lock_abs" ]; then
      if ! IFS= read -r ownerdir \
        < <(mktemp -d "${lock_abs}.owner.${FM_LOCK_OWNER_SCOPE:+$FM_LOCK_OWNER_SCOPE.}XXXXXX" 2>/dev/null); then
        fm_lock_discard_owner "$ownerdir"
        return 1
      fi
    elif ! IFS= read -r ownerdir < <(fm_lock_owner_dir "$lockdir"); then
      fm_lock_discard_owner "$ownerdir"
      return 1
    fi
    FM_LOCK_PENDING_PID=$!
    if ! wait "$FM_LOCK_PENDING_PID" 2>/dev/null; then
      fm_lock_discard_owner "$ownerdir"
      return 1
    fi
    FM_LOCK_PENDING_PREVIOUS_PID=$FM_LOCK_PENDING_PID
    FM_LOCK_PENDING_PID=
  fi
  if [ -e "$lockdir" ] || [ -L "$lockdir" ]; then
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  if ! fm_lock_prepare_owner "$ownerdir"; then
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  ln -s "$ownerdir" "$lockdir" 2>/dev/null &
  FM_LOCK_PENDING_PID=$!
  if wait "$FM_LOCK_PENDING_PID" && fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
    if fm_lock_claim "$lockdir" "$ownerdir" "$allowed_steal_owner"; then
      FM_LOCK_OWNER_DIR=$ownerdir
      _fm_lock_remember_owner "$lockdir" "$ownerdir"
      return 0
    fi
    if fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
      rm -f "$lockdir" 2>/dev/null || true
    fi
  else
    fm_lock_remove_stray_owner_link "$lockdir" "$ownerdir"
  fi
  fm_lock_discard_owner "$ownerdir"
  return 1
}

fm_lock_remove_path() {
  local lockdir=$1 ownerdir
  if [ "${2:-}" = stale ] && [ -d "$lockdir" ] && [ ! -L "$lockdir" ]; then
    fm_lock_reap_dead_directory "$lockdir"
    return
  fi
  if [ -L "$lockdir" ]; then
    ownerdir=$(fm_lock_link_owner "$lockdir" 2>/dev/null || true)
    rm -f "$lockdir" 2>/dev/null || return 1
    [ -n "$ownerdir" ] && fm_lock_discard_owner "$ownerdir"
    return 0
  fi
  fm_lock_clean_known_files "$lockdir"
  rmdir "$lockdir" 2>/dev/null
}

fm_lock_mid_acquire_is_fresh() {
  local lockdir=$1 pid=$2 mid_acquire_stale
  case "$pid" in
    ''|*[!0-9]*)
      mid_acquire_stale=$FM_LOCK_STALE_AFTER
      [ "$mid_acquire_stale" -lt 2 ] && mid_acquire_stale=2
      [ "$(fm_path_age "$lockdir")" -lt "$mid_acquire_stale" ]
      return
      ;;
  esac
  return 1
}

# A real directory can contain owner records left inside it instead of being
# the symlink to one owner record. Age never overrides a live nested holder.
fm_lock_nested_owners_stale() {
  local lockdir=$1 base=${2:-${1##*/}} owner pid
  for owner in "$lockdir/$base.owner."*; do
    [ -d "$owner" ] && [ ! -L "$owner" ] || continue
    fm_file_to pid "$owner/pid" || true
    fm_lock_holder_alive "$owner" "$pid" && return 1
    fm_lock_mid_acquire_is_fresh "$owner" "$pid" && return 1
  done
  return 0
}

# Pin cleanup to the real directory through cwd. Competing reapers may remove
# its name and publish a successor symlink, but cleanup cannot follow that
# successor and rmdir cannot unlink it. Unknown contents remain untouched.
fm_lock_reap_dead_directory() {
  local lockdir=$1 lock_abs base rc directory_pid nested_owner
  lock_abs=$(fm_lock_abs_path "$lockdir") || return 1
  base=${lock_abs##*/}
  if (
    # A failed cd is permanent only while the same real directory remains.
    # A concurrent reaper's removal or replacement must stay retriable.
    if [ "$_FM_UNAME" = Darwin ]; then
      identity_stat=(/usr/bin/stat -f '%d:%i')
    else
      identity_stat=(stat -c '%d:%i')
    fi
    directory_identity=$("${identity_stat[@]}" "$lock_abs" 2>/dev/null) || exit 1
    if ! cd -- "$lock_abs" 2>/dev/null; then
      [ ! -L "$lock_abs" ] && [ -d "$lock_abs" ] \
        && [ "$directory_identity" = "$("${identity_stat[@]}" "$lock_abs" 2>/dev/null)" ] && exit 2
      exit 1
    fi
    [ ! -L "$lock_abs" ] && [ . -ef "$lock_abs" ] || exit 1
    directory_pid=$(cat ./pid 2>/dev/null || true)
    fm_lock_holder_alive "$lock_abs" "$directory_pid" && exit 1
    fm_lock_mid_acquire_is_fresh . "$directory_pid" && exit 1
    fm_lock_nested_owners_stale . "$base" || exit 1
    for nested_owner in "./$base.owner."*; do
      [ -d "$nested_owner" ] && [ ! -L "$nested_owner" ] || continue
      fm_lock_discard_owner "$nested_owner"
    done
    fm_lock_clean_known_files .
    rmdir -- "$lock_abs" 2>/dev/null && exit 0
    [ . -ef "$lock_abs" ] || exit 1
    exit 2
  ); then
    return 0
  else
    rc=$?
  fi
  if [ "$rc" -eq 2 ]; then
    FM_LOCK_RECLAIM_FAILED_PATH=$lockdir
  fi
  return 1
}

fm_lock_recheck_stale_owner() {
  local lockdir=$1 expected_owner=$2 expected_pid=$3 actual_pid
  if [ -n "$expected_owner" ]; then
    fm_lock_points_to_owner "$lockdir" "$expected_owner" || return 1
  elif [ -e "$lockdir" ] || [ -L "$lockdir" ]; then
    [ -d "$lockdir" ] && [ ! -L "$lockdir" ] || return 1
  fi
  fm_file_to actual_pid "$lockdir/pid" || true
  [ "$actual_pid" = "$expected_pid" ] || return 1
  if fm_lock_holder_alive "$lockdir" "$actual_pid"; then
    return 1
  fi
  if fm_lock_mid_acquire_is_fresh "$lockdir" "$actual_pid"; then
    return 1
  fi
  if [ -d "$lockdir" ] && [ ! -L "$lockdir" ]; then
    fm_lock_nested_owners_stale "$lockdir" || return 1
  fi
  return 0
}

FM_RECOVERY_MARKER_TOKEN=
FM_RECOVERY_MARKER_ACTION='none'
FM_RECOVERY_MARKER_WRITTEN_TOKEN=
FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=
FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=

# Token grammar (one owner): <pending|announced|acked>:<handling|downtime>:<generation>
# docs/watcher-continuity.md owns the recovery-episode contract, including the
# once-per-generation announcement rule for unacknowledged downtime.
fm_recovery_marker_read() {
  local marker=$1 line extra
  FM_RECOVERY_MARKER_TOKEN=
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  # Exactly one newline byte: the first line is terminated and no second is.
  { IFS= read -r line && ! IFS= read -r extra; } < "$marker" || return 1
  case "$line" in
    pending:handling:*|pending:downtime:*|announced:handling:*|announced:downtime:*|acked:handling:*|acked:downtime:*) ;;
    *) return 1 ;;
  esac
  case "${line##*:}" in
    ''|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  FM_RECOVERY_MARKER_TOKEN=$line
}

_fm_atomic_replace() {
  mv -f -- "$1" "$2"
}

_fm_recovery_marker_write_locked() {
  # Mint and write with sequential assignments only: two sibling $() on one
  # command is a bash 5.2 parse-error landmine when a CHLD trap is set
  # (regression: test_recovery_mint_and_delivery_log_avoid_sibling_subst in
  # tests/fm-wake-queue.test.sh).
  # Pid/date failures stay unchecked like the pre-fix sibling assignment so a
  # grammar-valid token is still minted and the durable wake row still appends.
  local marker=$1 kind=$2 generation=${3:-} status=${4:-pending} tmp pid epoch token
  FM_RECOVERY_MARKER_WRITTEN_TOKEN=
  case "$kind" in handling|downtime) ;; *) return 1 ;; esac
  case "$status" in pending|announced|acked) ;; *) return 1 ;; esac
  tmp=$(mktemp "${marker}.tmp.XXXXXX") || return 1
  if [ -z "$generation" ]; then
    # Prefer fm_current_pid's output-var form so the pid is not itself a $().
    fm_current_pid pid
    epoch=$(date +%s)
    generation="${pid}.${epoch}.${tmp##*.}"
  fi
  token="$status:$kind:$generation"
  if ! printf '%s\n' "$token" > "$tmp" \
    || ! chmod 0600 "$tmp" \
    || ! _fm_atomic_replace "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
  FM_RECOVERY_MARKER_WRITTEN_TOKEN=$token
}

# Apply the downtime republication states owned by docs/watcher-continuity.md
# while preserving an outstanding generation-bound acknowledgement. A handback
# source republishes the current episode as already announced: the close it
# hands to main is that episode's delivery.
_fm_recovery_marker_publish() {
  local marker=$1 kind=${2:-downtime} bound=${3:-} source=${4:-watcher}
  local lock saved_token generation='' status=pending previous_append_token='' guard=${5:-}
  if [ "$#" -ge 5 ]; then shift 5; else set --; fi
  case "$kind" in handling|downtime) ;; *) return 1 ;; esac
  case "$source" in watcher|append|handback) ;; *) return 1 ;; esac
  if [ "$source" = append ]; then
    FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=
    FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=
  fi
  lock="${marker}.lock"
  if [ -n "$bound" ]; then
    fm_lock_acquire_wait_max "$lock" "$bound" || return 1
  else
    fm_lock_acquire_wait "$lock" || return 1
  fi
  if [ -d "$marker" ] && [ ! -L "$marker" ]; then
    fm_lock_release "$lock"
    return 1
  fi
  # A guarded append owns the queue lock already. Check after the last lock
  # wait and before publishing recovery evidence, including an absent marker.
  if [ -n "$guard" ] && ! "$guard" "$@"; then
    fm_lock_release "$lock"
    return 3
  fi
  if [ "$kind" = downtime ]; then
    # Read inline rather than in a command substitution: this runs inside the
    # marker-lock critical section, so it must not add a subshell fork there.
    # The token is restored because publishing owns no snapshot of its own.
    saved_token=$FM_RECOVERY_MARKER_TOKEN
    if fm_recovery_marker_read "$marker"; then
      if [ "$source" = append ]; then
        previous_append_token=$FM_RECOVERY_MARKER_TOKEN
      fi
      case "$FM_RECOVERY_MARKER_TOKEN" in
        pending:handling:*|pending:downtime:*)
          generation=${FM_RECOVERY_MARKER_TOKEN##*:}
          status=pending
          ;;
        announced:handling:*)
          generation=${FM_RECOVERY_MARKER_TOKEN##*:}
          status=pending
          ;;
        announced:downtime:*)
          if [ "$source" != append ]; then
            generation=${FM_RECOVERY_MARKER_TOKEN##*:}
            status=announced
          fi
          ;;
      esac
    fi
    FM_RECOVERY_MARKER_TOKEN=$saved_token
    [ "$source" != handback ] || status=announced
  fi
  if ! _fm_recovery_marker_write_locked "$marker" "$kind" "$generation" "$status"; then
    fm_lock_release "$lock"
    return 1
  fi
  if [ -n "$previous_append_token" ] \
    && [ "$previous_append_token" != "$FM_RECOVERY_MARKER_WRITTEN_TOKEN" ]; then
    FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=$previous_append_token
    FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=$FM_RECOVERY_MARKER_WRITTEN_TOKEN
  fi
  fm_lock_release "$lock"
}

_fm_recovery_marker_restore_token_locked() {
  local marker=$1 token=$2 status kind_and_generation kind generation
  status=${token%%:*}
  kind_and_generation=${token#*:}
  kind=${kind_and_generation%%:*}
  generation=${token##*:}
  _fm_recovery_marker_write_locked "$marker" "$kind" "$generation" "$status"
}

_fm_wake_append_recovery_restore_locked() {
  local marker="$STATE/.watcher-down" lock previous=$FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN
  [ -n "$previous" ] || return 0
  lock="${marker}.lock"
  fm_lock_acquire_wait "$lock" || return 1
  if ! fm_recovery_marker_read "$marker" \
    || [ "$FM_RECOVERY_MARKER_TOKEN" != "$FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN" ]; then
    fm_lock_release "$lock"
    return 1
  fi
  if ! _fm_recovery_marker_restore_token_locked "$marker" "$previous"; then
    fm_lock_release "$lock"
    return 1
  fi
  FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=
  FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=
  fm_lock_release "$lock"
}

_fm_recovery_marker_begin_handling() {
  local marker=$1 expected_generation=${2:-} lock line generation
  lock="${marker}.lock"
  fm_lock_acquire_wait "$lock" || return 1
  if ! fm_recovery_marker_read "$marker"; then
    fm_lock_release "$lock"
    return 1
  fi
  line=$FM_RECOVERY_MARKER_TOKEN
  generation=${line##*:}
  if [ -n "$expected_generation" ] && [ "$generation" != "$expected_generation" ]; then
    fm_lock_release "$lock"
    return 3
  fi
  case "$line" in
    pending:handling:*|announced:handling:*) ;;
    acked:handling:*|acked:downtime:*)
      # An already-retired episode confirms as a no-op when the caller names
      # its generation: the drain acknowledged it after the successor started
      # but before the delivery confirmation ran. Without a named generation
      # there is nothing to match, so keep the rejection.
      # docs/watcher-continuity.md owns the recovery-episode contract.
      if [ -z "$expected_generation" ]; then
        fm_lock_release "$lock"
        return 1
      fi
      ;;
    pending:downtime:*)
      if ! _fm_recovery_marker_write_locked "$marker" handling "$generation"; then
        fm_lock_release "$lock"
        return 1
      fi
      FM_RECOVERY_MARKER_TOKEN="pending:handling:$generation"
      ;;
    announced:downtime:*)
      if ! _fm_recovery_marker_write_locked "$marker" handling "$generation" announced; then
        fm_lock_release "$lock"
        return 1
      fi
      FM_RECOVERY_MARKER_TOKEN="announced:handling:$generation"
      ;;
    *) fm_lock_release "$lock"; return 1 ;;
  esac
  fm_lock_release "$lock"
}

fm_recovery_marker_snapshot() {
  local marker=$1 lock
  FM_RECOVERY_MARKER_TOKEN=
  lock="${marker}.lock"
  fm_lock_acquire_wait "$lock" || return 1
  fm_recovery_marker_read "$marker" || true
  fm_lock_release "$lock"
}

_fm_recovery_marker_handling_settled() {
  local marker=$1 lock line
  lock="${marker}.lock"
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  if ! fm_lock_acquire_wait "$lock"; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 1
  fi
  if [ -s "$FM_WAKE_QUEUE" ]; then
    if ! fm_recovery_marker_read "$marker"; then
      fm_lock_release "$lock"
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"
      return 1
    fi
    line=$FM_RECOVERY_MARKER_TOKEN
    case "$line" in
      pending:handling:*|announced:handling:*)
        if ! _fm_recovery_marker_write_locked "$marker" downtime "${line##*:}"; then
          fm_lock_release "$lock"
          fm_lock_release "$FM_WAKE_QUEUE_LOCK"
          return 1
        fi
        ;;
      pending:downtime:*|announced:downtime:*|acked:*) ;;
    esac
  fi
  fm_lock_release "$lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
}

_fm_recovery_marker_ack() {
  local marker=$1 expected_generation=$2 lock tmp line
  [ -n "$expected_generation" ] || return 2
  lock="${marker}.lock"
  fm_lock_acquire_wait "$lock" || return 1
  if ! fm_recovery_marker_read "$marker" \
    || [ "${FM_RECOVERY_MARKER_TOKEN##*:}" != "$expected_generation" ]; then
    fm_lock_release "$lock"
    return 3
  fi
  line=$FM_RECOVERY_MARKER_TOKEN
  case "$line" in
    pending:*|announced:*) line="acked:${line#*:}" ;;
    acked:*) fm_lock_release "$lock"; return 0 ;;
    *) fm_lock_release "$lock"; return 1 ;;
  esac
  tmp=$(mktemp "${marker}.tmp.XXXXXX") || { fm_lock_release "$lock"; return 1; }
  if ! printf '%s\n' "$line" > "$tmp" \
    || ! chmod 0600 "$tmp" \
    || ! mv -f -- "$tmp" "$marker"; then
    rm -f -- "$tmp"
    fm_lock_release "$lock"
    return 1
  fi
  fm_lock_release "$lock"
}

# Bounded-or-plain acquire for the recovery transitions a caller may bound.
# On a bounded refusal it records which lock refused and the last holder the
# acquire saw, so the caller can print the typed startup diagnostic
# (bin/fm-watch.sh startup_lock_failed).
# shellcheck disable=SC2034 # Read by sourcing callers after a bounded refusal.
FM_RECOVERY_HELD_LOCK=
# shellcheck disable=SC2034 # Read by sourcing callers after a bounded refusal.
FM_RECOVERY_HELD_PID=
fm_recovery_lock_wait() {  # <lockdir> <bound-seconds>
  FM_RECOVERY_HELD_LOCK=
  FM_RECOVERY_HELD_PID=
  if [ -n "$2" ]; then
    fm_lock_acquire_wait_max "$1" "$2" && return 0
    # shellcheck disable=SC2034 # Read by sourcing callers after a bounded refusal.
    FM_RECOVERY_HELD_LOCK=$1
    # shellcheck disable=SC2034 # Read by sourcing callers after a bounded refusal.
    FM_RECOVERY_HELD_PID=${FM_LOCK_HELD_PID:-}
    return 1
  fi
  fm_lock_acquire_wait "$1"
}

_fm_recovery_marker_arm_check() {
  local marker=$1 bound=${2:-} lock line quarantine
  FM_RECOVERY_MARKER_ACTION='none'
  FM_RECOVERY_MARKER_QUEUED=0
  lock="${marker}.lock"
  fm_recovery_lock_wait "$FM_WAKE_QUEUE_LOCK" "$bound" || return 1
  if ! fm_recovery_lock_wait "$lock" "$bound"; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 1
  fi
  # shellcheck disable=SC2034 # Output read by callers after this function returns.
  [ ! -s "$FM_WAKE_QUEUE" ] || FM_RECOVERY_MARKER_QUEUED=1
  if [ ! -e "$marker" ] && [ ! -L "$marker" ]; then
    if [ -s "$FM_WAKE_QUEUE" ]; then
      if ! _fm_recovery_marker_write_locked "$marker" downtime "" announced; then
        fm_lock_release "$lock"
        fm_lock_release "$FM_WAKE_QUEUE_LOCK"
        return 1
      fi
      FM_RECOVERY_MARKER_ACTION='recover'
    fi
    fm_lock_release "$lock"
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 0
  fi
  if ! fm_recovery_marker_read "$marker"; then
    quarantine=$(mktemp -d "${marker}.invalid.XXXXXX") \
      || {
        fm_lock_release "$lock"
        fm_lock_release "$FM_WAKE_QUEUE_LOCK"
        return 1
      }
    if ! mv -- "$marker" "$quarantine/marker" \
      || ! _fm_recovery_marker_write_locked "$marker" downtime "" announced; then
      rmdir "$quarantine" 2>/dev/null || true
      fm_lock_release "$lock"
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"
      return 1
    fi
    FM_RECOVERY_MARKER_ACTION='recover'
    fm_lock_release "$lock"
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 0
  fi
  line=$FM_RECOVERY_MARKER_TOKEN
  case "$line" in
    pending:handling:*|announced:handling:*|announced:downtime:*)
      FM_RECOVERY_MARKER_ACTION='wait'
      fm_lock_release "$lock"
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"
      return 0
      ;;
    pending:downtime:*)
      if ! _fm_recovery_marker_write_locked "$marker" downtime "${line##*:}" announced; then
        fm_lock_release "$lock"
        fm_lock_release "$FM_WAKE_QUEUE_LOCK"
        return 1
      fi
      FM_RECOVERY_MARKER_TOKEN="announced:downtime:${line##*:}"
      FM_RECOVERY_MARKER_ACTION='recover'
      ;;
    acked:*)
      if [ -s "$FM_WAKE_QUEUE" ]; then
        if ! _fm_recovery_marker_write_locked "$marker" downtime "" announced; then
          fm_lock_release "$lock"
          fm_lock_release "$FM_WAKE_QUEUE_LOCK"
          return 1
        fi
        # shellcheck disable=SC2034 # Output read by callers after this function returns.
        FM_RECOVERY_MARKER_ACTION='recover'
      fi
      ;;
  esac
  fm_lock_release "$lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
}

# Settle only the announced generation the watcher inspected, with no queue
# rows at all (including branch grants and malformed rows). A later append
# must either veto settlement here or publish a fresh pending generation.
fm_recovery_marker_settle_empty() {  # <marker> <announced-downtime-token>
  local marker=$1 expected=$2 lock="$1.lock" rc=1
  case "$expected" in announced:downtime:*) ;; *) return 1 ;; esac
  fm_lock_try_acquire "$FM_WAKE_QUEUE_LOCK" || return 1
  if fm_lock_try_acquire "$lock"; then
    if { { [ ! -e "$FM_WAKE_QUEUE" ] && [ ! -L "$FM_WAKE_QUEUE" ]; } \
      || { [ -f "$FM_WAKE_QUEUE" ] && [ -r "$FM_WAKE_QUEUE" ] \
        && [ ! -L "$FM_WAKE_QUEUE" ] && [ ! -s "$FM_WAKE_QUEUE" ]; }; } \
      && fm_recovery_marker_read "$marker" && [ "$FM_RECOVERY_MARKER_TOKEN" = "$expected" ]; then
      _fm_recovery_marker_write_locked "$marker" downtime "${expected##*:}" acked && rc=0
    fi
    fm_lock_release "$lock"
  fi
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$rc"
}

# Apply the owner-documented announced-episode arm transition atomically with
# the queue read. Handling successors and foreground checkpoints must not call
# this transition.
_fm_recovery_marker_reopen_announced() {
  local marker=$1 bound=${2:-} lock
  lock="${marker}.lock"
  fm_recovery_lock_wait "$FM_WAKE_QUEUE_LOCK" "$bound" || return 1
  if ! fm_recovery_lock_wait "$lock" "$bound"; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 1
  fi
  if ! fm_recovery_marker_read "$marker"; then
    fm_lock_release "$lock"
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 0
  fi
  case "$FM_RECOVERY_MARKER_TOKEN" in
    announced:*)
      if [ -s "$FM_WAKE_QUEUE" ] \
        && ! _fm_recovery_marker_write_locked "$marker" downtime ""; then
        fm_lock_release "$lock"
        fm_lock_release "$FM_WAKE_QUEUE_LOCK"
        return 1
      fi
      ;;
  esac
  fm_lock_release "$lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
}

# The handover rule for a watcher stopped by bin/fm-watch-arm.sh --take-over
# (docs/watcher-continuity.md "Generation reuse" owns it). The snapshot reads
# the marker token and the queue's append sequence under both locks before the
# stop; handover-restore puts an acknowledged token back only while that
# sequence is unchanged and the marker reads the fresh pending downtime the
# stopped watcher's own close published.
FM_RECOVERY_HANDOVER_TOKEN=
FM_RECOVERY_HANDOVER_SEQ=
fm_recovery_marker_handover_snapshot() {  # <marker>
  local marker=$1 lock
  FM_RECOVERY_HANDOVER_TOKEN=
  FM_RECOVERY_HANDOVER_SEQ=
  lock="${marker}.lock"
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  if ! fm_lock_acquire_wait "$lock"; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 1
  fi
  if fm_recovery_marker_read "$marker"; then
    # shellcheck disable=SC2034 # Read by callers after this function returns.
    FM_RECOVERY_HANDOVER_TOKEN=$FM_RECOVERY_MARKER_TOKEN
  fi
  # shellcheck disable=SC2034 # Read by callers after this function returns.
  FM_RECOVERY_HANDOVER_SEQ=$(cat "$STATE/.wake-queue.seq" 2>/dev/null || true)
  fm_lock_release "$lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
}

_fm_recovery_marker_handover_restore() {
  local marker=$1 token=$2 seq=$3 lock status=0
  case "$token" in acked:*) ;; *) return 0 ;; esac
  lock="${marker}.lock"
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  if ! fm_lock_acquire_wait "$lock"; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 1
  fi
  if [ "$(cat "$STATE/.wake-queue.seq" 2>/dev/null || true)" = "$seq" ] \
    && fm_recovery_marker_read "$marker"; then
    case "$FM_RECOVERY_MARKER_TOKEN" in
      pending:downtime:*)
        if [ "${FM_RECOVERY_MARKER_TOKEN##*:}" != "${token##*:}" ]; then
          _fm_recovery_marker_restore_token_locked "$marker" "$token" || status=1
        fi
        ;;
    esac
  fi
  fm_lock_release "$lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$status"
}

fm_recovery_transition() {
  local marker=$1 action=$2 target=${3:-} value=${4:-} bound=${5:-}
  case "$action" in
    handover-restore)
      _fm_recovery_marker_handover_restore "$marker" "$target" "$value"
      ;;
    publish)
      _fm_recovery_marker_publish "$marker" "${target:-downtime}" "$bound"
      ;;
    acknowledge)
      _fm_recovery_marker_ack "$marker" "$target"
      ;;
    arm-check)
      _fm_recovery_marker_arm_check "$marker" "$bound"
      ;;
    reopen-announced)
      _fm_recovery_marker_reopen_announced "$marker" "$bound"
      ;;
    handling-settled)
      _fm_recovery_marker_handling_settled "$marker"
      ;;
    handback)
      _fm_recovery_marker_publish "$marker" downtime "" handback
      ;;
    release-lock)
      [ -n "$target" ] || return 1
      _fm_recovery_marker_publish "$marker" "${value:-downtime}" "$bound" || return 1
      fm_lock_release "$target"
      ;;
    release-lock-existing)
      [ -n "$target" ] || return 1
      local lock="${marker}.lock"
      if [ -n "$bound" ]; then
        fm_lock_acquire_wait_max "$lock" "$bound" || return 1
      else
        fm_lock_acquire_wait "$lock" || return 1
      fi
      if ! fm_recovery_marker_read "$marker"; then
        fm_lock_release "$lock"
        return 1
      fi
      fm_lock_release "$target"
      fm_lock_release "$lock"
      ;;
    clear-stale-lock)
      [ -n "$target" ] || return 1
      _fm_recovery_marker_publish "$marker" "${value:-downtime}" "$bound" || return 1
      fm_lock_remove_path "$target"
      ;;
    *) return 2 ;;
  esac
}

fm_recovery_marker_publish() {
  fm_recovery_transition "$1" publish "${2:-downtime}"
}

fm_recovery_marker_handback() {
  fm_recovery_transition "$1" handback
}

fm_recovery_marker_ack() {
  fm_recovery_transition "$1" acknowledge "$2"
}

fm_recovery_marker_handling_settled() {
  fm_recovery_transition "$1" handling-settled
}

fm_recovery_marker_begin_handling() {
  _fm_recovery_marker_begin_handling "$1" "${2:-}"
}

fm_recovery_marker_arm_check() {
  fm_recovery_transition "$1" arm-check "" "" "${2:-}"
}

fm_recovery_marker_reopen_announced() {
  fm_recovery_transition "$1" reopen-announced "" "" "${2:-}"
}

fm_recovery_marker_handover_restore() {  # <marker> <snapshot-token> <snapshot-seq>
  fm_recovery_transition "$1" handover-restore "$2" "$3"
}

# fm_lock_reap_dead_link <lockdir>
# Remove a dead real-directory lock, or a link lock without a nested mutex.
# For links, renaming the
# dead owner directory to this process's tombstone elects exactly one reaper,
# so a competing reaper that verified the same dead owner cannot remove a
# successor's link. A reaper that died after winning leaves its tombstone; a
# later reaper re-elects itself by renaming that dead reaper's tombstone, and a
# reaper whose own election a trap interrupted resumes it from its tombstone.
# The name publishes the reaper's start time with the election rename, rather
# than the dead holder's pid-start inside the directory. Hex keeps the same
# start-time identity portable in filenames. Legacy names and unavailable
# probes keep the PID-only answer; only a proven mismatch permits takeover.
fm_lock_reap_dead_link() {
  local lockdir=$1 owner pid token tomb current reaper recorded start
  if [ -d "$lockdir" ] && [ ! -L "$lockdir" ]; then
    fm_lock_remove_path "$lockdir" stale
    return
  fi
  [ -L "$lockdir" ] || return 1
  owner=$(fm_lock_link_owner "$lockdir" 2>/dev/null) || return 1
  fm_current_pid current || return 1
  if [ -d "$owner" ]; then
    fm_file_to pid "$owner/pid" || true
    fm_lock_recheck_stale_owner "$lockdir" "$owner" "$pid" || return 1
    token=$owner
  else
    token=
    for tomb in "$owner".reaped.*; do
      [ -d "$tomb" ] || continue
      reaper=${tomb##*.reaped.}
      pid=${reaper%%.start-*}
      if [ "$pid" != "$current" ] && fm_pid_alive "$pid"; then
        case "$reaper" in
          *.start-*) recorded=${reaper#*.start-} ;;
          *) return 1 ;;
        esac
        [ -n "$recorded" ] || return 1
        start=$(fm_pid_start_time "$pid" 2>/dev/null || true)
        [ -n "$start" ] || return 1
        start=$(printf '%s' "$start" | od -An -v -tx1 | tr -d '[:space:]')
        [ "$start" != "$recorded" ] || return 1
      fi
      token=$tomb
    done
    [ -n "$token" ] || return 1
  fi
  tomb="$owner.reaped.$current"
  start=$(fm_pid_start_time "$current" 2>/dev/null || true)
  if [ -n "$start" ]; then
    start=$(printf '%s' "$start" | od -An -v -tx1 | tr -d '[:space:]')
    tomb="$tomb.start-$start"
  fi
  if [ "$token" != "$tomb" ]; then
    mv -- "$token" "$tomb" 2>/dev/null || return 1
  fi
  if fm_lock_points_to_owner "$lockdir" "$owner"; then
    rm -f "$lockdir" 2>/dev/null || true
  fi
  fm_lock_discard_owner "$tomb"
}

# Acquire the short-lived steal mutex without recursively creating another
# steal mutex. A dead holder is reaped once; a dead nested steal marker left by
# the former recursive reclaim is reaped too so it cannot block the claim. A
# hold abandoned by this very process (a trap interrupted its critical section)
# is reclaimed like fm_lock_try_acquire's self-held branch.
fm_lock_try_acquire_steal_mutex() {  # <steal-lock>
  local lockdir=$1 current
  FM_LOCK_OWNER_DIR=
  fm_lock_try_create "$lockdir" && return 0
  fm_current_pid current || return 1
  fm_lock_reap_dead_link "$lockdir.steal" || true
  if [ "$(cat "$lockdir/pid" 2>/dev/null || true)" = "$current" ]; then
    fm_lock_remove_path "$lockdir" || true
  elif [ -e "$lockdir" ] || [ -L "$lockdir" ]; then
    fm_lock_reap_dead_link "$lockdir" || return 1
  fi
  fm_lock_try_create "$lockdir"
}

fm_lock_try_acquire() {
  local lockdir=$1 marker_publish_bound=${2:-} pid steal cur rc steal_owner primary_owner current
  FM_LOCK_HELD_PID=
  FM_LOCK_HELD_PATH=
  FM_LOCK_OWNER_DIR=
  FM_LOCK_RECOVERED_PID=
  FM_LOCK_RECLAIM_FAILED_PATH=

  if fm_lock_try_create "$lockdir"; then
    return 0
  fi

  fm_current_pid current || return 1
  fm_file_to pid "$lockdir/pid" || true
  if [ -n "$pid" ] && [ "$pid" = "$current" ]; then
    # The recorded holder is THIS very process. Single-threaded bash can only
    # observe that when an interrupting trap abandoned the frame that held the
    # lock mid-critical-section (e.g. TERM inside a recovery-marker section,
    # with the EXIT path then re-acquiring the same lock), and every
    # lock-taking trap path in this repo exits rather than resuming the
    # interrupted frame. Spinning here deadlocks the exit path against itself
    # - the hang reproduced by the self-held reclaim regression in
    # tests/fm-wake-queue.test.sh - so reclaim the abandoned hold instead.
    fm_lock_remove_path "$lockdir" || true
    if fm_lock_try_create "$lockdir"; then
      return 0
    fi
    fm_file_to FM_LOCK_HELD_PID "$lockdir/pid" || true
    return 1
  fi
  if fm_lock_holder_alive "$lockdir" "$pid"; then
    FM_LOCK_HELD_PID=$pid
    return 1
  fi
  if fm_lock_mid_acquire_is_fresh "$lockdir" "$pid"; then
    FM_LOCK_HELD_PID=$pid
    return 1
  fi

  steal="$lockdir.steal"
  if ! fm_lock_try_acquire_steal_mutex "$steal"; then
    fm_file_to FM_LOCK_HELD_PID "$lockdir/pid" || true
    FM_LOCK_OWNER_DIR=
    return 1
  fi
  steal_owner=${FM_LOCK_OWNER_DIR:-}

  fm_file_to cur "$lockdir/pid" || true
  if fm_lock_holder_alive "$lockdir" "$cur"; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$cur
    FM_LOCK_OWNER_DIR=
    return 1
  fi
  if fm_lock_mid_acquire_is_fresh "$lockdir" "$cur"; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$cur
    FM_LOCK_OWNER_DIR=
    return 1
  fi
  if ! fm_lock_points_to_owner "$steal" "$steal_owner"; then
    fm_lock_release "$steal"
    fm_file_to FM_LOCK_HELD_PID "$lockdir/pid" || true
    FM_LOCK_OWNER_DIR=
    return 1
  fi

  primary_owner=
  if [ -L "$lockdir" ]; then
    primary_owner=$(fm_lock_link_owner "$lockdir" 2>/dev/null || true)
  fi
  fm_file_to cur "$lockdir/pid" || true
  if ! fm_lock_recheck_stale_owner "$lockdir" "$primary_owner" "$cur"; then
    fm_lock_release "$steal"
    fm_file_to FM_LOCK_HELD_PID "$lockdir/pid" || true
    FM_LOCK_OWNER_DIR=
    return 1
  fi

  if [ "$lockdir" = "$STATE/.watch.lock" ] \
    && ! _fm_recovery_marker_publish "$STATE/.watcher-down" downtime "$marker_publish_bound"; then
    fm_lock_release "$steal"
    if [ -n "$marker_publish_bound" ]; then
      # The marker lock refused inside the caller's bound: surface it as the
      # blocking lock rather than the dead watch-lock holder, and keep the
      # holder pid the marker acquire last reported.
      # shellcheck disable=SC2034 # Read by sourcing callers after try_acquire fails.
      FM_LOCK_HELD_PATH="$STATE/.watcher-down.lock"
    else
      FM_LOCK_HELD_PID=$cur
    fi
    FM_LOCK_OWNER_DIR=
    return 1
  fi
  fm_lock_remove_path "$lockdir" stale || true
  rc=1
  if fm_lock_try_create "$lockdir" "$steal_owner"; then
    rc=0
    # shellcheck disable=SC2034 # Read by sourcing callers after lock acquisition.
    FM_LOCK_RECOVERED_PID=$cur
  fi
  if [ "$rc" -ne 0 ]; then
    # shellcheck disable=SC2034 # Read by callers after fm_lock_try_acquire returns.
    fm_file_to FM_LOCK_HELD_PID "$lockdir/pid" || true
    FM_LOCK_OWNER_DIR=
  fi
  fm_lock_release "$steal"
  return "$rc"
}

# A lock is created inside its parent directory, so once that directory is gone
# (a removed home, state directory, or temporary test root) no retry can ever
# succeed. Succeeds only when the parent is still missing after a 0.1s recheck,
# so a directory being renamed into place is not mistaken for a removal.
fm_lock_parent_gone() {  # <lockdir>
  local parent
  case "$1" in
    */*) parent=${1%/*} ;;
    *) parent=. ;;
  esac
  [ -n "$parent" ] || parent=/
  [ -d "$parent" ] && return 1
  sleep 0.1
  [ ! -d "$parent" ]
}

# Wait for a lock without a contention deadline. The 0.1s retry serves short
# critical sections, where a wider interval would delay every handoff between
# the watcher and its writers. It returns 1 within 0.2s of its parent's removal
# (fm_lock_parent_gone) instead of polling for a lock that can never exist.
# Callers that handle failure may opt into --refuse-unreapable to refuse a
# stale real directory that cannot be removed, naming its exact path. The
# ordinary wait and live contention retain their behavior without a deadline.
fm_lock_acquire_wait() {
  local lockdir=$1 refuse_unreapable=${2:-}
  while ! fm_lock_try_acquire "$lockdir"; do
    if [ "$refuse_unreapable" = --refuse-unreapable ] && [ -n "${FM_LOCK_RECLAIM_FAILED_PATH:-}" ]; then
      echo "error: cannot reclaim lock directory $FM_LOCK_RECLAIM_FAILED_PATH; inspect its contents and permissions" >&2
      return 1
    fi
    ! fm_lock_parent_gone "$lockdir" || return 1
    sleep 0.1
  done
}

# Bounded in-process variant of fm_lock_acquire_wait for the watcher's EXIT
# cleanup: a live foreign holder must not let one TERM strand the watcher in
# its trap, so the wait gives up after <seconds> and leaves the ordinary
# stale-owner evidence for the next acquirer to reclaim.
#
# One blocker is allowed a single extra window: a link whose holder never
# published its pid. fm_lock_mid_acquire_is_fresh defers to such a lock for a
# whole freshness window before it can be stolen, and a creator killed or
# starved inside its claim write leaves exactly that state behind. When the
# bound is no larger than the window (the cleanup default matches the
# freshness floor), that residue would consume the entire wait without ever
# becoming reclaimable, so at the deadline a still-unpublished pid earns up to
# one freshness window more - still bounded, and any published pid, live or
# dead, returns at the original bound.
fm_lock_acquire_wait_max() {  # <lockdir> <max-seconds>
  local lockdir=$1 seconds=$2 deadline grace_deadline='' pid
  deadline=$((SECONDS + seconds))
  while ! fm_lock_try_acquire "$lockdir"; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      fm_file_to pid "$lockdir/pid" || true
      case "$pid" in
        ''|*[!0-9]*)
          if [ -z "$grace_deadline" ]; then
            grace_deadline=$FM_LOCK_STALE_AFTER
            [ "$grace_deadline" -lt 2 ] && grace_deadline=2
            grace_deadline=$((deadline + grace_deadline))
          fi
          [ "$SECONDS" -lt "$grace_deadline" ] || return 1
          ;;
        *) return 1 ;;
      esac
    fi
    sleep 0.1
  done
}

# Acquire in the timed helper process, then transfer the lock record to the
# waiting caller before exiting. The lock's ordinary stale-owner recovery makes
# every interruption safe: before transfer the helper is the owner; after
# transfer the still-live caller is the owner.
_fm_lock_acquire_wait_handoff() {  # <lockdir> <caller-pid>
  local lockdir=$1 caller_pid=$2 ownerdir current back caller_start
  case "$caller_pid" in ''|*[!0-9]*) return 1 ;; esac
  fm_pid_alive "$caller_pid" || return 1
  trap 'fm_lock_release "$lockdir"; exit 143' TERM INT
  fm_lock_acquire_wait "$lockdir" || return 1
  if [ -L "$lockdir" ]; then
    ownerdir=$(fm_lock_link_owner "$lockdir" 2>/dev/null) || {
      fm_lock_release "$lockdir"
      return 1
    }
  else
    ownerdir=$lockdir
  fi
  fm_current_pid current || { fm_lock_release "$lockdir"; return 1; }
  fm_file_to back "$ownerdir/pid" || true
  # Drop this helper's start time before the pid changes hands and record the
  # caller's only after, so fm_lock_holder_alive never pairs one holder's pid
  # with the other's start time. The pid handoff itself renames a same-
  # directory temporary so a helper killed mid-write cannot leave the linked
  # owner dir with an empty pid (see fm_lock_claim for the hazard).
  if [ "$back" != "$current" ] \
    || ! rm -f "$ownerdir/pid-start" 2>/dev/null \
    || ! { printf '%s\n' "$caller_pid" > "$ownerdir/pid.tmp.${BASHPID:-$$}" \
        && mv -f "$ownerdir/pid.tmp.${BASHPID:-$$}" "$ownerdir/pid"; } 2>/dev/null \
    || [ "$(cat "$ownerdir/pid" 2>/dev/null || true)" != "$caller_pid" ]; then
    rm -f "$ownerdir/pid.tmp.${BASHPID:-$$}" 2>/dev/null || true
    fm_lock_release "$lockdir"
    return 1
  fi
  caller_start=$(fm_pid_start_time "$caller_pid" 2>/dev/null || true)
  [ -z "$caller_start" ] \
    || printf '%s\n' "$caller_start" > "$ownerdir/pid-start" 2>/dev/null || true
  trap - TERM INT
}

# fm_lock_acquire_wait_bounded <lockdir> <positive-seconds>
#
# Bounded acquire variant. It preserves the ordinary wait/reclaim behavior
# until fm-timeout-lib.sh's hard deadline, returns 124 for retriable contention,
# and leaves FM_LOCK_HELD_PID naming a live holder when one is known.
# Use it where a caller must refuse rather than block: wake presentation, and
# the guarded remote link clear, whose whole contract is to return a
# reconciliation refusal instead of wedging an unattended close.
# Mutation-critical callers that can safely block keep fm_lock_acquire_wait.
fm_lock_acquire_wait_bounded() {
  local lockdir=$1 seconds=$2 caller_pid rc owner_pid
  case "$seconds" in ''|*[!0-9]*|0) return 2 ;; esac
  _fm_wake_require_timeout || return 1
  if fm_lock_try_acquire "$lockdir"; then
    return 0
  fi

  fm_current_pid caller_pid || return 1
  # shellcheck disable=SC2016 # Positional parameters expand in the child shell.
  if fm_run_timed "$seconds" env \
    "FM_STATE_OVERRIDE=$STATE" \
    "FM_ROOT_OVERRIDE=$FM_ROOT" \
    "FM_LOCK_STALE_AFTER=$FM_LOCK_STALE_AFTER" \
    bash -c '. "$1"; _fm_lock_acquire_wait_handoff "$2" "$3"' \
      _ "$FM_WAKE_LIB_DIR/fm-wake-lib.sh" "$lockdir" "$caller_pid" \
      </dev/null >/dev/null 2>&1; then
    rc=0
  else
    rc=$?
  fi

  fm_file_to owner_pid "$lockdir/pid" || true
  if [ "$owner_pid" = "$caller_pid" ]; then
    return 0
  fi
  [ "$rc" -ne 0 ] || rc=1
  # A deadline can kill the helper just after it acquired and before handoff.
  # Give ordinary stale-owner recovery one final non-blocking chance so that
  # helper cleanup cannot manufacture a false contention advisory.
  if fm_lock_try_acquire "$lockdir"; then
    return 0
  fi
  if [ "$rc" -eq 124 ]; then
    fm_file_to owner_pid "$lockdir/pid" || true
    # shellcheck disable=SC2034 # Output read by callers after bounded acquisition.
    FM_LOCK_HELD_PID=
    case "$owner_pid" in
      '')
        fm_lock_parent_gone "$lockdir" && return 1
        if [ -e "$lockdir" ] || [ -L "$lockdir" ]; then [ -d "$lockdir" ] || return 1; fi
        ;;
      *[!0-9]*|0) return 1 ;;
      *)
        if [ "$owner_pid" -gt 0 ] 2>/dev/null && fm_pid_alive "$owner_pid"; then
          FM_LOCK_HELD_PID=$owner_pid
        fi
        ;;
    esac
    return 124
  fi
  return "$rc"
}

# The owner directories this process linked its locks to, one "<lock>\t<owner>"
# row each, so a release whose link still resolves to that directory needs no
# readlink fork to name it. Anything else reads the link as before.
_FM_LOCK_OWNERS=()
_fm_lock_remember_owner() {  # <lockdir> <ownerdir>
  _fm_lock_forget_owner "$1"
  [ "${#_FM_LOCK_OWNERS[@]}" -lt 256 ] || _FM_LOCK_OWNERS=()
  _FM_LOCK_OWNERS+=("$1"$'\t'"$2")
}
_fm_lock_forget_owner() {  # <lockdir>
  local row
  local -a still_held=()
  [ "${#_FM_LOCK_OWNERS[@]}" -gt 0 ] || return 0
  for row in "${_FM_LOCK_OWNERS[@]}"; do
    [ "${row%%$'\t'*}" = "$1" ] || still_held+=("$row")
  done
  _FM_LOCK_OWNERS=(${still_held[@]+"${still_held[@]}"})
}
# Sets <output-variable> to the remembered owner of <lockdir> while the link
# still resolves to it; fails otherwise.
_fm_lock_remembered_owner_to() {  # <output-variable> <lockdir>
  local _flr_row _flr_owner
  [ "${#_FM_LOCK_OWNERS[@]}" -gt 0 ] || return 1
  for _flr_row in "${_FM_LOCK_OWNERS[@]}"; do
    [ "${_flr_row%%$'\t'*}" = "$2" ] || continue
    _flr_owner=${_flr_row#*$'\t'}
    [ -d "$_flr_owner" ] && [ ! -L "$_flr_owner" ] && [ "$2" -ef "$_flr_owner" ] || return 1
    printf -v "$1" '%s' "$_flr_owner"
    return 0
  done
  return 1
}

fm_lock_release() {
  local lockdir=$1 pid current ownerdir
  fm_current_pid current || return 1
  if [ -L "$lockdir" ]; then
    _fm_lock_remembered_owner_to ownerdir "$lockdir" \
      || fm_lock_link_owner_to ownerdir "$lockdir" 2>/dev/null || true
    _fm_lock_forget_owner "$lockdir"
    [ -n "$ownerdir" ] || return 0
    fm_file_to pid "$ownerdir/pid" || true
    [ "$pid" = "$current" ] || return 0
    fm_lock_points_to_owner "$lockdir" "$ownerdir" || return 0
    rm -f "$lockdir" 2>/dev/null || return 0
    fm_lock_discard_owner "$ownerdir"
    return 0
  fi
  fm_file_to pid "$lockdir/pid" || true
  [ "$pid" = "$current" ] || return 0
  fm_lock_clean_known_files "$lockdir"
  rmdir "$lockdir" 2>/dev/null || true
}

fm_meta_lock_path() {
  local meta=$1 dir base id
  dir=${meta%/*}
  base=${meta##*/}
  [ "$dir" != "$meta" ] || dir=.
  case "$base" in
    *.meta) id=${base%.meta} ;;
    *) return 1 ;;
  esac
  case "$id" in
    ''|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  printf '%s/.meta-%s.lock\n' "$dir" "$id"
}

# fm_task_set_lock_path: the per-home lock guarding WHICH tasks exist in a home,
# as opposed to fm_meta_lock_path, which guards one task's record.
#
# A per-task lock cannot protect a task that does not exist yet. Forced
# secondmate teardown enumerates a home's task set, locks what it found, and
# then re-enumerates while removing; a fresh spawn publishing a record inside
# that window is invisible to the first enumeration and visible to the second,
# so it gets destructively processed while never lifecycle-locked (reproduced
# with real agents: a record published 0.249s after teardown began was removed
# and its worktree returned to the pool, with both commands reporting success).
# Holding this lock from enumeration through cleanup makes the two operations
# serialize: either the spawn publishes first and the teardown's preflight
# covers it, or the teardown owns the set and the spawn refuses. Both directions
# fail closed.
fm_task_set_lock_path() {  # <state-dir>
  local state=$1
  [ -n "$state" ] || return 1
  case "$state" in *[$'\n\r\t']*) return 1 ;; esac
  printf '%s/.task-set.lock\n' "$state"
}

# The top-most firstmate home reachable from this one on THIS machine, used as
# the single anchor every local home agrees on for machine-local shared state.
#
# A local parent binding is followed upward. A remote parent binding terminates
# the walk at the current home, which is the correct answer rather than an
# error: the parent lives on another machine, so its filesystem can neither hold
# nor be observed by a lock taken here, and a remote-seeded home is itself the
# top of the local tree that fm_local_firstmate_state_dirs below enumerates
# (that walk already skips remote registry entries for the same reason).
# Refusing a remote binding instead made every operation anchored here fail
# closed inside a remote secondmate home and its local descendants.
#
# Everything else still fails closed: an unreadable or malformed binding, an
# unreachable local parent, a cycle, and a chain deeper than the bound.
fm_firstmate_root_home() {
  local home=${1:-$FM_HOME} marker parent seen="|" depth=0
  home=$(CDPATH='' cd -- "$home" 2>/dev/null && pwd -P) || return 1
  while [ -e "$home/.fm-secondmate-parent" ] || [ -L "$home/.fm-secondmate-parent" ]; do
    marker="$home/.fm-secondmate-parent"
    if ! command -v fm_secondmate_parent_record_parse >/dev/null 2>&1; then
      # shellcheck source=bin/fm-secondmate-parent-lib.sh
      . "$FM_WAKE_LIB_DIR/fm-secondmate-parent-lib.sh"
    fi
    fm_secondmate_parent_record_parse "$marker" || return 1
    case "$FM_SECONDMATE_PARENT_ROUTE" in
      local) ;;
      remote) break ;;
      *) return 1 ;;
    esac
    parent=$(CDPATH='' cd -- "$FM_SECONDMATE_PARENT_HOME" 2>/dev/null && pwd -P) || return 1
    case "$seen" in *"|$parent|"*) return 1 ;; esac
    seen="$seen$home|"
    home=$parent
    depth=$((depth + 1))
    [ "$depth" -le 64 ] || return 1
  done
  printf '%s\n' "$home"
}

# Every Firstmate state directory on THIS machine whose task records can share a
# machine-local resource with <first-state>: <first-state> itself, then the local
# root home and each local secondmate home registered below it, walked through
# every data/secondmates.md breadth-first. Remote registry entries are skipped,
# because their workers run on another machine.
#
# Sets FM_LOCAL_FIRSTMATE_STATES to that list, <first-state> first and without
# duplicates however each directory is spelled. Returns 1 with
# FM_LOCAL_FIRSTMATE_ERROR naming what could not be proved - an unresolvable
# root, an unsafe or malformed registry, or an unavailable registered local
# home - so a caller refuses rather than treating an unreadable home as one
# with no tasks. Requires bin/fm-secondmate-registry-lib.sh to be sourced first.
# shellcheck disable=SC2034 # FM_LOCAL_FIRSTMATE_ERROR is read by callers.
fm_local_firstmate_state_dirs() {  # <first-state>
  local first=$1 root home reg line child known existing i=0
  local -a homes
  FM_LOCAL_FIRSTMATE_STATES=("$first")
  FM_LOCAL_FIRSTMATE_ERROR=
  root=$(fm_firstmate_root_home "$FM_HOME") || {
    FM_LOCAL_FIRSTMATE_ERROR="cannot resolve the root Firstmate home"
    return 1
  }
  homes=("$root")
  while [ "$i" -lt "${#homes[@]}" ]; do
    home=${homes[$i]}
    i=$((i + 1))
    known=0
    for existing in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
      if [ "$existing" = "$home/state" ] || [ "$existing" -ef "$home/state" ]; then
        known=1
      fi
    done
    [ "$known" = 1 ] || FM_LOCAL_FIRSTMATE_STATES+=("$home/state")
    reg="$home/data/secondmates.md"
    [ ! -e "$reg" ] && [ ! -L "$reg" ] && continue
    [ -f "$reg" ] && [ ! -L "$reg" ] || {
      FM_LOCAL_FIRSTMATE_ERROR="local Firstmate registry is unsafe at $reg"
      return 1
    }
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        "- "*)
          secondmate_registry_parse_line "$line" || {
            FM_LOCAL_FIRSTMATE_ERROR="malformed local Firstmate registry entry in $reg"
            return 1
          }
          [ "$SECONDMATE_REGISTRY_REMOTE" -eq 0 ] || continue
          child=$([ -d "$SECONDMATE_REGISTRY_HOME" ] &&
            CDPATH='' cd -- "$SECONDMATE_REGISTRY_HOME" 2>/dev/null && pwd -P) || {
            FM_LOCAL_FIRSTMATE_ERROR="registered local Firstmate home is unavailable: $SECONDMATE_REGISTRY_HOME"
            return 1
          }
          known=0
          for existing in "${homes[@]}"; do
            [ "$existing" != "$child" ] || known=1
          done
          [ "$known" = 1 ] || homes+=("$child")
          ;;
      esac
    done < "$reg"
  done
}

# The one lock serializing Treehouse slot allocation and return within
# whichever pool a home uses, and project capacity admission across homes
# (bin/fm-project-capacity-lib.sh). A fresh spawn evaluates both under it on
# every backend that takes a Treehouse slot; capacity admission uses it on
# every backend.
#
# It is anchored in the local root home's state directory so that every home on
# this machine - the root, and each secondmate home below it, including a
# remote-seeded home and its own local descendants - derives the identical
# path. Its identity is the project's resolved origin, so separate clones of
# one origin share a single lock; an origin-less local-only project falls back
# to its own worktree top instead of failing to resolve.
fm_treehouse_project_lock_path() {  # <project-dir>
  local project=$1 root origin identity hash top
  [ -d "$project" ] || return 1
  root=$(fm_firstmate_root_home "$FM_HOME") || return 1
  origin=$(git -C "$project" remote get-url origin 2>/dev/null || true)
  if [ -n "$origin" ]; then
    case "$origin" in
      /*) [ ! -d "$origin" ] || origin=$(CDPATH='' cd -- "$origin" 2>/dev/null && pwd -P) || return 1 ;;
      *://*|*:* ) ;;
      *) [ ! -d "$project/$origin" ] || origin=$(CDPATH='' cd -- "$project/$origin" 2>/dev/null && pwd -P) || return 1 ;;
    esac
    identity=$origin
  else
    top=$(git -C "$project" rev-parse --show-toplevel 2>/dev/null) || return 1
    top=$(CDPATH='' cd -- "$top" 2>/dev/null && pwd -P) || return 1
    identity=$top
  fi
  hash=$(printf '%s' "$identity" | git hash-object --stdin 2>/dev/null) || return 1
  [ -d "$root/state" ] || return 1
  printf '%s/.treehouse-project-%s.lock\n' "$root/state" "$hash"
}

# The Treehouse root a task spawn from <home> passes to `treehouse get`, or
# nothing for Treehouse's own default root.
#
# Treehouse names a pool from the repository basename and its origin URL alone,
# so every clone of one origin on this machine resolves to the same default
# pool, and each slot in it is a linked worktree of whichever clone grew it. A
# secondmate home keeps standalone clones of its projects (bin/fm-home-seed.sh),
# so a slot from that shared pool is a worktree of another home's clone, and the
# spawn's worktree-of-project checks correctly refuse it. The root home keeps
# the default pool unchanged; every other local home roots its pools at
# ${TREEHOUSE_ROOT:-$HOME/.treehouse}/fm-secondmate/<home-id>, outside the
# Firstmate home, so a slot's ancestors never include that home's CLAUDE.md or
# AGENTS.md. A relative TREEHOUSE_ROOT is ignored in favor of $HOME/.treehouse;
# a root equal to the home, or under it, is refused. <home-id> is the git
# object id of the resolved home path. A remote home is the root of its own
# machine and keeps the default.
fm_treehouse_spawn_root() {  # <home>
  local home=$1 resolved root id base printed
  resolved=$(CDPATH='' cd -- "$home" 2>/dev/null && pwd -P) || return 1
  root=$(fm_firstmate_root_home "$resolved") || return 1
  [ "$root" != "$resolved" ] || return 0
  id=$(printf '%s' "$resolved" | git hash-object --stdin 2>/dev/null) || return 1
  [ -n "$id" ] || return 1
  base=
  case "${TREEHOUSE_ROOT:-}" in
    /*) base=$TREEHOUSE_ROOT ;;
  esac
  [ -n "$base" ] || [ -z "${HOME:-}" ] || base=$HOME/.treehouse
  [ -n "$base" ] || return 1
  if [ -d "$base" ]; then
    base=$(CDPATH='' cd -- "$base" && pwd -P) || return 1
  fi
  printed="$base/fm-secondmate/$id"
  case "$printed" in
    "$resolved"|"$resolved"/*) return 1 ;;
  esac
  printf '%s\n' "$printed"
}

# A Treehouse slot has the managed pool's fixed <pool>/<slot>/<repo> layout.
# Require both its pool state and the same Git common directory as the recorded
# project; an ordinary linked worktree is not evidence that Treehouse owns it.
fm_treehouse_pool_slot() {  # <project-dir> <worktree>
  local project=$1 worktree=$2 slot pool state project_common slot_common
  [ -d "$project" ] && [ -d "$worktree" ] || return 1
  slot=$(CDPATH='' cd -- "$worktree" 2>/dev/null && pwd -P) || return 1
  pool=$(dirname "$(dirname "$slot")")
  state="$pool/treehouse-state.json"
  [ -f "$state" ] && [ ! -L "$state" ] || return 1
  project_common=$(git -C "$project" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  slot_common=$(git -C "$slot" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  project_common=$(CDPATH='' cd -- "$project_common" 2>/dev/null && pwd -P) || return 1
  slot_common=$(CDPATH='' cd -- "$slot_common" 2>/dev/null && pwd -P) || return 1
  [ "$project_common" = "$slot_common" ]
}

# Slot-owner claim: which task a Treehouse pool slot currently belongs to.
#
# Treehouse can record ownership durably: `treehouse get --lease --lease-holder`
# reserves a slot under a label until `treehouse return --if-lease-holder`
# releases it, and Firstmate uses exactly that for secondmate homes
# (bin/fm-home-seed.sh). Herdr crewmate spawns take that path too; the other
# crewmate spawns acquire their slot through the interactive pane-driven
# `treehouse get`, whose state
# entry is a live process lease (owner_pid plus owner_started_at, and `treehouse
# status` reports in-use from the processes actually running under the path).
# That answers "is anything running here", never "which task owns this", and it
# is released by the very event that makes a task record stale - the worker
# exiting - so a slot whose lease has lapsed reads identical whether it is still
# this task's or has since been handed to another one. Firstmate therefore keeps
# its own claim on top: one file naming the task that took the slot, written by
# bin/fm-spawn.sh under the same project lock that allocates the slot and
# released by bin/fm-teardown.sh when the slot goes back to the pool. Moving
# the remaining crewmate spawns onto the durable lease is separate follow-up work.
#
# The claim lives at <pool>/<slot>/.fm-slot-owner - a sibling of the repo
# checkout rather than a file inside it - so claiming a slot can never dirty the
# copy teardown's landed-work checks inspect, and a returned slot carries no
# untracked leftover from it.
fm_treehouse_slot_owner_marker() {  # <worktree>
  local worktree=$1 slot
  slot=$(CDPATH='' cd -- "$worktree" 2>/dev/null && pwd -P) || return 1
  printf '%s/.fm-slot-owner\n' "$(dirname "$slot")"
}

# Claim a pool slot for a task, replacing whatever the previous holder left.
# The rename is atomic, so a reader either sees the old claim or the new one.
fm_treehouse_slot_owner_claim() {  # <worktree> <task-id> <home>
  local worktree=$1 id=$2 home=$3 marker tmp
  [ -n "$id" ] || return 1
  marker=$(fm_treehouse_slot_owner_marker "$worktree") || return 1
  # Only a plain claim file may be replaced: renaming onto a directory would
  # move the new claim inside it and leave the slot reading as unclaimable.
  if { [ -e "$marker" ] || [ -L "$marker" ]; } \
     && { [ ! -f "$marker" ] || [ -L "$marker" ]; }; then
    return 1
  fi
  tmp="$marker.tmp.${BASHPID:-$$}"
  rm -f "$tmp" || return 1
  {
    printf 'task=%s\n' "$id"
    printf 'home=%s\n' "$home"
  } > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$marker" 2>/dev/null || { rm -f "$tmp"; return 1; }
}

# Read the claim on a pool slot and compare it with a task id.
# Sets FM_TREEHOUSE_SLOT_OWNER to one of:
#   mine   - the claim names this task
#   other  - the claim names a different task, so the slot was reassigned
#   absent - no claim: the slot was taken before claims existed, or returned since
#   unsafe - a claim file exists but cannot be read as a claim
# FM_TREEHOUSE_SLOT_OWNER_ID and FM_TREEHOUSE_SLOT_OWNER_HOME carry the recorded
# claimant as evidence. The home is reported, never matched: a home that moved
# must not turn a task's own slot into a refusal.
fm_treehouse_slot_owner_state() {  # <worktree> <task-id>
  local worktree=$1 id=$2 marker line owner_id='' owner_home=''
  FM_TREEHOUSE_SLOT_OWNER=unsafe
  FM_TREEHOUSE_SLOT_OWNER_ID=
  FM_TREEHOUSE_SLOT_OWNER_HOME=
  marker=$(fm_treehouse_slot_owner_marker "$worktree") || return 0
  if [ ! -e "$marker" ] && [ ! -L "$marker" ]; then
    FM_TREEHOUSE_SLOT_OWNER=absent
    return 0
  fi
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      task=*) owner_id=${line#task=} ;;
      home=*) owner_home=${line#home=} ;;
    esac
  done < "$marker" || return 0
  [ -n "$owner_id" ] || return 0
  # shellcheck disable=SC2034 # Output globals, read by the sourcing caller.
  FM_TREEHOUSE_SLOT_OWNER_ID=$owner_id
  # shellcheck disable=SC2034 # Output globals, read by the sourcing caller.
  FM_TREEHOUSE_SLOT_OWNER_HOME=$owner_home
  if [ "$owner_id" = "$id" ]; then
    FM_TREEHOUSE_SLOT_OWNER=mine
  else
    FM_TREEHOUSE_SLOT_OWNER=other
  fi
}

# Drop a task's own claim once its slot is back in the pool. Never removes
# another task's claim, so a misdirected release cannot strip the evidence that
# protects the slot's real owner.
fm_treehouse_slot_owner_release() {  # <worktree> <task-id>
  local worktree=$1 id=$2 marker
  fm_treehouse_slot_owner_state "$worktree" "$id"
  [ "$FM_TREEHOUSE_SLOT_OWNER" = mine ] || return 0
  marker=$(fm_treehouse_slot_owner_marker "$worktree") || return 0
  rm -f "$marker" 2>/dev/null || true
}

fm_failure_episode_reset() {
  local state=$1 mode=${2:-acquire} lock current pid acquired=0 path
  lock="$state/.turnend-claude-blocks.lock"
  case "$mode" in
    acquire)
      fm_lock_try_acquire "$lock" || return 1
      acquired=1
      ;;
    held)
      fm_current_pid current || return 1
      fm_file_to pid "$lock/pid" || true
      [ "$pid" = "$current" ] || return 1
      ;;
    *) return 1 ;;
  esac
  for path in \
    "$state/.turnend-claude-blocks" \
    "$state/.claude-autoarm-failure-notified" \
    "$state/.claude-autoarm-failure-alarmed"
  do
    if [ -d "$path" ] && [ ! -L "$path" ]; then
      [ "$acquired" -eq 0 ] || fm_lock_release "$lock"
      return 1
    fi
  done
  if ! rm -f \
    "$state/.turnend-claude-blocks" \
    "$state/.claude-autoarm-failure-notified" \
    "$state/.claude-autoarm-failure-alarmed" \
    2>/dev/null; then
    [ "$acquired" -eq 0 ] || fm_lock_release "$lock"
    return 1
  fi
  [ "$acquired" -eq 0 ] || fm_lock_release "$lock"
  return 0
}

# --- Claude Stop auto-arm generation claims -----------------------------------
# Both Stop-event participants (bin/fm-claude-stop-autoarm.sh and
# bin/fm-turnend-guard.sh --claude) coordinate through the epoch ledger
# state/.claude-autoarm-epoch, whose monotonic epoch sequence IS the claim
# generation. This is an optimistic, generation-based single-flight design:
#
#   - The CURRENT claim is the ledger's latest entry: line 1 begins with the
#     "epoch=N owner_pid=P outcome=O updated_at=T" record. A "rewake" outcome
#     also records "session_pid=S recovery_generation=G", binding that
#     handling turn to its live session-lock owner and watcher recovery episode.
#     A same-session re-anchor of state/.lock moves S with lock line 1
#     (fm_autoarm_rekey_session). A claim taken by a Stop firing whose payload
#     named its Claude session also records "claude_session=C", which every
#     later owned write of that generation keeps.
#     Line 2 is the claiming process's pid-identity, the same identity every other
#     supervision lock in this repo records (fm_pid_identity above). The
#     identity is MANDATORY: a claimant that cannot record it does not claim
#     (continuity falls to the synchronous guard), and the identity is read
#     from the ledger entry alone - never substituted from any lock - so a
#     reused pid can never authenticate someone else's stale entry. Line 3 of an
#     arming entry that recorded owner_session_id is the session-lock identity
#     of the holder the claim was taken under, read by the session-lock bridge
#     when the holder is a tagged Windows pid.
#   - A claim is OPEN (fm_autoarm_claim_open) while its outcome is "arming",
#     its owner pid is alive, its recorded identity successfully recomputes
#     and matches that pid, its owner is still REACHABLE by its session -
#     either it DESCENDS from the numeric session-lock pid (state/.lock line 1)
#     or, for a tagged Windows session-lock pid that is outside the local
#     process table, its recorded owner_session_id matches the trusted session
#     id beside that lock (state/.lock-session) WHILE the recorded pid-identity
#     of the lock holder it claimed under (entry line 3) still recomputes from
#     the lock's current holder pid. A missing or malformed lock means no
#     session can receive a rewake. The id signal is the second one
#     the claiming hook's own admission accepts (fm_session_lock_owned_by_self),
#     so a background session whose bridge is recycled mid-cycle keeps its live
#     claim; pinning it to the recorded lock-holder identity is what keeps a
#     resumed session - same conversation id, new process - from reading its own
#     dead predecessor's orphan as open, even when that new process reuses the
#     dead holder's pid number - and it is not STUCK - stuck meaning both the
#     ledger entry and the watcher beacon (state/.last-watcher-beat) are older
#     than the guard grace, which proves the owner hung mid-arm with nothing
#     supervising (every legitimate arming phase with no watcher is bounded in
#     seconds, while a healthy hours-long cycle keeps the beacon beating).
#     The reachability test is what makes a claim deliverable: a hook whose
#     session exited mid-cycle stays alive, reparented to init, with no parent
#     to receive its exit 2, so deferring to it leaves the home deaf until a
#     captain turn (tests/fm-claude-stop-autoarm.test.sh,
#     test_orphaned_claim_from_dead_session_is_superseded_by_replacement). Such
#     an orphan fails both signals: it no longer descends from the replacement's
#     lock pid, and its recorded lock-holder identity is the dead session's,
#     whichever id the sidecar carries after lock recovery. An entry written by
#     a build before these fields existed records neither and falls back to the
#     descent signal alone.
#     For a firing that names its Claude session, a claim recorded under a
#     different claude_session is not open either: Claude delivers a hook's
#     exit-2 rewake to the session that launched it, so a claim from a session
#     Claude has since continued under a new id (a backgrounded session's
#     --fork-session resume, still under the lock-holding front end) can only
#     wake a conversation nobody runs. A claim or a caller without a session
#     is judged as before.
#   - Every firing DEFERS (exits 0) to an open claim; anything else - a
#     terminal outcome, a dead or identity-mismatched owner, a stuck owner, an
#     identityless entry, an earlier session's claim, or no claim at all - lets
#     the next firing take generation N+1 (fm_autoarm_claim_next). Taking a
#     newer generation IS the reclaim: a steady-state predecessor is never
#     signalled or revoked.
#   - NO mutex is ever held across a blocking step. The owner lock
#     state/.claude-autoarm.lock survives only as a micro-mutex serializing
#     individual ledger reads-then-writes (a few non-blocking file
#     operations); a holder that dies inside the hold is reclaimed by
#     fm_lock_try_acquire's ordinary dead-owner steal.
#   - A superseded owner goes COMPLETELY silent - cleanup only. Ownership is
#     re-verified before every side effect: each arm invocation, each
#     episode-state mutation, each ledger write, and each continuation.
#   - The irrevocable commit point of a translation is the EXIT STATUS: the
#     harness delivers the collected stderr banner only on exit 2 and discards
#     it on exit 0. Markerless outcomes commit with the owned terminal ledger
#     write. The once-per-episode failure notice commits only when its marker is
#     created after the winning "failed" write in the same owned critical
#     section. A superseded generation or failed required-marker creation is
#     refused and exits 0 silently even after printing; a later generation
#     supersedes the terminal entry and retries the notice.
#
# This structurally removes the failure classes the lock-held-across-arm
# design produced: a hung owner deferring every later firing forever (observed
# 2026-08-26: a hook hung mid-arm with its ledger frozen at "arming" kept the
# watcher from ever being auto-re-armed again; and 2026-08-14: a finished
# claim whose leftover lock silenced both participants for 40 beacon-less
# minutes), a reclaim mutex held across a blocking banner write recreating the
# same unreclaimable-live-owner shape, and a reclaimed-but-alive owner racing
# its replacement to translate one close twice.
#
# Two bounded residuals are ACCEPTED INTENT, because closing them absolutely
# would require a mutex held across output or steady-state revocation, both
# deliberately rejected: (1) an owner that dies between its owned terminal
# write and its own process exit leaves a committed outcome whose banner was
# never delivered (process-death territory; the durable wake queue retains the
# underlying event), and (2) a hung old-build owner that resumes during the
# one legacy upgrade window may add one duplicate continuation. Each residual
# costs at most one extra exit-2 continuation turn absorbed by the durable
# idempotent wake queue. A claim misread as stuck in a pathological race
# (e.g. a beacon read right at system wake) likewise yields at most one extra
# arm that the watcher singleton dedupes, while the superseded owner still
# goes silent.
#
# fm_autoarm_claim_abandoned / fm_autoarm_release_abandoned below survive as
# the LEGACY shim for a lock-holding claim from a pre-generation build (the
# lock carries a role file only in that legacy shape, and in the guard's own
# short terminal-check hold): a live legacy owner still defers per the legacy
# proof, and a proven-abandoned one is reclaimed once through the steal mutex
# - with an identity-verified live owner retired via TERM first, because old
# code cannot re-check generations - so an upgrade mid-session can neither
# double-arm nor deadlock behind a hung legacy hook.
_fm_autoarm_epoch_field() {  # <epoch-file> <field>
  local file=$1 field=$2 tok
  local -a toks=()
  [ -r "$file" ] || return 1
  # 2> before <: a failed input redirection reports through whatever stderr is
  # current when it runs, so the suppression has to be established first.
  IFS=' ' read -r -a toks 2>/dev/null < "$file" || return 1
  for tok in ${toks[@]+"${toks[@]}"}; do
    case "$tok" in
      "$field="?*) printf '%s\n' "${tok#*=}"; return 0 ;;
    esac
  done
  return 1
}

# Parse the current ledger claim. Sets FM_AUTOARM_GEN, FM_AUTOARM_OWNER,
# FM_AUTOARM_OUTCOME, FM_AUTOARM_SESSION, FM_AUTOARM_RECOVERY,
# FM_AUTOARM_OWNER_SESSION_ID, FM_AUTOARM_CLAUDE_SESSION (empty for an entry
# that recorded none), FM_AUTOARM_OWNER_LOCK_IDENTITY (line 3 of the
# entry: the session-lock identity of the holder as the claim was taken), and
# FM_AUTOARM_IDENTITY (line 2 of the entry, and ONLY
# line 2 - identity is never substituted from a lock, so a transient
# micro-mutex hold or a reused pid can never authenticate a stale entry).
fm_autoarm_ledger_read() {  # <state-dir>
  local state=$1 epoch
  epoch="$state/.claude-autoarm-epoch"
  FM_AUTOARM_GEN=
  FM_AUTOARM_OWNER=
  FM_AUTOARM_OUTCOME=
  FM_AUTOARM_SESSION=
  FM_AUTOARM_RECOVERY=
  FM_AUTOARM_OWNER_SESSION_ID=
  FM_AUTOARM_CLAUDE_SESSION=
  FM_AUTOARM_OWNER_LOCK_IDENTITY=
  FM_AUTOARM_IDENTITY=
  FM_AUTOARM_GEN=$(_fm_autoarm_epoch_field "$epoch" epoch) || return 1
  FM_AUTOARM_OWNER=$(_fm_autoarm_epoch_field "$epoch" owner_pid) || return 1
  FM_AUTOARM_OUTCOME=$(_fm_autoarm_epoch_field "$epoch" outcome) || return 1
  FM_AUTOARM_SESSION=$(_fm_autoarm_epoch_field "$epoch" session_pid 2>/dev/null || true)
  FM_AUTOARM_RECOVERY=$(_fm_autoarm_epoch_field "$epoch" recovery_generation 2>/dev/null || true)
  FM_AUTOARM_OWNER_SESSION_ID=$(_fm_autoarm_epoch_field "$epoch" owner_session_id 2>/dev/null || true)
  FM_AUTOARM_CLAUDE_SESSION=$(_fm_autoarm_epoch_field "$epoch" claude_session 2>/dev/null || true)
  case "$FM_AUTOARM_GEN" in
    ''|*[!0-9]*) return 1 ;;
  esac
  FM_AUTOARM_IDENTITY=$(sed -n '2p' "$epoch" 2>/dev/null || true)
  FM_AUTOARM_OWNER_LOCK_IDENTITY=$(sed -n '3p' "$epoch" 2>/dev/null || true)
  return 0
}

# True when <ancestor> is <pid> itself or appears in <pid>'s parent chain,
# walking at most 16 hops up toward init.
fm_pid_descends_from() {  # <pid> <ancestor>
  local pid=$1 ancestor=$2
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    [ "$pid" = "$ancestor" ] && return 0
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    [ "$pid" -ge 1 ] || return 1
  done
  return 1
}

# True while the CURRENT ledger claim is open and healthy - the defer predicate
# both Stop participants use. The generation-claim contract above owns the full
# predicate and its reachability and stuck proofs. fm_path_age reports an
# absent beacon as ancient, which is exactly right: arming for a full grace
# window without producing a first beat is the same hang. An identityless
# entry is never open: real generation claims always record identity, a legacy
# build's entry gets its deference from its held role-carrying lock through
# the legacy shim, and anything else must not defer. A caller that names its
# Claude session (the Stop payload's session_id) also finds a claim recorded
# under another session not open.
fm_autoarm_claim_open() {  # <state-dir> [grace] [claude-session]
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-300}} session=${3:-} epoch current lock_pid lock_identity recorded
  epoch="$state/.claude-autoarm-epoch"
  case "$grace" in
    ''|*[!0-9]*|0) grace=300 ;;
  esac
  fm_autoarm_ledger_read "$state" || return 1
  [ "$FM_AUTOARM_OUTCOME" = arming ] || return 1
  if [ -n "$session" ] && [ -n "$FM_AUTOARM_CLAUDE_SESSION" ] \
    && [ "$session" != "$FM_AUTOARM_CLAUDE_SESSION" ]; then
    return 1
  fi
  fm_pid_alive "$FM_AUTOARM_OWNER" || return 1
  [ -n "$FM_AUTOARM_IDENTITY" ] || return 1
  current=$(fm_pid_identity "$FM_AUTOARM_OWNER" 2>/dev/null) || return 1
  [ -n "$current" ] || return 1
  [ "$current" = "$FM_AUTOARM_IDENTITY" ] || return 1
  lock_pid=$(sed -n '1p' "$state/.lock" 2>/dev/null || true)
  _fm_wake_require_session_lock
  fm_session_pid_valid "$lock_pid" || return 1
  if ! fm_pid_descends_from "$FM_AUTOARM_OWNER" "$lock_pid"; then
    [ -n "$FM_AUTOARM_OWNER_SESSION_ID" ] || return 1
    [ -n "$FM_AUTOARM_OWNER_LOCK_IDENTITY" ] || return 1
    lock_identity=$(fm_session_pid_identity "$lock_pid" 2>/dev/null) || return 1
    [ "$lock_identity" = "$FM_AUTOARM_OWNER_LOCK_IDENTITY" ] || return 1
    recorded=$(fm_session_lock_recorded_session_id "$state" 2>/dev/null || true)
    [ -n "$recorded" ] && [ "$recorded" = "$FM_AUTOARM_OWNER_SESSION_ID" ] || return 1
  fi
  if [ "$(fm_path_age "$epoch")" -ge "$grace" ] \
    && [ "$(fm_path_age "$state/.last-watcher-beat")" -ge "$grace" ]; then
    return 1
  fi
  return 0
}

# True when a stale mid-turn beacon is explained by a healthy Claude Stop
# auto-arm generation, so the pull guard must not cry supervision-off.
# The watcher runs only between turns; turn-end re-arms.
#
# Healthy means outcome=rewake with no exhausted-failure marker, bound to the
# current session-lock pid and current watcher recovery generation. The rewake
# ledger must also be at least as new as the last watcher beacon: a later beacon
# proves another between-turns watcher cycle has begun, so the rewake belongs to
# an earlier handling turn.
#
# A missing generation, a failed or exhausted episode, an open arming claim, a
# changed or dead session lock, a moved recovery generation, or an absent/later
# beacon all fail it, so a genuine lapse stays loud. Cursor autoarm homes have no
# Claude epoch ledger and fail this, keeping their existing fresh-beacon-only
# pull-guard contract. The rewake and beacon may both be older than grace: a
# legitimate handling turn can outrun grace, which is the false alarm this
# exists to stop.
fm_autoarm_midturn_healthy() {  # <state-dir> [grace]
  local state=$1 lock_pid recovery epoch_mtime beacon_mtime
  [ -e "$state/.claude-autoarm-failure-notified" ] && return 1
  [ -e "$state/.claude-autoarm-failure-alarmed" ] && return 1
  fm_autoarm_ledger_read "$state" || return 1
  [ "$FM_AUTOARM_OUTCOME" = rewake ] || return 1
  lock_pid=$(sed -n '1p' "$state/.lock" 2>/dev/null || true)
  [ -n "$FM_AUTOARM_SESSION" ] && [ "$FM_AUTOARM_SESSION" = "$lock_pid" ] || return 1
  _fm_wake_require_session_lock
  fm_session_pid_alive "$lock_pid" || return 1
  fm_recovery_marker_read "$state/.watcher-down" || return 1
  recovery=${FM_RECOVERY_MARKER_TOKEN##*:}
  [ -n "$FM_AUTOARM_RECOVERY" ] && [ "$FM_AUTOARM_RECOVERY" = "$recovery" ] || return 1
  epoch_mtime=$(fm_path_mtime "$state/.claude-autoarm-epoch") || return 1
  beacon_mtime=$(fm_path_mtime "$state/.last-watcher-beat") || return 1
  [ "$epoch_mtime" -ge "$beacon_mtime" ]
}

# Match an interrupted episode to the current lock's process identity AND
# recorded session id. A changed anchor is still the same session only when
# the existing trusted-session ownership proof verifies that recorded id.
fm_autoarm_session_matches() {  # <state-dir> <identity> [recorded-session-id]
  local state=$1 identity=$2 session_id=${3:-} lock_pid current recorded
  [ -n "$identity" ] || return 1
  _fm_wake_require_session_lock
  lock_pid=$(sed -n '1p' "$state/.lock" 2>/dev/null || true)
  current=$(fm_session_pid_identity "$lock_pid" 2>/dev/null) || return 1
  [ -n "$current" ] || return 1
  recorded=$(fm_session_lock_recorded_session_id "$state" 2>/dev/null || true)
  [ "$session_id" = "$recorded" ] || return 1
  [ "$identity" = "$current" ] && return 0
  [ -n "$session_id" ] && fm_session_lock_same_session "$state"
}

# Atomically publish this process as the owner of generation N+1, under one
# short micro-mutex hold, recording the claimant's Claude session when it names
# one (an id outside [A-Za-z0-9._-] is recorded as none). Returns 0 with
# FM_AUTOARM_MY_GEN set on success, 2 when a competing claimant won the race
# (the ledger holds a claim open to this session), and 1 when the micro-mutex
# is contended, the mandatory identity cannot be computed, or the write failed.
fm_autoarm_claim_next() {  # <state-dir> [grace] [claude-session]
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-300}} claude_session=${3:-} lock epoch pid gen identity session_id lock_pid lock_identity tmp interrupted_identity interrupted_session
  lock="$state/.claude-autoarm.lock"
  epoch="$state/.claude-autoarm-epoch"
  FM_AUTOARM_MY_GEN=
  case "$claude_session" in
    *[!A-Za-z0-9._-]*) claude_session= ;;
  esac
  # Resolve the pid into a variable FIRST: expanding ${BASHPID:-$$} inside a
  # command substitution would resolve it in that subshell, recording the
  # identity of a process that exits immediately.
  pid=${BASHPID:-$$}
  identity=$(fm_pid_identity "$pid" 2>/dev/null) || return 1
  [ -n "$identity" ] || return 1
  _fm_wake_require_session_lock
  session_id=$(fm_session_lock_trusted_session_id 2>/dev/null || true)
  case "$session_id" in
    *[![:alnum:]_.-]*) session_id= ;;
  esac
  lock_pid=$(sed -n '1p' "$state/.lock" 2>/dev/null || true)
  lock_identity=$(fm_session_pid_identity "$lock_pid" 2>/dev/null || true)
  [ -n "$lock_identity" ] || session_id=
  fm_lock_try_acquire "$lock" || return 1
  if fm_autoarm_claim_open "$state" "$grace" "$claude_session"; then
    fm_lock_release "$lock"
    return 2
  fi
  # Only interrupted hooks bind their notice to a session. A new lock holder
  # retires that episode before its first claim, so a teardown cannot consume
  # the replacement's real failure notice. Empty legacy markers stay unchanged.
  interrupted_identity=$(sed -n 's/^session_identity=//p' "$state/.claude-autoarm-failure-notified" 2>/dev/null || true)
  interrupted_session=$(sed -n 's/^session_id=//p' "$state/.claude-autoarm-failure-notified" 2>/dev/null || true)
  if [ -n "$interrupted_identity" ] && [ -n "$lock_identity" ] \
    && ! fm_autoarm_session_matches "$state" "$interrupted_identity" "$interrupted_session"; then
    if ! fm_failure_episode_reset "$state"; then
      fm_lock_release "$lock"
      return 1
    fi
  fi
  gen=$(_fm_autoarm_epoch_field "$epoch" epoch 2>/dev/null || true)
  case "$gen" in
    ''|*[!0-9]*) gen=0 ;;
  esac
  gen=$((gen + 1))
  tmp="$epoch.tmp.$pid"
  if ! {
      printf 'epoch=%s owner_pid=%s outcome=arming updated_at=%s' \
        "$gen" "$pid" "$(date +%s)"
      [ -z "$session_id" ] || printf ' owner_session_id=%s' "$session_id"
      [ -z "$claude_session" ] || printf ' claude_session=%s' "$claude_session"
      printf '\n%s\n' "$identity"
      [ -z "$session_id" ] || printf '%s\n' "$lock_identity"
    } > "$tmp" 2>/dev/null || ! mv -f "$tmp" "$epoch" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    fm_lock_release "$lock"
    return 1
  fi
  fm_lock_release "$lock"
  # shellcheck disable=SC2034 # Read by callers after the claim succeeds.
  FM_AUTOARM_MY_GEN=$gen
  return 0
}

# Write a new outcome for a generation this process still owns, re-verified
# under the micro-mutex so a superseded owner can never clobber a newer claim.
# With a fourth argument, create that marker after the ledger rename in the same
# owned critical section (the once-per-episode failure notice). A marker failure
# refuses the commit even though its terminal ledger entry remains; marker-first
# ordering could permanently suppress a notice whose ledger write never won.
# The optional interrupted-session identity and recorded id are checked under
# the hold and written into the marker, allowing claim_next to retire it when
# another session takes the lock without resetting a verified same-session move.
# Returns 0 committed, 2 refused (superseded or required-marker failure), and 1
# unable (bounded contention or ledger-write failure).
fm_autoarm_write_owned() {  # <state-dir> <gen> <outcome> [marker-file] [session-pid] [recovery-generation] [interrupted-session-identity] [interrupted-session-id]
  local state=$1 gen=$2 outcome=$3 marker=${4:-} session=${5:-} recovery=${6:-} marker_identity=${7:-} marker_session=${8:-} lock i rc
  lock="$state/.claude-autoarm.lock"
  i=0
  while ! fm_lock_try_acquire "$lock"; do
    [ "$i" -lt 20 ] || return 1
    sleep 0.02
    i=$((i + 1))
  done
  _fm_autoarm_write_owned_locked "$state" "$gen" "$outcome" "$marker" "$session" "$recovery" "$marker_identity" "$marker_session"
  rc=$?
  fm_lock_release "$lock"
  return "$rc"
}

# The held-lock core of fm_autoarm_write_owned: the caller owns the owner lock
# (<state>/.claude-autoarm.lock) for this process, so the generation check,
# ledger write and marker create share one owned critical section with
# whatever the caller already serialized. Returns 0 on commit, 1 on a failed
# write, 2 on refusal (superseded generation or failed required marker).
_fm_autoarm_write_owned_locked() {  # <state-dir> <gen> <outcome> [marker-file] [session-pid] [recovery-generation] [interrupted-session-identity] [interrupted-session-id]
  local state=$1 gen=$2 outcome=$3 marker=${4:-} session=${5:-} recovery=${6:-} marker_identity=${7:-} marker_session=${8:-} epoch pid identity tmp marker_content
  epoch="$state/.claude-autoarm-epoch"
  pid=${BASHPID:-$$}
  if ! fm_autoarm_ledger_read "$state" \
    || [ "$FM_AUTOARM_GEN" != "$gen" ] || [ "$FM_AUTOARM_OWNER" != "$pid" ]; then
    return 2
  fi
  identity=$FM_AUTOARM_IDENTITY
  if [ -n "$marker_identity" ] && ! fm_autoarm_session_matches "$state" "$marker_identity" "$marker_session"; then
    return 2
  fi
  tmp="$epoch.tmp.$pid"
  if ! {
      printf 'epoch=%s owner_pid=%s outcome=%s updated_at=%s' \
        "$gen" "$pid" "$outcome" "$(date +%s)"
      [ -z "$session" ] || printf ' session_pid=%s' "$session"
      [ -z "$recovery" ] || printf ' recovery_generation=%s' "$recovery"
      [ -z "$FM_AUTOARM_CLAUDE_SESSION" ] || printf ' claude_session=%s' "$FM_AUTOARM_CLAUDE_SESSION"
      printf '\n'
      [ -z "$identity" ] || printf '%s\n' "$identity"
    } > "$tmp" 2>/dev/null || ! mv -f "$tmp" "$epoch" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    return 1
  fi
  marker_content=
  [ -z "$marker_identity" ] || printf -v marker_content 'session_identity=%s\nsession_id=%s\n' "$marker_identity" "$marker_session"
  [ -z "$marker" ] || printf '%s' "$marker_content" > "$marker" 2>/dev/null || return 2
  return 0
}

# Lockless pre-side-effect ownership check: true while the ledger still names
# <gen> owned by this process. A superseded owner must go silent instead of
# arming, mutating shared state, or emitting.
fm_autoarm_still_owner() {  # <state-dir> <gen>
  local state=$1 gen=$2 pid
  pid=${BASHPID:-$$}
  fm_autoarm_ledger_read "$state" || return 1
  [ "$FM_AUTOARM_GEN" = "$gen" ] && [ "$FM_AUTOARM_OWNER" = "$pid" ]
}

fm_autoarm_reset_owned() {  # <state-dir> <gen>
  local state=$1 gen=$2 lock pid
  lock="$state/.claude-autoarm.lock"
  pid=${BASHPID:-$$}
  fm_lock_try_acquire "$lock" || return 2
  if ! fm_autoarm_ledger_read "$state" \
    || [ "$FM_AUTOARM_GEN" != "$gen" ] || [ "$FM_AUTOARM_OWNER" != "$pid" ]; then
    fm_lock_release "$lock"
    return 2
  fi
  if ! fm_failure_episode_reset "$state"; then
    fm_lock_release "$lock"
    return 1
  fi
  fm_lock_release "$lock"
  return 0
}

# Move the current entry's session_pid from <old-pid> to <new-pid> when
# bin/fm-lock.sh re-anchors a live lock line 1 within the same session, so a
# rewake stays bound to the session-lock owner fm_autoarm_midturn_healthy
# reads. Every other field, the identity line, and the ledger mtime are kept,
# so neither the rewake-versus-beacon order nor the stuck proof's age moves.
# The caller holds state/.claude-autoarm.lock. Returns 0 when the entry records
# another session_pid or none, and 1 when the rewrite failed.
fm_autoarm_rekey_session() {  # <state-dir> <old-pid> <new-pid>
  local state=$1 old=$2 new=$3 epoch tok line='' tmp
  local -a toks=()
  epoch="$state/.claude-autoarm-epoch"
  [ "$(_fm_autoarm_epoch_field "$epoch" session_pid 2>/dev/null)" = "$old" ] || return 0
  IFS=' ' read -r -a toks 2>/dev/null < "$epoch" || return 1
  for tok in ${toks[@]+"${toks[@]}"}; do
    [ "$tok" != "session_pid=$old" ] || tok="session_pid=$new"
    line="${line:+$line }$tok"
  done
  tmp="$epoch.tmp.${BASHPID:-$$}"
  if { printf '%s\n' "$line" && sed '1d' "$epoch"; } > "$tmp" 2>/dev/null \
    && touch -r "$epoch" "$tmp" 2>/dev/null \
    && mv -f "$tmp" "$epoch" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

# LEGACY shim (see the contract comment above): the abandonment proof for a
# lock-holding claim from a pre-generation build, recognizable by the role
# file only such claims and the guard's short terminal-check hold publish.
# A live legacy owner defers per this proof; a finished, identity-mismatched,
# or stuck one is abandoned:
#
#   1. the owner lock exists and carries the auto-arm role,
#   2. its recorded pid is numeric,
#   3. a recorded pid-identity that no longer matches the live pid is
#      abandonment on its own (pid reuse after a group kill), and otherwise
#   4. the ledger's owner_pid is exactly that pid and its outcome is present
#      and either is not "arming", or is "arming" while both the ledger entry
#      and the watcher beacon are older than the guard grace (the same stuck
#      proof as fm_autoarm_claim_open).
fm_autoarm_claim_abandoned() {  # <state-dir> [grace]
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-300}} epoch lock role pid owner outcome recorded current
  lock="$state/.claude-autoarm.lock"
  epoch="$state/.claude-autoarm-epoch"
  case "$grace" in
    ''|*[!0-9]*|0) grace=300 ;;
  esac
  [ -e "$lock" ] || [ -L "$lock" ] || return 1
  role=$(fm_lock_role "$lock")
  [ "$role" = autoarm ] || return 1
  fm_file_to pid "$lock/pid" || true
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  fm_file_to recorded "$lock/pid-identity" || true
  if [ -n "$recorded" ] && current=$(fm_pid_identity "$pid" 2>/dev/null) \
    && [ -n "$current" ] && [ "$current" != "$recorded" ]; then
    return 0
  fi
  owner=$(_fm_autoarm_epoch_field "$epoch" owner_pid) || return 1
  [ "$owner" = "$pid" ] || return 1
  outcome=$(_fm_autoarm_epoch_field "$epoch" outcome) || return 1
  case "$outcome" in
    '') return 1 ;;
    arming)
      [ "$(fm_path_age "$epoch")" -ge "$grace" ] || return 1
      [ "$(fm_path_age "$state/.last-watcher-beat")" -ge "$grace" ] || return 1
      return 0
      ;;
  esac
  return 0
}

# Remove a proven-abandoned legacy claim so the next claimant can arm. The
# proof is re-verified while holding the lock's steal mutex, the same
# serialization fm_lock_try_acquire uses for stale-owner reclaim: while it is
# held no other process can publish the primary lock, so the window between
# proving abandonment and removing the lock cannot swallow a genuine new
# claim.
#
# Old-build code cannot re-check generations, so a LIVE proven-abandoned
# legacy owner whose recorded identity is verified to match its pid is retired
# with TERM before the lock is removed: once the TERM is successfully queued
# the process can never resume normal execution (delivery precedes any further
# user code when it continues), so a short bounded wait for observed exit is a
# courtesy, not a requirement. A pid is never signalled without a verified
# matching identity; when the kill itself fails or the identity stops matching
# mid-procedure (pid reuse), the reclaim refuses. Missing identity evidence
# never blocks the reclaim of a proven-abandoned claim - it only disables the
# TERM and the ledger graft below, keeping the documented bounded
# upgrade-window residual instead of the deadlock.
fm_autoarm_release_abandoned() {  # <state-dir> [grace]
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-300}} lock steal epoch lock_pid recorded current owner line1 tmp i
  lock="$state/.claude-autoarm.lock"
  steal="$lock.steal"
  epoch="$state/.claude-autoarm-epoch"
  fm_autoarm_claim_abandoned "$state" "$grace" || return 1
  fm_lock_try_acquire_steal_mutex "$steal" || return 1
  if ! fm_autoarm_claim_abandoned "$state" "$grace"; then
    fm_lock_release "$steal"
    return 1
  fi
  fm_file_to lock_pid "$lock/pid" || true
  fm_file_to recorded "$lock/pid-identity" || true
  if [ -n "$recorded" ] && fm_pid_alive "$lock_pid" \
    && current=$(fm_pid_identity "$lock_pid" 2>/dev/null) \
    && [ -n "$current" ] && [ "$current" = "$recorded" ]; then
    # A live pid still answering to the recorded identity IS the genuine
    # legacy owner (proven stuck or blocked after a terminal write): retire it
    # before removing its lock, because old-build code cannot re-check
    # generations. A pid the recorded identity does NOT verify - reused,
    # unverifiable, or never recorded - is NEVER signalled; those shapes are
    # reclaimed as-is, which is safe exactly because the recorded owner is
    # gone or was never provably this process.
    if ! kill -TERM "$lock_pid" 2>/dev/null; then
      fm_lock_release "$steal"
      return 1
    fi
    i=0
    while [ "$i" -lt 20 ] && fm_pid_alive "$lock_pid"; do
      sleep 0.05
      i=$((i + 1))
    done
  fi
  # Preserve the legacy lock's identity evidence in the ledger before the lock
  # disappears, keeping the ledger's original mtime so the stuck proof's age
  # window is not silently reopened. Best effort.
  if [ -n "$recorded" ] && [ -n "$lock_pid" ] \
    && owner=$(_fm_autoarm_epoch_field "$epoch" owner_pid 2>/dev/null) \
    && [ "$owner" = "$lock_pid" ] \
    && [ -z "$(sed -n '2p' "$epoch" 2>/dev/null)" ]; then
    line1=$(sed -n '1p' "$epoch" 2>/dev/null || true)
    tmp="$epoch.tmp.${BASHPID:-$$}"
    if [ -n "$line1" ] \
      && printf '%s\n%s\n' "$line1" "$recorded" > "$tmp" 2>/dev/null \
      && touch -r "$epoch" "$tmp" 2>/dev/null \
      && mv -f "$tmp" "$epoch" 2>/dev/null; then
      :
    fi
    rm -f "$tmp" 2>/dev/null || true
  fi
  fm_lock_remove_path "$lock" || true
  fm_lock_release "$steal"
  [ -e "$lock" ] || [ -L "$lock" ] || return 0
  return 1
}

fm_wake_clean_field() {
  LC_ALL=C tr '\t\r\n' '   '
}

fm_wake_append() {
  local status=0
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK"
  fm_wake_append_locked "$@" || status=$?
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$status"
}

# fm_wake_append_guarded <predicate> <kind> <key> <payload> [predicate args...]
# Reject obsolete observations after publication lock waits. A rejection returns
# 3 before publishing recovery evidence or committing a queue sequence or row.
fm_wake_append_guarded() {
  local guard=$1 kind=$2 key=$3 payload=$4 status=0
  shift 4
  declare -F "$guard" >/dev/null || return 2
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK"
  fm_wake_append_locked "$kind" "$key" "$payload" "$guard" "$@" || status=$?
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$status"
}

# fm_wake_append_locked <kind> <key> <payload> [predicate [predicate args...]]
# Locked core of fm_wake_append: appends the wake row under an already-held
# FM_WAKE_QUEUE_LOCK. Callers that must commit another durable record atomically
# with the append (holding this lock excludes the drain's acknowledgement, which
# deletes consumed rows under the same lock) acquire the lock once, run this and
# their own write, then release.
fm_wake_append_locked() {
  local kind=$1 key=$2 payload=$3 clean_key clean_payload epoch seq seq_file status
  local recovery_marker guard=${4:-}
  shift 3
  [ -z "$guard" ] || shift
  case "$kind" in
    signal|stale|check|heartbeat) ;;
    *) printf 'fm_wake_append: invalid wake kind: %s\n' "$kind" >&2; return 2 ;;
  esac

  clean_key=$(printf '%s' "$key" | fm_wake_clean_field)
  clean_payload=$(printf '%s' "$payload" | fm_wake_clean_field)
  epoch=$(date +%s)
  seq_file="$STATE/.wake-queue.seq"
  recovery_marker="$STATE/.watcher-down"
  status=0

  _fm_recovery_marker_publish "$recovery_marker" downtime "" append "$guard" "$@" || status=$?
  if [ "$status" -eq 0 ]; then
    seq=$(cat "$seq_file" 2>/dev/null || echo 0)
    case "$seq" in
      ''|*[!0-9]*) seq=0 ;;
    esac
    # A lost or unreadable counter must not reuse a queued row's sequence: an
    # outstanding sequence-bound acknowledgement would consume the new row.
    # Compare and print the decimal text, never an awk number: awk floats lose
    # exactness and may format large values in scientific notation.
    seq=$(awk -F '\t' -v n="$seq" '
      function digits(v) { sub(/^0+/, "", v); return v }
      NF >= 5 && $2 ~ /^[0-9]+$/ {
        a = digits($2); b = digits(n)
        if (length(a) > length(b) || (length(a) == length(b) && ("" a) > ("" b))) n = $2
      }
      END { print n }
    ' "$FM_WAKE_QUEUE" 2>/dev/null || printf '%s\n' "$seq")
    seq=$((10#$seq + 1))
    printf '%s\n' "$seq" > "$seq_file" || status=$?
  fi
  if [ "$status" -eq 0 ]; then
    printf '%s\t%s\t%s\t%s\t%s\n' "$epoch" "$seq" "$kind" "$clean_key" "$clean_payload" >> "$FM_WAKE_QUEUE" || status=$?
  fi
  if [ "$status" -ne 0 ]; then
    _fm_wake_append_recovery_restore_locked || true
  else
    FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=
    FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=
    _fm_wake_ring_doorbell
  fi
  return "$status"
}

# fm_wake_queued_keys <kind>
# Print the distinct keys currently queued for <kind>, oldest first. Read under
# the append lock so a concurrent append is never observed half-written. The
# durable queue stays the authority: a key appears here exactly while a record
# for it is queued and unacknowledged, and disappears only after post-handling
# acknowledgement consumes it.
fm_wake_queued_keys() {
  local kind=$1
  case "$kind" in
    signal|stale|check|heartbeat) ;;
    *) printf 'fm_wake_queued_keys: invalid wake kind: %s\n' "$kind" >&2; return 2 ;;
  esac
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK"
  fm_wake_queued_keys_locked "$kind"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
}

fm_wake_queued_keys_locked() {
  local kind=$1
  awk -F '\t' -v kind="$kind" 'NF >= 5 && $3 == kind && !seen[$4]++ { print $4 }' \
    "$FM_WAKE_QUEUE" 2>/dev/null || true
}

# fm_wake_queued_carries_locked: 0 iff an unacknowledged queued row of <kind>
# for exactly <key> carries <needle> in its payload. The payload-shaped twin of
# fm_wake_queued_keys_locked, for a publisher that must write one wake of a
# given shape at most once: the durable queue stays the authority, so a row
# matches only while the supervisor has not consumed it, and no separate
# duplicate ledger can drift from what was actually published.
# <kind> <key> <needle>
fm_wake_queued_carries_locked() {
  local kind=$1 key=$2 needle=$3
  [ -n "$needle" ] || return 1
  awk -F '\t' -v kind="$kind" -v key="$key" -v needle="$needle" \
    'NF >= 5 && $3 == kind && $4 == key && index($5, needle) { found = 1; exit }
     END { exit !found }' "$FM_WAKE_QUEUE" 2>/dev/null
}

fm_wake_secondmate_progress_marker_write() { # <task> <observed-at> <oldest-row-key>
  local task=$1 observed_at=$2 oldest_row_key=$3 marker tmp
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$observed_at" in ''|*[!0-9]*) return 1 ;; esac
  case "$oldest_row_key" in ''|*[!0-9-]*) return 1 ;; esac
  marker="$STATE/.secondmate-wake-progress-$task"
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  fi
  tmp=$(mktemp "$STATE/.secondmate-wake-progress.XXXXXX") || return 1
  if ! printf '%s\t%s\n' "$observed_at" "$oldest_row_key" > "$tmp" || ! chmod 0600 "$tmp" \
    || ! _fm_atomic_replace "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
}

fm_wake_secondmate_ring_marker_write() { # <task> <row-key>
  local task=$1 row_key=$2 marker tmp
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$row_key" in ''|*[!0-9-]*) return 1 ;; esac
  marker="$STATE/.secondmate-wake-ring-$task"
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  fi
  tmp=$(mktemp "$STATE/.secondmate-wake-ring.XXXXXX") || return 1
  if ! printf '%s\n' "$row_key" > "$tmp" || ! chmod 0600 "$tmp" \
    || ! _fm_atomic_replace "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
}

fm_wake_secondmate_stall_marker_write() { # <task> <row-key>
  local task=$1 row_key=$2 marker tmp
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$row_key" in ''|*[!0-9-]*) return 1 ;; esac
  marker="$STATE/.secondmate-wake-stall-$task"
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  fi
  tmp=$(mktemp "$STATE/.secondmate-wake-stall.XXXXXX") || return 1
  if ! printf '%s\n' "$row_key" > "$tmp" || ! chmod 0600 "$tmp" \
    || ! _fm_atomic_replace "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
}

fm_wake_secondmate_stall_receipt_write() { # <task> <row-key>
  local task=$1 row_key=$2 root task_dir receipt tmp
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$row_key" in ''|*[!0-9-]*) return 1 ;; esac
  root="$STATE/.secondmate-wake-stall-receipts"
  task_dir="$root/$task"
  if [ -e "$root" ] || [ -L "$root" ]; then
    [ -d "$root" ] && [ ! -L "$root" ] || return 1
  else
    mkdir "$root" || return 1
    chmod 0700 "$root" || return 1
  fi
  if [ -e "$task_dir" ] || [ -L "$task_dir" ]; then
    [ -d "$task_dir" ] && [ ! -L "$task_dir" ] || return 1
  else
    mkdir "$task_dir" || return 1
    chmod 0700 "$task_dir" || return 1
  fi
  receipt="$task_dir/$row_key"
  [ "$(cat "$receipt" 2>/dev/null || true)" != "$row_key" ] || return 0
  tmp=$(mktemp "$task_dir/.receipt.XXXXXX") || return 1
  if ! printf '%s\n' "$row_key" > "$tmp" || ! chmod 0600 "$tmp" \
    || ! _fm_atomic_replace "$tmp" "$receipt"; then
    rm -f -- "$tmp"
    return 1
  fi
}

fm_wake_commit_secondmate_stall_receipts_through() { # <cutoff> [<rows-file>]
  local cutoff=$1 rows=${2:-} key seq rest epoch task row_key
  while IFS= read -r key; do
    seq=${key##*-}
    rest=${key%-*}
    epoch=${rest##*-}
    task=${rest#secondmate-wake-loop-}
    task=${task%-"$epoch"}
    case "$seq" in ''|*[!0-9]*) return 1 ;; esac
    case "$epoch" in ''|*[!0-9]*) return 1 ;; esac
    case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
    row_key="$epoch-$seq"
    fm_wake_secondmate_stall_receipt_write "$task" "$row_key" || return 1
  done < <(awk -F '\t' -v cutoff="$cutoff" -v rows="$rows" '
    BEGIN { if (rows != "") while ((getline line < rows) > 0) owned[line]=1 }
    NF >= 5 && $2 ~ /^[0-9]+$/ && $2 <= cutoff \
      && (rows == "" || ($2 in owned)) && $3 == "check" \
      && $4 ~ /^secondmate-wake-loop-[A-Za-z0-9._-]+-[0-9]+-[0-9]+$/ { print $4 }
  ' "$FM_WAKE_QUEUE" 2>/dev/null)
}

fm_wake_restore_queue() {
  local drained=$1 restore
  restore="$STATE/.wake-queue.restore.$(fm_current_pid)"
  if [ -e "$FM_WAKE_QUEUE" ]; then
    cat "$drained" "$FM_WAKE_QUEUE" > "$restore" && mv "$restore" "$FM_WAKE_QUEUE"
  else
    mv "$drained" "$FM_WAKE_QUEUE"
  fi
}

# fm_wake_queue_prune_task <state> <task-id> [target]
# Prune pending durable wakes for <task-id> and its recorded <target> from
# the wake queue. Removes stale wakes for <target>, signal wakes for the task's
# status or turn-ended files, and task-specific check wakes.
# A row the supervision branch's grant ($state/.branch-eligible-rows) still
# holds is kept: the branch may be cleaning up this task as part of handling
# that very alert, and the alert must stay queued until its report is saved
# and the branch acknowledges it (docs/watcher-continuity.md "Per-actor
# acknowledgement"). A grant left by a dead owner is reclaimed by main's next
# drain, which then presents and consumes the kept row as usual.
# Every row the keep check (fm_wake_report_keep_rows_locked) prints is kept
# too, so a released alert whose report is uncertain stays queued for main's
# drain to show as an UNCERTAIN REPORT; when the keep check cannot read the
# queue, the report index or the outcome store, nothing is removed and this
# returns non-zero.
fm_wake_queue_prune_task() {  # <state> <task-id> [target]
  local state=$1 task=$2 target=${3:-}
  local queue="$state/.wake-queue" lock="$state/.wake-queue.lock" tmp kept
  [ -f "$queue" ] || return 0
  [ -s "$queue" ] || return 0
  fm_lock_acquire_wait "$lock" || return 1
  if ! kept=$(fm_wake_report_keep_rows_locked "$state/.wake-report-index" "$state/branch-outcomes.jsonl" "$queue"); then
    echo "wake queue: task $task's queued alerts were not cleaned up: the report index or outcome store could not be read, so whether a report for them was saved is unknown" >&2
    fm_lock_release "$lock"
    return 1
  fi
  tmp=$(mktemp "$state/.wake-queue.prune.XXXXXX") || { fm_lock_release "$lock"; return 1; }
  chmod 0600 "$tmp" 2>/dev/null || true
  FM_REPORT_KEEP=$kept awk -F '\t' -v task="$task" -v target="$target" -v state="$state" -v granted_rows="$state/.branch-eligible-rows" '
    BEGIN {
      while ((getline line < granted_rows) > 0) if (line ~ /^[0-9]+$/) granted[line] = 1
      n = split(ENVIRON["FM_REPORT_KEEP"], kl, "\n"); for (i = 1; i <= n; i++) if (kl[i] != "") keep[kl[i]] = 1
    }
    ($0 in keep) { print; next }
    NF >= 5 && ($2 in granted) { print; next }
    NF >= 5 {
      if ($3 == "stale" && target != "" && $4 == target) next
      if ($3 == "signal" && ($4 == task || $4 == task ".status" || $4 == task ".turn-ended" || $4 == state "/" task ".status" || $4 == state "/" task ".turn-ended")) next
      if ($3 == "check" && ($4 == state "/" task ".check.sh" || (index($4, "parked-gate-" task "-") == 1 && index($5, "task=" task " run=") > 0))) next
    }
    { print }
  ' "$queue" > "$tmp" || { rm -f "$tmp"; fm_lock_release "$lock"; return 1; }
  if ! _fm_atomic_replace "$tmp" "$queue"; then
    rm -f "$tmp"
    fm_lock_release "$lock"
    return 1
  fi
  fm_lock_release "$lock"
}

fm_wake_print_deduped() {
  local file=$1
  awk -F '\t' '
    NF >= 5 {
      dedupe = $3 SUBSEP $4
      if ($3 == "heartbeat") {
        dedupe = "heartbeat"
      }
      # A check payload is the event itself, not a newer view of one state,
      # and the acknowledgement consumes every row it hides: collapse only
      # identical check rows.
      if ($3 == "check") {
        dedupe = dedupe SUBSEP $5
      }
      if (!(dedupe in seen)) {
        order[++count] = dedupe
        seen[dedupe] = 1
      }
      line[dedupe] = $0
    }
    END {
      for (i = 1; i <= count; i++) {
        print line[order[i]]
      }
    }
  ' "$file"
}

# --- branch grant evidence and per-actor pending rows ------------------------
#
# docs/watcher-continuity.md "Per-actor acknowledgement" owns the contract these
# helpers read; this is its single implementation, shared by the drain (which
# repairs and consumes a grant under the queue lock), the grant publisher, and
# the guard (which only counts, and never takes the lock).

# 0 when <rows-file> is a non-empty list of distinct sequence numbers.
fm_wake_grant_rows_valid() {  # <rows-file>
  [ -s "$1" ] && awk 'BEGIN { ok=1 } !/^[0-9]+$/ || seen[$0]++ { ok=0 } END { exit !ok }' "$1"
}

# Report-before-acknowledgement (docs/watcher-continuity.md "Per-actor
# acknowledgement"). bin/fm-wake-grant.sh is the one writer of the grant's
# row-task record ($STATE/.branch-eligible-row-tasks) and of the append-only
# report index ($STATE/.wake-report-index), and its header owns both formats;
# these are the shared readers. Which report answers which alert is decided
# only by the report's own id, never by summary, store position or time.
FM_WAKE_REPORT_INDEX_VERSION=fm-wake-report-v1

# The checksum naming one whole queue row (epoch, sequence, kind, key and
# payload, the line without its newline), so a different alert that reuses a
# sequence never matches: "<crc>-<length>" from cksum.
fm_wake_report_row_sum() {  # <queue-line>
  printf '%s' "$1" | cksum | awk '{ print $1 "-" $2 }'
}

# 0 when <id> is a well-formed report id: 32 lowercase hex characters.
fm_wake_report_id_valid() {  # <id>
  case "$1" in ''|*[!0-9a-f]*) return 1 ;; esac
  [ "${#1}" -eq 32 ]
}

# Print "<seq><TAB><row checksum>" for every queued row whose sequence is in
# <seq-list> (space or newline separated), or for every queued row when the
# list is "*". Callers hold the queue lock. Non-zero when the queue exists and
# cannot be read.
fm_wake_report_row_sums_locked() {  # <seq-list|*>
  local lines line seq sum
  if [ -e "$FM_WAKE_QUEUE" ] || [ -L "$FM_WAKE_QUEUE" ]; then
    [ -f "$FM_WAKE_QUEUE" ] && [ -r "$FM_WAKE_QUEUE" ] || return 1
  else
    return 0
  fi
  lines=$(FM_REPORT_WANT=$1 awk -F '\t' '
    BEGIN { want = ENVIRON["FM_REPORT_WANT"]; all = (want == "*"); n = split(want, w, /[ \n]+/); for (i = 1; i <= n; i++) if (w[i] != "") s[w[i]] = 1 }
    NF >= 5 && $2 ~ /^[0-9]+$/ && (all || ($2 in s)) { print }
  ' "$FM_WAKE_QUEUE") || return 1
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    seq=$(printf '%s' "$line" | cut -f2)
    sum=$(fm_wake_report_row_sum "$line") || return 1
    printf '%s\t%s\n' "$seq" "$sum"
  done <<< "$lines"
}

# The saved outcome a report made, found by its id alone: prints
# "<seq><TAB><task>" for the store row whose wake ends in the exact tag
# "[report=<id>]" (bin/fm-branch-outcome.sh append --report). The tag is the
# last text of the row's wake, which the store writes immediately before its
# verdict, and a quote inside any field is escaped, so no summary or wake text
# can imitate it. An unterminated last line (an append still being written)
# is ignored. Prints nothing when no row carries the tag; non-zero when the
# store cannot be read.
fm_wake_report_outcome() {  # <store> <report-id>
  local store=$1 id=$2 row
  fm_wake_report_id_valid "$id" || return 1
  [ -e "$store" ] || return 0
  [ -f "$store" ] && [ -r "$store" ] || return 1
  row=$(
    if [ -z "$(tail -c 1 "$store" 2>/dev/null)" ]; then cat -- "$store"; else sed '$d' "$store"; fi \
      | awk -v tag="[report=$id]\",\"verdict\":\"" 'index($0, tag) && /^\{"seq":[0-9]+,/ { print; exit }'
  ) || return 1
  [ -n "$row" ] || return 0
  printf '%s\n' "$row" | jq -r '[(.seq | tostring), .task] | @tsv' 2>/dev/null
}

# The rows of a branch grant's row-task record (bin/fm-wake-grant.sh's header
# owns the format): prints "<seq><TAB><task or -><TAB><row checksum at
# publish>" per row; non-zero, printing nothing, when the record is missing,
# a symlink, unreadable or malformed.
fm_wake_branch_grant_record_rows() {  # <row-tasks-file>
  local out
  [ -f "$1" ] && [ ! -L "$1" ] && [ -r "$1" ] || return 1
  out=$(awk -F '\t' '
    NR == 1 { if (NF != 3 || $1 != "fm-branch-grant-tasks-v1" || $2 !~ /^[01]$/ || $3 !~ /^[0-9a-f]+$/ || length($3) != 32) bad = 1; next }
    NF != 3 || $1 !~ /^[0-9]+$/ || $2 == "" || $3 !~ /^[0-9]+-[0-9]+$/ || ($1 in seen) { bad = 1 }
    { seen[$1] = 1; print }
    END { if (NR == 0 || bad) exit 1 }
  ' "$1" 2>/dev/null) || return 1
  [ -z "$out" ] || printf '%s\n' "$out"
}

# 0 when <index> holds a reserve line for report id <id>.
fm_wake_report_known_locked() {  # <index> <id>
  [ -f "$1" ] || return 1
  awk -F '\t' -v version="$FM_WAKE_REPORT_INDEX_VERSION" -v id="$2" '
    $1 == version && $2 == "reserve" && $3 == id && NF == 9 { found = 1; exit }
    END { exit !found }
  ' "$1"
}

# Append one record to the report index (bin/fm-wake-grant.sh's header owns
# the format): one write of one line. Callers hold the queue lock. This and
# bin/fm-wake-grant.sh are the index's only writers, and nothing ever
# rewrites, truncates or removes it: it is append-only.
fm_wake_report_index_append_locked() {  # <index> <field>...
  local index=$1 IFS=$'\t'
  shift
  printf '%s\t%s\n' "$FM_WAKE_REPORT_INDEX_VERSION" "$*" >> "$index" || return 1
  chmod 0600 "$index" 2>/dev/null || true
}

# The one check of which queued rows a saved report answers
# (bin/fm-wake-grant.sh "The rule"); every reader that decides it - the
# branch acknowledgement, the report ids its drain prints, the drain's
# REPORTED lines, the finisher's cover lines, cover, bound and reserve's
# replay test - calls this and keeps no matching of its own. A queued row is
# answered by report R only when all of these hold now:
#   (a) the outcome store holds a row carrying R's tag
#       (fm_wake_report_outcome), at the outcome sequence R's saved line
#       names, for R's reserved task;
#   (b) R's first saved line stands in the index before any retired,
#       superseded or late line for R (it was saved while its reservation was
#       live);
#   (c) R's reserve line names this row's sequence, its whole-row checksum as
#       queued now, and a reserved task equal to the row's task now in the
#       live row-task record <row-tasks>, which also records that checksum.
# A cover line is a record of which report answered a row first, never an
# answer by itself. With no live record ("-" or empty) nothing is answered.
# <ids> ("-": any) limits the reports considered, <rows-file> ("-": any) and
# <cutoff> (empty: any) the rows. Prints "<seq><TAB><row checksum><TAB><outcome
# seq><TAB><report id>" per answered row, the first saved answering report in
# index order. Non-zero, printing nothing, when the index, the store, the
# queue or the record cannot be read or parsed: the caller then consumes,
# covers and binds nothing. Callers hold the queue lock.
fm_wake_report_answered_locked() {  # <index> <store> <row-tasks|-> [<ids|-> [<rows-file|-> [<cutoff>]]]
  local index=$1 store=$2 record=${3:--} ids=${4:--} rows=${5:--} cutoff=${6:-}
  local recrows sums candidates seq sum out_seq id task found out='' seen=' ' good=' ' bad=' '
  case "$record" in ''|-) return 0 ;; esac
  [ -e "$index" ] || [ -L "$index" ] || return 0
  [ -f "$index" ] && [ ! -L "$index" ] && [ -r "$index" ] || return 1
  if [ -e "$store" ] || [ -L "$store" ]; then
    [ -f "$store" ] && [ ! -L "$store" ] && [ -r "$store" ] || return 1
  fi
  recrows=$(fm_wake_branch_grant_record_rows "$record") || return 1
  sums=$(fm_wake_report_row_sums_locked '*') || return 1
  candidates=$(FM_REPORT_SUMS=$sums FM_REPORT_RECORD=$recrows awk -F '\t' -v v="$FM_WAKE_REPORT_INDEX_VERSION" \
    -v ids="$ids" -v rows="$rows" -v cutoff="$cutoff" '
    BEGIN {
      n = split(ENVIRON["FM_REPORT_SUMS"], sl, "\n"); for (i = 1; i <= n; i++) { split(sl[i], p, "\t"); if (p[1] != "") qsum[p[1]] = p[2] }
      n = split(ENVIRON["FM_REPORT_RECORD"], rl, "\n"); for (i = 1; i <= n; i++) { split(rl[i], p, "\t"); if (p[1] != "") { rtask[p[1]] = p[2]; rsum[p[1]] = p[3] } }
      if (rows != "-") { userows = 1; while ((getline line < rows) > 0) if (line ~ /^[0-9]+$/) granted[line] = 1 }
      if (ids != "-") { useids = 1; n = split(ids, il, /[ \n]+/); for (i = 1; i <= n; i++) if (il[i] != "") named[il[i]] = 1 }
    }
    $1 != v { next }
    $2 == "reserve" && NF == 9 && !($3 in rrows) { rrows[$3] = $9; rtaskof[$3] = $5; next }
    $2 == "saved" && NF == 4 && ($3 in rrows) && !($3 in saved) && !($3 in ended) { saved[$3] = $4; order[++c] = $3; next }
    ($2 == "retired" || $2 == "superseded") && NF == 5 { ended[$3] = 1; next }
    $2 == "late" && NF == 4 { ended[$3] = 1; next }
    END {
      for (i = 1; i <= c; i++) {
        id = order[i]
        if (useids && !(id in named)) continue
        if (rrows[id] == "-") continue
        k = split(rrows[id], r, ",")
        for (j = 1; j <= k; j++) {
          if (split(r[j], p, ":") != 3) continue
          s = p[1]
          if (!(s in qsum) || qsum[s] != p[2]) continue
          if (!(s in rtask) || rtask[s] != p[3] || rsum[s] != p[2]) continue
          if (userows && !(s in granted)) continue
          if (cutoff != "" && s + 0 > cutoff + 0) continue
          print s "\t" p[2] "\t" saved[id] "\t" id "\t" rtaskof[id]
        }
      }
    }
  ' "$index") || return 1
  while IFS=$'\t' read -r seq sum out_seq id task; do
    [ -n "$seq" ] || continue
    case "$seen" in *" $seq "*) continue ;; esac
    case "$bad" in *" $id "*) continue ;; esac
    case "$good" in
      *" $id "*) ;;
      *)
        found=$(fm_wake_report_outcome "$store" "$id") || return 1
        if [ "$found" != "$out_seq"$'\t'"$task" ]; then bad="$bad$id "; continue; fi
        good="$good$id "
        ;;
    esac
    seen="$seen$seq "
    out="$out$seq"$'\t'"$sum"$'\t'"$out_seq"$'\t'"$id"$'\n'
  done <<< "$candidates"
  [ -z "$out" ] || printf '%s' "$out"
}

# The keep check (bin/fm-wake-grant.sh "The rule"): every path that removes a
# queued row other than an acknowledgement - task cleanup
# (fm_wake_queue_prune_task), main's repair of unusable rows
# (bin/fm-wake-drain.sh retire_unconsumable_rows_locked) and mail's rollback
# of the row it just appended (bin/fm-mail.sh mail_rollback_wake_locked) -
# subtracts what this prints from what it removes. It prints each queued line
# of <queue> (default $FM_WAKE_QUEUE) that a reserve line or an acted line
# names by sequence and whole-row checksum, unless a reservation naming it is
# saved and confirmed: its first saved line stands before any retired,
# superseded or late line for it, and the store holds its tagged outcome
# (fm_wake_report_outcome) at that outcome sequence for its reserved task.
# One confirmed report answers the row whatever else reserved it; a row whose
# report is uncertain (reserved with nothing saved, saved only late, an
# action recorded with no report, or a saved line whose outcome the store no
# longer holds) is kept, and main's drain shows it as an UNCERTAIN REPORT.
# Prints nothing when there is no queue or no index. Non-zero, printing
# nothing, when the queue, the index or the store cannot be read: the caller
# then removes nothing. Callers hold the queue lock; nothing is written.
fm_wake_report_keep_rows_locked() {  # <index> <store> [<queue>]
  local index=$1 store=$2 queue=${3:-$FM_WAKE_QUEUE}
  local parsed kind key id out_seq task keys found named='' cleared=' ' candidates line seq sum keep=''
  [ -e "$queue" ] || [ -L "$queue" ] || return 0
  [ -f "$queue" ] && [ ! -L "$queue" ] && [ -r "$queue" ] || return 1
  [ -e "$index" ] || [ -L "$index" ] || return 0
  [ -f "$index" ] && [ ! -L "$index" ] && [ -r "$index" ] || return 1
  if [ -e "$store" ] || [ -L "$store" ]; then
    [ -f "$store" ] && [ ! -L "$store" ] && [ -r "$store" ] || return 1
  fi
  # "N<TAB><seq>:<sum>" for every row a reservation or an action names, and
  # "S<TAB><id><TAB><outcome seq><TAB><task><TAB><seq>:<sum>,..." for every
  # reservation saved while it was live.
  parsed=$(awk -F '\t' -v v="$FM_WAKE_REPORT_INDEX_VERSION" '
    $1 != v { next }
    $2 == "reserve" && NF == 9 && !($3 in rrows) {
      rtask[$3] = $5; rrows[$3] = ""
      k = split($9, r, ",")
      for (j = 1; j <= k; j++) {
        if (split(r[j], p, ":") != 3 || p[1] !~ /^[0-9]+$/) continue
        print "N\t" p[1] ":" p[2]
        rrows[$3] = rrows[$3] (rrows[$3] == "" ? "" : ",") p[1] ":" p[2]
      }
      next
    }
    $2 == "acted" && NF == 7 && $5 ~ /^[0-9]+:/ { print "N\t" $5; next }
    $2 == "saved" && NF == 4 && ($3 in rrows) && !($3 in saved) && !($3 in ended) { saved[$3] = $4; order[++c] = $3; next }
    ($2 == "retired" || $2 == "superseded") && NF == 5 { ended[$3] = 1; next }
    $2 == "late" && NF == 4 { ended[$3] = 1; next }
    END { for (i = 1; i <= c; i++) { id = order[i]; if (rrows[id] != "") print "S\t" id "\t" saved[id] "\t" rtask[id] "\t" rrows[id] } }
  ' "$index") || return 1
  while IFS=$'\t' read -r kind key out_seq task keys; do
    case "$kind" in
      N) named="$named$key"$'\n' ;;
      S)
        id=$key
        found=$(fm_wake_report_outcome "$store" "$id") || return 1
        [ "$found" = "$out_seq"$'\t'"$task" ] || continue
        cleared="$cleared${keys//,/ } "
        ;;
    esac
  done <<< "$parsed"
  [ -n "$named" ] || return 0
  candidates=$(FM_REPORT_NAMED=$named awk -F '\t' '
    BEGIN { n = split(ENVIRON["FM_REPORT_NAMED"], nl, "\n"); for (i = 1; i <= n; i++) { split(nl[i], p, ":"); if (p[1] != "") s[p[1]] = 1 } }
    ($2 in s) { print }
  ' "$queue") || return 1
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    seq=$(printf '%s' "$line" | cut -f2)
    sum=$(fm_wake_report_row_sum "$line") || return 1
    printf '%s' "$named" | grep -Fqx -- "$seq:$sum" || continue
    case "$cleared" in *" $seq:$sum "*) continue ;; esac
    keep="$keep$line"$'\n'
  done <<< "$candidates"
  [ -z "$keep" ] || printf '%s' "$keep"
}

# The report ids that answer (fm_wake_report_answered_locked) a queued row
# named in <rows-file>, once each, so a replayed wake's acknowledgement can
# name them. Callers hold the queue lock; non-zero when the check fails.
fm_wake_report_answering_ids_locked() {  # <index> <store> <row-tasks|-> <rows-file>
  local answered
  answered=$(fm_wake_report_answered_locked "$1" "$2" "$3" - "$4") || return 1
  [ -z "$answered" ] || printf '%s\n' "$answered" | awk -F '\t' '!seen[$4]++ { print $4 }'
}

# The whole queue lines for the "<seq><TAB><row checksum>" pairs on stdin
# (the first two fields of fm_wake_report_answered_locked's output), each
# printed only while its sequence is queued with exactly that checksum.
# Callers hold the queue lock; non-zero when the queue cannot be read.
fm_wake_report_whole_rows_locked() {
  local pairs line seq sum want
  pairs=$(cut -f1,2) || return 1
  [ -n "$pairs" ] || return 0
  if [ -e "$FM_WAKE_QUEUE" ]; then [ -f "$FM_WAKE_QUEUE" ] && [ -r "$FM_WAKE_QUEUE" ] || return 1; else return 0; fi
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    seq=$(printf '%s' "$line" | cut -f2)
    want=$(printf '%s\n' "$pairs" | awk -F '\t' -v s="$seq" '$1 == s { print $2; exit }')
    [ -n "$want" ] || continue
    sum=$(fm_wake_report_row_sum "$line") || return 1
    [ "$sum" = "$want" ] && printf '%s\n' "$line"
  done < <(FM_REPORT_WANT=$(printf '%s\n' "$pairs" | cut -f1) awk -F '\t' '
    BEGIN { n = split(ENVIRON["FM_REPORT_WANT"], w, /[ \n]+/); for (i = 1; i <= n; i++) if (w[i] != "") s[w[i]] = 1 }
    NF >= 5 && $2 ~ /^[0-9]+$/ && ($2 in s) { print }
  ' "$FM_WAKE_QUEUE")
  return 0
}

# Finish every interrupted report, by its own id and nothing else
# (bin/fm-wake-grant.sh "Replay"). First, a reservation whose grant ended
# (retired or superseded) with no saved or late line, whose tagged outcome the
# store holds for its task, gets a late line: it binds nothing. Then a
# reservation made under <live-token> with no saved line, whose tagged outcome
# the store holds for its reserved task, gets its saved line: the save
# completed while the reservation was live and its process stopped before
# recording it. Last, with a live grant, each row the shared check
# (fm_wake_report_answered_locked, against <row-tasks>) answers gets a cover
# line naming the report that answered it, once. Callers hold the queue lock;
# the store is only read. Non-zero when the store or index could not be read
# or written; whatever could be finished still is.
fm_wake_report_finish_locked() {  # <index> <store> <live-token> [<row-tasks>]
  local index=$1 store=$2 live=${3:-} record=${4:-} rc=0 id task found pending ended answered seq sum out_seq
  [ -f "$index" ] && [ ! -L "$index" ] || return 0
  ended=$(awk -F '\t' -v v="$FM_WAKE_REPORT_INDEX_VERSION" '
    $1 != v { next }
    $2 == "reserve" && NF == 9 && !($3 in task) { task[$3] = $5; order[++n] = $3 }
    ($2 == "retired" || $2 == "superseded") && NF == 5 { gone[$3] = 1 }
    ($2 == "saved" || $2 == "late") && NF == 4 { settled[$3] = 1 }
    END { for (i = 1; i <= n; i++) { id = order[i]; if ((id in gone) && !(id in settled)) print id "\t" task[id] } }
  ' "$index") || return 1
  while IFS=$'\t' read -r id task; do
    [ -n "$id" ] || continue
    found=$(fm_wake_report_outcome "$store" "$id") || { rc=1; continue; }
    [ -n "$found" ] && [ "${found#*$'\t'}" = "$task" ] || continue
    fm_wake_report_index_append_locked "$index" late "$id" "${found%%$'\t'*}" || return 1
  done <<< "$ended"
  [ -n "$live" ] || return "$rc"
  pending=$(awk -F '\t' -v v="$FM_WAKE_REPORT_INDEX_VERSION" -v live="$live" '
    $1 != v { next }
    $2 == "reserve" && NF == 9 && $4 == live && !($3 in task) { task[$3] = $5; order[++n] = $3 }
    ($2 == "saved" || $2 == "late") && NF == 4 { closed[$3] = 1 }
    ($2 == "retired" || $2 == "superseded") && NF == 5 { closed[$3] = 1 }
    END { for (i = 1; i <= n; i++) if (!(order[i] in closed)) print order[i] "\t" task[order[i]] }
  ' "$index") || return 1
  while IFS=$'\t' read -r id task; do
    [ -n "$id" ] || continue
    found=$(fm_wake_report_outcome "$store" "$id") || { rc=1; continue; }
    [ -n "$found" ] && [ "${found#*$'\t'}" = "$task" ] || continue
    fm_wake_report_index_append_locked "$index" saved "$id" "${found%%$'\t'*}" || return 1
  done <<< "$pending"
  [ -n "$record" ] || return "$rc"
  answered=$(fm_wake_report_answered_locked "$index" "$store" "$record") || return 1
  while IFS=$'\t' read -r seq sum out_seq id; do
    [ -n "$seq" ] || continue
    awk -F '\t' -v v="$FM_WAKE_REPORT_INDEX_VERSION" -v id="$id" -v want="$seq:$sum" \
      '$1 == v && $2 == "cover" && NF == 5 && $3 == id && $5 == want { f = 1; exit } END { exit !f }' "$index" && continue
    fm_wake_report_index_append_locked "$index" cover "$id" "$out_seq" "$seq:$sum" || return 1
  done <<< "$answered"
  return "$rc"
}

# End every open reservation made under <ending-token> as its grant ends
# (bin/fm-wake-grant.sh "Retiring"). Each reservation under that token with no
# saved, late, retired or superseded line first gets its saved line when the
# store already holds its tagged outcome for its task (that save landed while
# the grant was live), and otherwise a closing line: "retired <id> <reason>
# <epoch>", or "superseded <id> <new-token> <epoch>" when <kind> is
# superseded and <detail> names the grant replacing it. Nothing is rewritten.
# When the store cannot be read the closing line is still written, so the
# grant still ends and an outcome found later counts as late. Callers hold the
# queue lock and run fm_wake_report_finish_locked first. Non-zero when the
# index or store could not be read or written.
fm_wake_report_retire_locked() {  # <index> <store> <ending-token> retired|superseded <reason|new-token>
  local index=$1 store=$2 ending=$3 kind=$4 detail=$5 open id task found rc=0 now
  [ -n "$ending" ] && [ -f "$index" ] && [ ! -L "$index" ] || return 0
  case "$kind" in retired|superseded) ;; *) return 1 ;; esac
  open=$(awk -F '\t' -v v="$FM_WAKE_REPORT_INDEX_VERSION" -v t="$ending" '
    $1 != v { next }
    $2 == "reserve" && NF == 9 && $4 == t && !($3 in task) { task[$3] = $5; order[++n] = $3 }
    ($2 == "saved" || $2 == "late") && NF == 4 { closed[$3] = 1 }
    ($2 == "retired" || $2 == "superseded") && NF == 5 { closed[$3] = 1 }
    END { for (i = 1; i <= n; i++) if (!(order[i] in closed)) print order[i] "\t" task[order[i]] }
  ' "$index") || return 1
  now=$(date +%s)
  while IFS=$'\t' read -r id task; do
    [ -n "$id" ] || continue
    found=$(fm_wake_report_outcome "$store" "$id") || { rc=1; found=; }
    if [ -n "$found" ] && [ "${found#*$'\t'}" = "$task" ]; then
      fm_wake_report_index_append_locked "$index" saved "$id" "${found%%$'\t'*}" || return 1
    else
      fm_wake_report_index_append_locked "$index" "$kind" "$id" "$detail" "$now" || return 1
    fi
  done <<< "$open"
  return "$rc"
}

# What the index says about each queued row named in <rows-file>, for the
# drain's presentation, one line per row that has something to say:
#   <seq><TAB>reported<TAB><outcome seq><TAB><report id>
#       the shared check (fm_wake_report_answered_locked, against the live
#       record <row-tasks>) answers the row; with no live record ("-", main's
#       view) no row is reported;
#   <seq><TAB>acted<TAB><epoch><TAB><action>
#       not answered, and an action was recorded against the row (the latest);
#   <seq><TAB>saved<TAB><outcome seq><TAB><report id><TAB><task>
#       not answered, and a report that reserved this row (by sequence and
#       whole-row checksum) has a saved line: it is not confirmed for this
#       alert as it is now (its task, its store row or the grant changed);
#   <seq><TAB>late<TAB><outcome seq>
#       not answered, and a report that reserved it saved only after its grant
#       ended (the latest);
#   <seq><TAB>started<TAB><epoch>
#       not answered, and a report reserved it with nothing saved (the latest).
# A shared check that fails reports nothing, so every such row reads as
# uncertain. Callers hold the queue lock. A missing index says nothing.
fm_wake_report_row_states_locked() {  # <rows-file> <index> <store> <row-tasks|->
  local rows=$1 index=$2 store=$3 record=${4:--} sums answered
  [ -f "$rows" ] && [ -f "$index" ] || return 0
  sums=$(fm_wake_report_row_sums_locked "$(cat -- "$rows")") || return 1
  answered=$(fm_wake_report_answered_locked "$index" "$store" "$record" - "$rows" 2>/dev/null) || answered=
  FM_REPORT_SUMS=$sums FM_REPORT_ANSWERED=$answered awk -F '\t' -v v="$FM_WAKE_REPORT_INDEX_VERSION" '
    BEGIN {
      n = split(ENVIRON["FM_REPORT_SUMS"], sl, "\n"); for (i = 1; i <= n; i++) { split(sl[i], p, "\t"); if (p[1] != "") { seqs[++q] = p[1]; rowkey[p[1]] = p[1] ":" p[2] } }
      n = split(ENVIRON["FM_REPORT_ANSWERED"], al, "\n"); for (i = 1; i <= n; i++) { split(al[i], p, "\t"); if (p[1] != "") answer[p[1] ":" p[2]] = p[3] "\t" p[4] }
    }
    $1 != v { next }
    $2 == "reserve" && NF == 9 && !($3 in rows) {
      rows[$3] = $9; rtask[$3] = $5
      k = split($9, r, ","); for (j = 1; j <= k; j++) { split(r[j], p, ":"); started[p[1] ":" p[2]] = $8 }
    }
    $2 == "saved" && NF == 4 && ($3 in rows) && !($3 in saved) {
      saved[$3] = $4
      k = split(rows[$3], r, ","); for (j = 1; j <= k; j++) { split(r[j], p, ":"); key = p[1] ":" p[2]; if (!(key in savedrow)) savedrow[key] = $4 "\t" $3 "\t" rtask[$3] }
    }
    $2 == "late" && NF == 4 && ($3 in rows) { k = split(rows[$3], r, ","); for (j = 1; j <= k; j++) { split(r[j], p, ":"); late[p[1] ":" p[2]] = $4 } }
    $2 == "acted" && NF == 7 { acted[$5] = $6 "\t" $7 }
    END {
      for (i = 1; i <= q; i++) {
        s = seqs[i]; key = rowkey[s]
        if (key in answer) print s "\treported\t" answer[key]
        else if (key in acted) print s "\tacted\t" acted[key]
        else if (key in savedrow) print s "\tsaved\t" savedrow[key]
        else if (key in late) print s "\tlate\t" late[key]
        else if (key in started) print s "\tstarted\t" started[key]
      }
    }
  ' "$index"
}

# The grant value bin/fm-wake-grant.sh publish wrote into a row-task record's
# header (its third field: 32 lowercase hex characters, fresh for every
# record). Prints it; non-zero when the record has none.
fm_wake_branch_grant_nonce() {  # <row-tasks-file>
  local nonce
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  nonce=$(awk -F '\t' 'NR == 1 && NF == 3 && $1 == "fm-branch-grant-tasks-v1" && $2 ~ /^[01]$/ && $3 ~ /^[0-9a-f]+$/ && length($3) == 32 { print $3 } { exit }' "$1" 2>/dev/null) || return 1
  [ -n "$nonce" ] || return 1
  printf '%s\n' "$nonce"
}

# The identity of the current branch grant, "<owner generation>.<grant
# value>.<cksum of the row-task record>": the value is minted per record and
# never reused, so another turn's rows, a new owner, or the same rows
# published again after a release each make another token. Every report is
# reserved under the token live at the time, and the branch acknowledgement
# names the token its drain printed and consumes nothing under another.
# Callers hold the queue lock; non-zero when there is no complete grant or the
# record carries no grant value (then nothing can be reported or acknowledged
# against it).
fm_wake_branch_grant_token_locked() {  # <row-tasks-file> <owner-file>
  local generation nonce sum
  [ -f "$1" ] && [ -f "$2" ] && [ ! -L "$1" ] && [ ! -L "$2" ] || return 1
  [ "$(sed -n '1p' "$2" 2>/dev/null)" = fm-branch-eligible-owner-v1 ] || return 1
  generation=$(sed -n '4p' "$2" 2>/dev/null) || return 1
  case "$generation" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  nonce=$(fm_wake_branch_grant_nonce "$1") || return 1
  sum=$(cksum < "$1" | awk '{ print $1 "-" $2 }') || return 1
  printf '%s.%s.%s\n' "$generation" "$nonce" "$sum"
}

# 0 when <owner-file> holds the supported record, names a live process whose
# identity still matches what was recorded, and matches any expected pid and
# generation the caller pins. An unreadable, malformed, or superseded record is
# not a match, so uncertainty reads as "no live owner".
fm_wake_branch_owner_matches() {  # <owner-file> [<pid>] [<generation>]
  local file=$1 expected_pid=${2:-} expected_generation=${3:-}
  local version pid identity generation current extra
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  exec 8< "$file" || return 1
  IFS= read -r version <&8 || { exec 8<&-; return 1; }
  IFS= read -r pid <&8 || { exec 8<&-; return 1; }
  IFS= read -r identity <&8 || { exec 8<&-; return 1; }
  IFS= read -r generation <&8 || { exec 8<&-; return 1; }
  if IFS= read -r extra <&8; then exec 8<&-; return 1; fi
  exec 8<&-
  [ "$version" = fm-branch-eligible-owner-v1 ] || return 1
  case "$pid" in ''|*[!0-9]*|1) return 1 ;; esac
  case "$generation" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  [ -z "$expected_pid" ] || [ "$pid" = "$expected_pid" ] || return 1
  [ -z "$expected_generation" ] || [ "$generation" = "$expected_generation" ] || return 1
  current=$(fm_pid_identity "$pid" 2>/dev/null) || return 1
  [ -n "$current" ] && [ "$current" = "$identity" ]
}

# 0 when a branch grant is currently reserving rows: a valid row snapshot whose
# recorded owner is still live. Anything else means no row is reserved.
fm_wake_branch_grant_live() {  # <rows-file> <owner-file>
  fm_wake_grant_rows_valid "$1" && fm_wake_branch_owner_matches "$2"
}

# How many queued rows <actor> can act on right now - exactly the rows a drain
# by that actor would present or retire, and therefore the only rows worth
# telling that actor to drain. Main owns every structurally valid row a live
# branch grant does not reserve, plus every structurally invalid row. The branch
# owns exactly the rows its live grant names. Read without the queue lock: a
# torn read can only mis-count one poll, and the drain re-derives the set under
# the lock before it presents or mutates anything.
fm_wake_actor_pending_count() {  # <actor> [<rows-file> <owner-file>]
  local actor=${1:-main} rows=${2:-$STATE/.branch-eligible-rows}
  local owner=${3:-$STATE/.branch-eligible-owner} grant='' count=''
  [ -f "$FM_WAKE_QUEUE" ] || { printf '0\n'; return 0; }
  if fm_wake_branch_grant_live "$rows" "$owner"; then
    grant=$rows
  fi
  if [ "$actor" = branch ]; then
    [ -n "$grant" ] || { printf '0\n'; return 0; }
    count=$(awk -F '\t' -v seqs="$grant" '
      BEGIN { while ((getline line < seqs) > 0) keep[line] = 1 }
      NF >= 5 && $2 ~ /^[0-9]+$/ && ($2 in keep) { n++ }
      END { print n + 0 }
    ' "$FM_WAKE_QUEUE") || count=''
  else
    count=$(awk -F '\t' -v seqs="$grant" '
      BEGIN { if (seqs != "") while ((getline line < seqs) > 0) reserved[line] = 1 }
      NF < 5 || $2 !~ /^[0-9]+$/ { n++; next }
      !($2 in reserved) { n++ }
      END { print n + 0 }
    ' "$FM_WAKE_QUEUE") || count=''
  fi
  # A queue that exists but cannot be counted (unreadable file, unreadable
  # state/) is not evidence of an empty queue: report a pending row so callers
  # still raise the alarm on a queue nobody can prove is drained. A failed count
  # is decided by awk's exit status, not by what it printed, because an awk that
  # reaches END after failing to open the queue would otherwise report 0 rows.
  case "$count" in ''|*[!0-9]*) count=1 ;; esac
  printf '%s\n' "$count"
}

# The session-lock identity a main presentation is bound to: line 1 of
# state/.lock (the owning session's anchor pid) and the trusted session id in
# state/.lock-session (see bin/fm-lock.sh). A new session rewrites one or both,
# including a /clear that keeps the process but drops the conversation, so a
# stamp written by an earlier session no longer matches. An absent file reads
# as empty on both sides of the comparison.
fm_wake_main_session_stamp() {
  local lock_pid='' session_id=''
  [ ! -f "$STATE/.lock" ] || IFS= read -r lock_pid < "$STATE/.lock" || true
  [ ! -f "$STATE/.lock-session" ] || IFS= read -r session_id < "$STATE/.lock-session" || true
  printf 'lock=%s\nsession=%s\n' "$lock_pid" "$session_id"
}

# 0 when state/.main-presented-session holds the stamp of the current session.
fm_wake_main_presented_session_current() {
  local recorded
  [ -f "$STATE/.main-presented-session" ] || return 1
  recorded=$(cat -- "$STATE/.main-presented-session" 2>/dev/null) || return 1
  [ "$recorded" = "$(fm_wake_main_session_stamp)" ]
}

# How many still-queued rows main has already been shown and not yet
# acknowledged: rows in both main's claim (state/.main-eligible-rows) and the
# record fm-wake-drain.sh writes only after printing their WAKE_ACK_REQUIRED
# line (state/.main-presented-rows). The claim alone is written before
# presentation, so it is not proof main saw a row. A drain would only present
# these rows again, so callers report them as awaiting acknowledgement rather
# than as undrained. The record counts only for the session that saw it: its
# stamp (state/.main-presented-session, see fm_wake_main_session_stamp) must
# still match the current session lock, so a new main session after an
# unacknowledged presentation gets the ordinary drain warning, and that drain
# presents the rows to it again. An absent, malformed, unreadable, or
# mismatched file counts 0, which keeps callers on the ordinary drain warning.
fm_wake_main_presented_count() {  # [<main-rows-file> <presented-rows-file>]
  local rows=${1:-$STATE/.main-eligible-rows} shown=${2:-$STATE/.main-presented-rows} count=''
  [ -f "$FM_WAKE_QUEUE" ] || { printf '0\n'; return 0; }
  fm_wake_main_presented_session_current || { printf '0\n'; return 0; }
  fm_wake_grant_rows_valid "$rows" 2>/dev/null || { printf '0\n'; return 0; }
  fm_wake_grant_rows_valid "$shown" 2>/dev/null || { printf '0\n'; return 0; }
  count=$(awk -F '\t' -v seqs="$rows" -v shown="$shown" '
    BEGIN {
      while ((getline line < seqs) > 0) claimed[line] = 1
      while ((getline line < shown) > 0) if (line in claimed) keep[line] = 1
    }
    NF >= 5 && $2 ~ /^[0-9]+$/ && ($2 in keep) { n++ }
    END { print n + 0 }
  ' "$FM_WAKE_QUEUE" 2>/dev/null) || count=''
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  printf '%s\n' "$count"
}

# Print which of the given sequence numbers are still queued, one per line.
# Read without the queue lock, like the count above, so it answers for a
# caller that asks only after the actor that could consume those rows is done.
# Fails when the queue exists but cannot be read.
fm_wake_rows_queued() {  # <seq>...
  [ -f "$FM_WAKE_QUEUE" ] || return 0
  awk -F '\t' -v seqs="$*" '
    BEGIN { n = split(seqs, list, " "); for (i = 1; i <= n; i++) want[list[i]] = 1 }
    NF >= 5 && $2 ~ /^[0-9]+$/ && ($2 in want) { print $2 }
  ' "$FM_WAKE_QUEUE"
}

# --- signal announcement signatures -----------------------------------------
#
# The watcher's per-file signal scan (bin/fm-watch.sh scan_signals) detects a
# status or turn-ended change by comparing a file signature against a persisted
# state/.seen-* marker.
# fm-classify-lib.sh's header owns the status marker contract, including its
# independent reported signature and classified position.
# These helpers own wake-facing marker routing, the legacy turn-ended signature,
# drain-time staleness checks, and guarded bookkeeping writes.

fm_wake_signal_sig() {  # <file> -> reported-state signature
  case "$1" in
    *.status)
      _fm_wake_require_classify || return 1
      status_observed_signature "$1"
      ;;
    *)
      if [ "$_FM_UNAME" = Darwin ]; then /usr/bin/stat -f '%z:%Fm' "$1" 2>/dev/null; else stat -c '%s:%Y' "$1" 2>/dev/null; fi
      ;;
  esac
}

fm_wake_signal_seen_path() {  # <state> <file>
  local path
  fm_wake_signal_seen_path_to path "$1" "$2"
  printf '%s' "$path"
}

# fm_wake_signal_seen_path_to <output-variable> <state> <file>: the same path, set.
fm_wake_signal_seen_path_to() {
  local _fwsp_task
  fm_basename_to _fwsp_task "$3"
  printf -v "$1" '%s/.seen-%s' "$2" "${_fwsp_task//./_}"
}

# The byte size recorded in <file>'s seen marker, or 0 when no marker exists, it
# cannot be read, or it does not hold the supported presentation-marker format.
# That size is the position the watcher has already classified, independently of
# the file signature it has already reported. A 0 means "classify the whole
# file", which surfaces events rather than losing them.
fm_wake_signal_seen_size() {  # <state> <file>
  local marker sig size
  fm_wake_signal_seen_path_to marker "$1" "$2"
  case "$2" in
    *.status)
      _fm_wake_require_classify || { printf '0'; return 0; }
      status_presentation_marker_offset "$marker" "$2"
      ;;
    *)
      fm_file_to sig "$marker" || { printf '0'; return 0; }
      case "$sig" in *:*) size=${sig%%:*} ;; *) size=0 ;; esac
      case "$size" in ''|*[!0-9]*) printf '0' ;; *) printf '%s' "$size" ;; esac
      ;;
  esac
}

# 0 when <file>'s current signature matches its recorded reported state.
# For a status file this means the current state was already reported, not that
# every byte was successfully classified; the separate classified position owns
# that fact.
# A missing marker or unreadable signature is not a match, so uncertainty reads
# as an unreported state.
# This predicate never consults the owned-append ledger, which is what makes it
# the safe gate for a captain-facing surface: a line must never be withheld from
# presentation merely because this home is the writer that appended it.
# A caller that has just computed <file>'s signature may pass it as <sig> so the
# file is not signed twice in one check.
fm_wake_signal_reported_current() {  # <state> <file> [<sig>]
  local sig=${3-} marker
  [ -n "$sig" ] || sig=$(fm_wake_signal_sig "$2") || return 1
  [ -n "$sig" ] || return 1
  fm_wake_signal_seen_path_to marker "$1" "$2"
  case "$2" in
    *.status)
      _fm_wake_require_classify || return 1
      status_presentation_marker_reported_matches "$marker" "$sig"
      ;;
    *) [ "$(cat "$marker" 2>/dev/null)" = "$sig" ] ;;
  esac
}

# 0 when the state was already reported, or when the file is a readable regular
# file that grew past the watcher's classified offset and every grown byte is in
# this home's owned-append ledger. Owned-only growth past the classified offset
# is this home's own bookkeeping and is not a new signal, so separate
# --resolve-key answers do not each force a wake. Any other signature change
# without owned growth is not a match, so uncertainty still reads as unreported.
# This is the wake-scan predicate and answers only "should this wake the home?".
# Presentation asks the different question and uses
# fm_wake_signal_reported_current. An optional <sig> is passed through to it.
fm_wake_signal_seen_current() {  # <state> <file> [<sig>]
  local classified size
  fm_wake_signal_reported_current "$1" "$2" "${3-}" && return 0
  case "$2" in *.status) ;; *) return 1 ;; esac
  _fm_wake_require_classify || return 1
  classified=$(fm_wake_signal_seen_size "$1" "$2")
  size=$(_fm_status_file_size "$2") || return 1
  size=${size//[[:space:]]/}
  case "$classified:$size" in *[!0-9:]*) return 1 ;; esac
  [ "$classified" -lt "$size" ] && [ -f "$2" ] && [ -r "$2" ] && [ ! -L "$2" ] || return 1
  status_home_appends_covers "$2" "$classified" "$size"
}

fm_wake_status_reported_commit() {  # <state> <status-file> <reported-signature>
  _fm_wake_require_classify || return 1
  status_presentation_marker_report "$(fm_wake_signal_seen_path "$1" "$2")" "$3"
}

fm_wake_status_seen_commit() {  # <state> <status-file> <captured-end> <captured-identity>
  _fm_wake_require_classify || return 1
  status_presentation_marker_commit "$(fm_wake_signal_seen_path "$1" "$2")" "$2" "$3" "$4"
}

# Mark the current complete status snapshot as both reported and classified.
# This is the public setup primitive for consumers that adopt an existing log.
fm_wake_status_mark_current() {  # <state> <status-file>
  local size ident
  _fm_wake_require_classify || return 1
  size=$(_fm_status_file_size "$2") || return 1
  ident=$(_fm_open_decisions_file_ident "$2") || return 1
  fm_wake_status_seen_commit "$1" "$2" "$size" "$ident"
}

# Guarded self-announced status append - the one dedup primitive for the status
# lines THIS home's own machinery writes as bookkeeping it has already presented
# in the very turn or tick that writes them (answerer-closes resolved lines, a
# pending-reply escalation close, captain-held transfers). Such a close must
# not wake the session that wrote it, so this appends one command's lines
# together, records the exact appended byte range in the home-owned append
# ledger (bin/fm-classify-lib.sh), and then advances the watcher's seen marker
# across the appended bytes and no byte this home has not already read. The
# advance is provenance-gated and fails toward waking:
#   - the marker advances only when this home already read every pre-append
#     byte, the post-append size equals that size plus exactly the appended
#     bytes (no foreign write interleaved), AND the watcher's own span
#     classifier finds no actionable event from its classified offset through
#     the post-append end (classifying after the append keeps the just-closed
#     decisions from counting as live);
#   - "already read" means the watcher's classified seen offset equals the
#     pre-append size, or the OPEN DECISIONS fold cursor does and every
#     non-blank line the watcher has not classified yet is a keyed
#     needs-decision or blocked line, which OPEN DECISIONS listed as open. The
#     fold reads bytes it never prints, so a worker's `failed:`, `paused:`,
#     `working:`, `resolved` or verb-less line there must still wake, and so
#     must a captain-held line, which raises the watcher's needs-decision
#     side-band;
#   - on ANY other condition - a missing file, pending foreign bytes, an
#     interleaved writer, an unreadable size or identity - the lines are still
#     appended and the owned range is still recorded when growth is proven, but
#     the marker is left alone, so the watcher surfaces the file normally.
# Later signal scans treat owned ranges as already owned even when the watcher
# has not caught up, so separate --resolve-key answers do not each force a
# captain-facing wake. A later, different line from any other writer grows the
# size past the owned ranges and wakes as before: task identity alone can never
# suppress new content.
# Each line is stamped with its emission time on the way in (status_stamp_line,
# bin/fm-classify-lib.sh), so the appended bytes are the stamped ones, not the
# caller's: a caller that caps a line first must reserve status_stamp_width,
# and one that suppresses a repeat must ask status_event_recorded rather than
# compare exact bytes.
# Returns 0 appended and self-announced, 1 appended but left for the watcher
# (the safe direction), 2 the append itself failed.
fm_wake_status_append_self_announced() {  # <state> <status-file> <line>...
  local state=$1 file=$2 line appended=0 pre_size='' pre_ident='' post_size post_ident
  local classified folded lag span_rc=0
  local LC_ALL=C stamped=()
  shift 2
  _fm_wake_require_classify || return 1
  for line in "$@"; do
    stamped+=("$(status_stamp_line "$line")")
  done
  if [ -e "$file" ]; then
    pre_size=$(_fm_status_file_size "$file") || pre_size=''
    pre_ident=$(_fm_open_decisions_file_ident "$file") || pre_ident=''
  fi
  printf '%s\n' "${stamped[@]}" >> "$file" || return 2
  case "$pre_size" in ''|*[!0-9]*) return 1 ;; esac
  post_size=$(_fm_status_file_size "$file") || return 1
  post_ident=$(_fm_open_decisions_file_ident "$file") || return 1
  case "$post_size" in ''|*[!0-9]*) return 1 ;; esac
  [ -n "$pre_ident" ] && [ "$post_ident" = "$pre_ident" ] || return 1
  for line in "${stamped[@]}"; do appended=$((appended + ${#line} + 1)); done
  [ "$post_size" -eq $((pre_size + appended)) ] || return 1
  status_home_appends_record "$file" "$pre_size" "$post_size" || return 1
  classified=$(fm_wake_signal_seen_size "$state" "$file")
  if [ "$classified" != "$pre_size" ]; then
    folded=$(status_open_decisions_cursor_offset "$file") || folded=0
    [ "$folded" = "$pre_size" ] && [ "$classified" -lt "$pre_size" ] || return 1
    lag=$(_fm_status_read_span "$file" "$classified" "$((pre_size - classified))") || return 1
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in *[![:space:]]*) ;; *) continue ;; esac
      case "$(status_line_verb "$line")" in
        needs-decision|blocked) ;;
        *) return 1 ;;
      esac
      _fm_key_before_colon "$line" || _fm_key_at_note_head "$line" >/dev/null || return 1
      _fm_decision_key "$line" >/dev/null || return 1
    done <<EOF
$lag
EOF
  fi
  status_span_first_actionable_record "$file" "$classified" >/dev/null || span_rc=$?
  [ "$span_rc" -eq 1 ] || return 1
  fm_wake_status_seen_commit "$state" "$file" "$post_size" "$post_ident" || return 1
  return 0
}

# Map one structurally valid signal key to its home-local status filename.
# Queue payload text is intentionally ignored: it is display data, not a path
# authority. The caller still verifies the resulting regular file immediately
# before its bounded read.
FM_WAKE_STATUS_KEY=
FM_WAKE_STATUS_HISTORICAL=false
fm_wake_status_key_map() {  # <queue-key>
  local key=$1 id
  FM_WAKE_STATUS_KEY=
  FM_WAKE_STATUS_HISTORICAL=false
  case "$key" in
    *.status)
      id=${key%.status}
      ;;
    *.turn-ended)
      id=${key%.turn-ended}
      FM_WAKE_STATUS_HISTORICAL=true
      ;;
    *)
      return 1
      ;;
  esac
  case "$id" in
    ''|.*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  [ "${#id}" -le 64 ] || return 1
  FM_WAKE_STATUS_KEY="$id.status"
}

fm_wake_annotation_manifest() {  # <deduped-raw-rows>
  local rows=$1 epoch seq kind key payload
  while IFS=$(printf '\t') read -r epoch seq kind key payload; do
    [ "$kind" = signal ] || continue
    fm_wake_status_key_map "$key" || continue
    if [ "$FM_WAKE_STATUS_HISTORICAL" = true ]; then
      printf '%s\thistorical\n' "$FM_WAKE_STATUS_KEY"
    else
      printf '%s\tdirect\n' "$FM_WAKE_STATUS_KEY"
    fi
  done <<EOF
$rows
EOF
}

FM_WAKE_EVENT_LINE=
FM_WAKE_UNREAD_LINES=
fm_wake_status_cursor_offset() {  # <validated-status-path> -> already-presented byte offset
  local path=$1 offset
  command -v status_presentation_cursor_offset >/dev/null 2>&1 || return 1
  offset=$(status_presentation_cursor_offset "$path" 2>/dev/null) || return 1
  case "$offset" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$offset"
}

# O_NOFOLLOW read of every still-unread status byte. min-offset is the
# already-presented cursor from classify-lib. Lines whose bytes begin before
# that offset are not replayed. Prints nothing and returns 1 when no unread
# non-blank line exists.
fm_wake_unread_events() {  # <validated-status-path> <unused-tail-byte-cap> <min-offset> [<end-offset>]
  local path=$1 min_offset=$3 end_offset=${4:-} result size chunk chunk_start
  local LC_ALL=C
  FM_WAKE_EVENT_LINE=
  FM_WAKE_UNREAD_LINES=
  case "$min_offset" in ''|*[!0-9]*) min_offset=0 ;; esac
  result=$(perl -MFcntl=:DEFAULT -e '
    my ($path, $start, $end) = @ARGV;
    sysopen(my $file, $path, O_RDONLY | O_NOFOLLOW) or exit 1;
    my @stat = stat $file or exit 1;
    exit 1 unless -f _;
    my $size = $stat[7];
    exit 1 unless $size =~ /\A\d+\z/ && $start =~ /\A\d+\z/ && $start <= $size;
    $end = $size unless length $end;
    exit 1 unless $end =~ /\A\d+\z/ && $start <= $end && $end <= $size;
    seek($file, $start, 0) or exit 1;
    printf "%s\t", $end or exit 1;
    my $remaining = $end - $start;
    while ($remaining > 0) {
      my $read = read($file, my $buffer, $remaining);
      exit 1 unless defined $read;
      last unless $read;
      print $buffer or exit 1;
      $remaining -= $read;
    }
  ' "$path" "$min_offset" "$end_offset" 2>/dev/null) || return 1
  size=${result%%$'\t'*}
  chunk=${result#*$'\t'}
  case "$size" in ''|*[!0-9]*) return 1 ;; esac
  [ -n "$chunk" ] || return 1
  [ "$min_offset" -lt "$size" ] || return 1
  chunk_start=$min_offset
  FM_WAKE_UNREAD_LINES=$(printf '%s' "$chunk" | LC_ALL=C awk -v start="$chunk_start" -v min="$min_offset" '
    BEGIN { pos = start + 0 }
    {
      line_start = pos
      pos += length($0) + 1
      if ($0 ~ /[^[:space:]]/ && line_start >= min) print $0
    }
  ') || return 1
  [ -n "$FM_WAKE_UNREAD_LINES" ] || return 1
  FM_WAKE_EVENT_LINE=$(printf '%s\n' "$FM_WAKE_UNREAD_LINES" | tail -1)
  FM_WAKE_EVENT_LINE=$(printf '%s' "$FM_WAKE_EVENT_LINE" | LC_ALL=C tr '\t\r' '  ')
}

fm_wake_latest_event() {  # <validated-status-path> <tail-byte-cap>
  fm_wake_unread_events "$1" "$2" 0
}

# Print supplemental drain-time context only after the caller has committed the
# raw queue consumption and released the append lock.
fm_wake_print_annotations() {  # <deduped-raw-rows> [<presentation-snapshot>]
  local rows=$1 snapshot=${2:-} manifest status_key mode path prefix line task endpoint
  local snapshot_task snapshot_endpoint _snapshot_ident offset last_event event_line
  local LC_ALL=C

  manifest=$(fm_wake_annotation_manifest "$rows" | awk -F '\t' '
    {
      key = $1
      if (!(key in seen)) {
        order[++count] = key
        seen[key] = 1
        mode[key] = $2
      } else if ($2 == "direct") {
        mode[key] = "direct"
      }
    }
    END {
      for (i = 1; i <= count; i++) print order[i] "\t" mode[order[i]]
    }
  ') || return 0

  # Test-only latency seam for proving that queue appends remain independent of
  # a slow best-effort annotation phase.
  case "${FM_WAKE_ENRICH_TEST_DELAY:-0}" in
    0) ;;
    ''|*[!0-9]*) ;;
    *) sleep "$FM_WAKE_ENRICH_TEST_DELAY" ;;
  esac

  while IFS=$(printf '\t') read -r status_key mode; do
    [ -n "$status_key" ] || continue
    path="$STATE/$status_key"
    # A turn-ended-only (historical) row's annotation would show unread status
    # lines even when those bytes are fully covered by the seen marker - already
    # surfaced to firstmate or deliberately absorbed by the signal triage.
    # Presenting such an already-announced line again makes a bare turn-end look
    # like fresh progress, so skip the annotation when the status file's
    # signature still matches its marker (a proven replay). Any uncertainty -
    # missing marker, unreadable signature - keeps the annotation with its
    # existing historical caveat. A direct status row is annotated for every
    # still-unread line since the last drain presentation; already-presented
    # bytes are not replayed.
    if [ "$mode" = historical ] && fm_wake_signal_reported_current "$STATE" "$path"; then
      continue
    fi
    offset=$(fm_wake_status_cursor_offset "$path") || return 1
    endpoint=
    if [ -n "$snapshot" ]; then
      task=${status_key%.status}
      while IFS=$(printf '\t') read -r snapshot_task snapshot_endpoint _snapshot_ident; do
        if [ "$snapshot_task" = "$task" ]; then endpoint=$snapshot_endpoint; break; fi
      done <<EOF
$snapshot
EOF
      [ -n "$endpoint" ] || continue
    fi
    if [ -n "$endpoint" ] && [ "$offset" -ge "$endpoint" ]; then continue; fi
    if ! fm_wake_unread_events "$path" 0 "$offset" "$endpoint"; then
      # Annotation enrichment is supplemental to the already-printed durable
      # wake rows. A file that disappears, rotates, or becomes unreadable after
      # the snapshot must not suppress annotations for other status files; the
      # presentation commit will reject a changed snapshot identity.
      continue
    fi
    last_event=$FM_WAKE_EVENT_LINE
    while IFS= read -r event_line || [ -n "$event_line" ]; do
      [ -n "$event_line" ] || continue
      event_line=$(printf '%s' "$event_line" | LC_ALL=C tr '\t\r' '  ')
      prefix="wake annotation: latest wake-EVENT observed at drain, not current state"
      if [ "$event_line" != "$last_event" ]; then
        prefix="wake annotation: unread wake-EVENT since last drain, not current state"
      fi
      if [ "$mode" = historical ]; then
        prefix="$prefix; historical / not necessarily the triggering event"
      fi
      line="$prefix: $status_key: $event_line"
      printf '%s\n' "$line" || return 1
    done <<EOF
$FM_WAKE_UNREAD_LINES
EOF
  done <<EOF
$manifest
EOF

  return 0
}

# The home's heartbeat for the Bridge (docs/configuration.md "Bridge signals"):
# state/heartbeat.json says when the next beat is due at the latest. Nothing
# without config/bridge-signals. The newest `at` wins; with `yield` an equal one
# also keeps the file. The comparison and the rename share one lock, so a slower
# writer cannot put an older beat back. A failure never reaches the caller.
fm_bridge_heartbeat() {  # <config-dir> <seconds-until-next> [yield]
  local beat="$STATE/heartbeat.json" lock="$STATE/.heartbeat.lock" doc at old tmp
  # Keeps this lock's bookkeeping from overwriting a caller's.
  # shellcheck disable=SC2034 # set by the lock helpers
  local FM_LOCK_HELD_PID FM_LOCK_HELD_PATH FM_LOCK_OWNER_DIR FM_LOCK_RECOVERED_PID FM_LOCK_RECLAIM_FAILED_PATH
  [ -e "$1/bridge-signals" ] || return 0
  doc=$(jq -nc --argjson ahead "$2" \
    '(now | floor) as $n | {v: 1, at: ($n | todate), next_by: (($n + $ahead) | todate)}' 2>/dev/null) || return 0
  at=${doc#*'"at":"'}
  at=${at%%'"'*}
  fm_lock_acquire_wait_max "$lock" 5 || return 0
  old=
  { IFS= read -r old < "$beat"; } 2>/dev/null || true
  case "$old" in
    *'"at":"'*)
      old=${old#*'"at":"'}
      old=${old%%'"'*}
      if [[ $old > $at ]] || { [ "${3:-}" = yield ] && [ "$old" = "$at" ]; }; then
        fm_lock_release "$lock" || true
        return 0
      fi
      ;;
  esac
  if tmp=$(umask 077; mktemp "$STATE/.heartbeat.json.XXXXXX" 2>/dev/null); then
    { printf '%s\n' "$doc" > "$tmp" && mv -f -- "$tmp" "$beat"; } 2>/dev/null || rm -f -- "$tmp"
  fi
  fm_lock_release "$lock" || true
  return 0
}
