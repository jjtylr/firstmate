#!/usr/bin/env bash
# fm-account-usage-lib.sh - shared folder, account naming, and reading merge for
# the Claude account usage capture.
#
# Used by fm-account-usage-capture.sh (run by the status line of every Claude
# session), fm-account-usage-collect.sh (the collector, run by a LaunchAgent),
# fm-account-usage.sh (the one-line print), fm-account-usage-fallback.sh (the
# dispatch-time read), and fm-account-quota-lib.sh (the dispatch quota read,
# for each account's snapshot path). The file layout
# and what each file means is owned by docs/configuration.md ("Claude account
# usage capture"); this header owns the mechanics below.
#
# Folder: FM_ACCOUNT_USAGE_DIR when set, otherwise <code root>/state/account-usage.
# It follows the code root, never FM_HOME: the capture runs in every Claude
# session on the machine through one global status-line command, and each
# session carries whichever FM_HOME its dispatching home exported, so following
# FM_HOME would scatter one machine's readings across homes the collector never
# reads. The capture must stay runnable by macOS /bin/bash 3.2, so this file
# uses no Bash 4 features.
#
# Account labels use config/claude-accounts' own vocabulary: `ordinary`, an
# absolute Claude config folder, or an op:// reference. fm_account_usage_label
# picks it from the session's environment and refuses (returns 1) when the
# account cannot be named safely.
#
# Merge rule (FM_ACCOUNT_USAGE_MERGE_JQ), per account and window
# (five_hour, seven_day):
#   - a window whose reset time has passed is dropped;
#   - the reading with the latest reset time wins, because a new window
#     supersedes the old one; readings whose reset time is within an hour of it
#     belong to that same window (a later five-hour window starts at least five
#     hours on, a later week seven days on);
#   - inside one window, readings are ordered by the time
#     fm-account-usage-capture.sh records: changed_at (the session saw its own
#     pair change, or a live vendor read) or seen_at (a session's first sight,
#     possibly a cached line). Starting from the previous latest.json entry,
#     every timed reading newer than that entry's own time (or as old and
#     lower) is applied in time order, an exact tie applying the higher percent first so the lower one,
#     which inside one window can only come after a reset, ends up kept:
#       - a changed_at reading replaces the kept one;
#       - a seen_at reading replaces it when nothing is kept yet or when it is
#         lower, so the first reading after an early reset counts at once;
#       - a higher seen_at reading does not raise the number, because it may be
#         a cached pre-reset line; it marks the window unconfirmed_at its time,
#         which makes fm-account-usage-fallback.sh read the vendor even while
#         the captures look fresh, and a later changed_at reading clears it.
#     Because only readings newer than the kept entry's time count, a reading
#     once passed over stays passed over after its session's capture is gone,
#     and an idle session re-showing old numbers keeps its old time and cannot
#     raise the number again; captured_at cannot order them, because a redraw
#     refreshes it;
#   - a capture or latest.json entry with neither time (written before they
#     existed) ranks below any timed entry; when no entry in the window has a
#     time, the highest used percent wins, newest capture first among equals;
#   - the kept entry carries the winning reading's changed_at or seen_at, and
#     unconfirmed_at while a check is pending, so the next merge continues from
#     it;
#   - captured_at is the newest capture of that window, so the age printed is
#     how recently any session confirmed it.

FM_ACCOUNT_USAGE_WINDOW_SLACK=3600

fm_account_usage_dir() { # -> prints the capture folder
  local lib_dir
  if [ -n "${FM_ACCOUNT_USAGE_DIR:-}" ]; then
    printf '%s\n' "$FM_ACCOUNT_USAGE_DIR"
    return 0
  fi
  lib_dir=$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || return 1
  printf '%s\n' "${lib_dir%/bin}/state/account-usage"
}

fm_account_usage_label() { # -> prints the account label of this session
  local fm_usage_label
  fm_account_usage_label_to fm_usage_label || return 1
  printf '%s\n' "$fm_usage_label"
}

# fm_account_usage_label_to <output-variable>: the same label and status, set
# rather than printed, so the per-redraw capture forks nothing for it.
fm_account_usage_label_to() {
  local ref=${FM_CLAUDE_ACCOUNT:-} cfg=${CLAUDE_CONFIG_DIR:-}
  if [ -n "$ref" ]; then
    case "$ref" in
      op://*) ;;
      *) return 1 ;;
    esac
    case "$ref" in
      *[[:space:][:cntrl:]]*) return 1 ;;
    esac
    printf -v "$1" '%s' "$ref"
    return 0
  fi
  cfg=${cfg%/}
  if [ -n "$cfg" ] && [ "$cfg" != "${HOME%/}/.claude" ]; then
    case "$cfg" in
      /*) ;;
      *) return 1 ;;
    esac
    case "$cfg" in
      *[[:cntrl:]]*) return 1 ;;
    esac
    printf -v "$1" '%s' "$cfg"
    return 0
  fi
  printf -v "$1" '%s' ordinary
}

fm_account_usage_slug() { # <label> -> file-safe name for that account's files
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -e 's/[^a-z0-9][^a-z0-9]*/-/g' -e 's/^-//' -e 's/-$//'
  printf '\n'
}

fm_account_usage_snapshot_path() { # <label> -> that account's quota-axi snapshot file
  local dir slug
  dir=$(fm_account_usage_dir) || return 1
  slug=$(fm_account_usage_slug "$1")
  [ -n "$slug" ] || return 1
  printf '%s/snapshots/%s.json\n' "$dir" "$slug"
}

# Inputs: $now (epoch seconds), $prev (the previous latest.json, or {}), and
# $caps (the capture records, slurped). Output: the new latest.json.
# shellcheck disable=SC2016
FM_ACCOUNT_USAGE_MERGE_JQ='
def windows: ["five_hour", "seven_day"];
def reading: (.used | type) == "number" and (.resets_at | type) == "number"
  and (.captured_at | type) == "number" and (.account | type) == "string";
(($prev.accounts // {}) | to_entries
  | map(.key as $a | (.value // {}) | to_entries[]
    | {account: $a, window: .key} + (.value | objects) + {saved: true})) as $old
| ($caps | map(objects | . as $c | windows[] as $w
    | ($c.rate_limits[$w] // empty) | objects
    | {account: $c.account, window: $w, used: .used_percentage,
       resets_at: .resets_at, captured_at: $c.captured_at,
       changed_at: .changed_at, seen_at: .seen_at, session: $c.session_id})) as $new
| (($old + $new) | map(select(reading and .resets_at > $now)
    | .used |= (if . < 0 then 0 elif . > 100 then 100 else . end))) as $all
| ([$prev.accounts // {} | keys[]] + [$all[].account] | unique) as $accounts
| reduce ($all | group_by([.account, .window])[]) as $g ({};
    ($g | map(.resets_at) | max) as $top
    | ($g | map(select(.resets_at >= $top - $slack))) as $cur
    | ($cur | max_by(.captured_at)) as $newest
    | ($cur | map(. + (if (.changed_at | type) == "number" then {t: .changed_at, changed: true}
        elif (.seen_at | type) == "number" then {t: .seen_at, changed: false}
        else {} end))) as $ev
    | ($ev | map(select(.saved and .t != null)) | max_by(.t)) as $kept
    | (reduce ($ev | map(select(.saved | not) | select(.t != null and ($kept == null or .t > $kept.t
          or (.t == $kept.t and .used < $kept.used))))
          | sort_by([.t, -.used]))[] as $e
        ({best: $kept, check: (if $kept == null then null else (($kept.unconfirmed_at | numbers) // null) end)};
         if $e.changed then
           {best: $e, check: (if .check != null and .check > $e.t then .check else null end)}
         elif .best == null or $e.used < .best.used then .best = $e
         elif $e.used > .best.used then .check = $e.t
         else . end)) as $r
    | ($r.best // ($cur | max_by([.used, .captured_at]))) as $best
    | .[$newest.account][$newest.window] = ({
        used: $best.used, resets_at: $newest.resets_at,
        captured_at: $newest.captured_at, session: $best.session}
        + ($best | {changed_at, seen_at} | with_entries(select((.value | type) == "number")))
        + (if $r.check != null then {unconfirmed_at: $r.check} else {} end)))
| . as $kept
| {schema: 1, accounts: (reduce $accounts[] as $a ({}; .[$a] = ($kept[$a] // {})))}
'

# fm_account_usage_merge <dir> <now>: print the merged latest.json from the
# previous latest.json and every readable capture, without writing anything.
fm_account_usage_merge() {
  local dir=$1 now=$2 prev='{}' caps f
  if [ -f "$dir/latest.json" ] && jq -e 'type == "object"' "$dir/latest.json" >/dev/null 2>&1; then
    prev=$(cat "$dir/latest.json") || prev='{}'
  fi
  caps=$(
    for f in "$dir"/captures/*.json; do
      [ -f "$f" ] && [ ! -L "$f" ] || continue
      jq -c 'objects' "$f" 2>/dev/null || true
    done
  )
  printf '%s\n' "$caps" | jq -n -c --argjson now "$now" --argjson prev "$prev" \
    --argjson slack "$FM_ACCOUNT_USAGE_WINDOW_SLACK" \
    "[inputs] as \$caps | $FM_ACCOUNT_USAGE_MERGE_JQ"
}
