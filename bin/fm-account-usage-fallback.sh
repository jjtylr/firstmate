#!/usr/bin/env bash
# fm-account-usage-fallback.sh - refresh a 1Password token account's usage
# reading with one tiny request at dispatch, unless one was read live lately.
#
# Usage: fm-account-usage-fallback.sh <op://ref>
#
# Run by the dispatch quota read (bin/fm-account-quota-lib.sh) for each op://
# entry of config/claude-accounts just before it reads that account's snapshot;
# nothing runs it on a timer. It reads only when all of these hold:
#   - no live vendor read that carried the weekly window was recorded for this
#     account in the last 10 minutes. Captures from sessions never skip the
#     read, because a session's first line can be a cached one and only a live
#     read settles the number (fm-account-usage-lib.sh's merge rule);
#   - no read for this account was attempted in the last 10 minutes, counting
#     failed attempts, so dispatches never spend more than one request per
#     account per 10 minutes;
#   - it holds the account's lock. A concurrent caller waits for the lock (up to
#     FM_ACCOUNT_USAGE_FALLBACK_WAIT seconds, default 25) and then finds the
#     reading fresh or the attempt recent, so concurrent dispatches share one
#     read. A lock older than 120 seconds is taken over.
# The read is bin/fm-claude-token-launch.sh's `limits` mode, which owns the
# token fetch and the request, bounded by FM_ACCOUNT_USAGE_FALLBACK_SECONDS
# (default 25). Its windows are recorded through bin/fm-account-usage-capture.sh
# as session `fm-fallback-<account slug>` under the op:// label, marked as a
# live vendor response so each window counts as newly changed even when it
# repeats an earlier read, then the collector runs once so the account's
# snapshot carries the reading at once. A reply without the weekly window is
# still recorded for what it carried, then reported as failed. A read counts
# (`read`, and `fresh` after it) only once latest.json and the snapshot carry it
# for this exact account (is_fresh below); until then a retry inside the 10
# minutes is `limited`.
#
# Files, in <capture folder>/fallback/: <slug>.lock (the lock directory) and
# <slug>.last (the epoch of the last attempt).
#
# Prints one word: `fresh` (a live read with the weekly window was recorded
# within 10 minutes and the snapshot carries it), `limited` (an attempt ran
# within 10 minutes), `busy` (the lock stayed held), or `read` (a new reading
# reached the snapshot), and exits 0. A failed read prints `failed: <reason>`,
# and a reading recorded that the snapshot does not carry yet, for example
# because another collector run held its lock, prints `unconfirmed: <reason>`;
# both exit 1. The reason never carries the token. Exits 2 on a bad argument.
set -u

SCRIPT_DIR=$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
# shellcheck source=bin/fm-account-usage-lib.sh
. "$SCRIPT_DIR/fm-account-usage-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

MIN_INTERVAL_SECONDS=600
LOCK_STALE_SECONDS=120

ref=${1:-}
case "$ref" in
  -h | --help) sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//'; exit 0 ;;
  op://*) ;;
  *) printf 'usage: fm-account-usage-fallback.sh <op://ref>\n' >&2; exit 2 ;;
esac
case "$ref" in
  *[[:space:][:cntrl:]]*) printf 'error: the reference must be one op:// reference\n' >&2; exit 2 ;;
esac
[ "$#" -eq 1 ] || { printf 'usage: fm-account-usage-fallback.sh <op://ref>\n' >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { printf 'failed: jq is not on PATH\n'; exit 1; }

wait_seconds=${FM_ACCOUNT_USAGE_FALLBACK_WAIT:-25}
read_seconds=${FM_ACCOUNT_USAGE_FALLBACK_SECONDS:-25}
dir=$(fm_account_usage_dir) || { printf 'failed: cannot resolve the capture folder\n'; exit 1; }
slug=$(fm_account_usage_slug "$ref")
lock="$dir/fallback/$slug.lock"
stamp="$dir/fallback/$slug.last"

file_mtime() {
  stat -f %m "$1" 2>/dev/null || stat -c %Y "$1" 2>/dev/null
}

# is_fresh -> 0 when this exact account's live read with the weekly window was
# recorded within MIN_INTERVAL_SECONDS and the snapshot dispatch reads carries
# it: latest.json keeps that reading or a newer change for this account, and the
# snapshot names this account and shows latest.json's weekly number. Two
# references can shorten to one file name, so each file's own account is checked.
is_fresh() {
  jq -e -n --arg a "$ref" --argjson now "$(date +%s)" --argjson within "$MIN_INTERVAL_SECONDS" \
    --slurpfile c "$dir/captures/fm-fallback-$slug.json" --slurpfile l "$dir/latest.json" \
    --slurpfile s "$dir/snapshots/$slug.json" '
    ($c[0] | select(.account == $a) | .rate_limits.seven_day.changed_at | numbers) as $t
    | ($l[0].accounts[$a].seven_day // {}) as $k
    | $now - $t < $within and (($k.changed_at | numbers) >= $t) and $s[0].account == $a
      and ([$s[0].providers[]?.windows[]? | select(.id == "seven_day") | .percentUsed] == [$k.used])' \
    >/dev/null 2>&1
}

take_lock() {
  local deadline mtime now
  deadline=$(($(date +%s) + wait_seconds))
  while :; do
    mkdir "$lock" 2>/dev/null && return 0
    now=$(date +%s)
    mtime=$(file_mtime "$lock")
    case "$mtime" in
      '' | *[!0-9]*) ;;
      *) if [ $((now - mtime)) -ge "$LOCK_STALE_SECONDS" ]; then
           rmdir "$lock" 2>/dev/null
           continue
         fi ;;
    esac
    [ "$now" -lt "$deadline" ] || return 1
    sleep 1
  done
}

is_fresh && { echo fresh; exit 0; }
mkdir -p "$dir/fallback" || { printf 'failed: cannot create %s/fallback\n' "$dir"; exit 1; }
take_lock || { echo busy; exit 0; }
trap 'rmdir "$lock" 2>/dev/null' EXIT

# Another caller may have read while this one waited.
is_fresh && { echo fresh; exit 0; }
now=$(date +%s)
last=$(cat "$stamp" 2>/dev/null)
case "$last" in
  '' | *[!0-9]*) ;;
  *) [ $((now - last)) -ge "$MIN_INTERVAL_SECONDS" ] || { echo limited; exit 0; } ;;
esac
if ! { printf '%s\n' "$now" > "$stamp.tmp.$$" && mv -f "$stamp.tmp.$$" "$stamp"; }; then
  rm -f "$stamp.tmp.$$"
  printf 'failed: cannot record the attempt in %s\n' "$stamp"
  exit 1
fi

err="$dir/fallback/.$slug.err.$$"
if ! limits=$(fm_run_timed "$read_seconds" "$SCRIPT_DIR/fm-claude-token-launch.sh" limits "$ref" 2>"$err" </dev/null); then
  reason=$(head -n 1 "$err" 2>/dev/null)
  reason=${reason#error: }
  rm -f "$err"
  printf 'failed: %s\n' "${reason:-the limits read did not finish}"
  exit 1
fi
rm -f "$err"

session="fm-fallback-$slug"
jq -cn --arg s "$session" --argjson w "$limits" '{session_id: $s, rate_limits: $w}' |
  FM_CLAUDE_ACCOUNT=$ref FM_ACCOUNT_USAGE_VENDOR_READ=1 "$SCRIPT_DIR/fm-account-usage-capture.sh"
jq -e --argjson now "$now" '.captured_at >= $now' "$dir/captures/$session.json" >/dev/null 2>&1 ||
  { printf 'failed: the reading could not be recorded\n'; exit 1; }
"$SCRIPT_DIR/fm-account-usage-collect.sh" run >/dev/null 2>&1 ||
  { printf 'failed: the collector did not run\n'; exit 1; }
jq -e '.seven_day' >/dev/null 2>&1 <<<"$limits" ||
  { printf 'failed: the response carried no weekly usage limit\n'; exit 1; }
# The collector exits quietly when another run holds its lock, and that run may
# have merged before this reading was written.
is_fresh || { printf 'unconfirmed: the usage snapshot does not carry the live reading yet\n'; exit 1; }
echo read
