#!/usr/bin/env bash
# fm-account-usage-collect.sh - fold captured Claude usage readings into a
# per-account record, a change history, and quota-axi snapshot files.
#
# Usage:
#   fm-account-usage-collect.sh [run]   collect once (what the LaunchAgent runs)
#   fm-account-usage-collect.sh plist   print the LaunchAgent property list
#   fm-account-usage-collect.sh install write and load the LaunchAgent (macOS)
#   fm-account-usage-collect.sh uninstall  unload and remove the LaunchAgent
#   fm-account-usage-collect.sh --help
#
# `run` reads <folder>/captures/*.json (written by fm-account-usage-capture.sh)
# and the previous <folder>/latest.json, merges them under
# fm-account-usage-lib.sh's merge rule (the most recently changed reading per
# account and window, expired windows dropped), then:
#   - appends one line to <folder>/history.jsonl for each account window whose
#     used percent or reset time changed:
#     {"at":<epoch>,"account":"...","window":"five_hour","used":N,
#      "resets_at":E,"captured_at":E}
#   - writes <folder>/snapshots/<account slug>.json per account, in the format
#     of quota-axi's ~/.cache/quota-axi/quotas.json (schemaVersion 3, one
#     `claude` provider with source `cli`), so
#     QUOTA_AXI_SNAPSHOT=<file> quota-axi --provider claude --json reads it.
#     An account with no current window gets an empty `providers` list, which
#     quota-axi reports as not in the snapshot rather than as a number;
#   - rewrites <folder>/latest.json.
# Capture files untouched for 8 days are removed. Every write is a temporary
# file renamed into place. A run that finds another run's lock exits quietly;
# a lock older than 10 minutes is taken over. `run` prints nothing on success.
#
# The LaunchAgent is dev.firstmate.account-usage in
# ~/Library/LaunchAgents, rendered from the template in render_plist below. It
# runs `run` every 300 s and at load, under the bash and with the jq found on
# PATH at install time, and logs errors to
# ~/Library/Logs/dev.firstmate.account-usage.log. `install` replaces any
# loaded copy; `uninstall` leaves the capture folder in place.
set -u

# See tests/lib.sh: an unset LANG can crash bash on macOS.
case "${OSTYPE:-}:${LANG:-}" in darwin*:) export LANG=C ;; esac
SCRIPT_DIR=$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
# shellcheck source=bin/fm-account-usage-lib.sh
. "$SCRIPT_DIR/fm-account-usage-lib.sh"

LABEL=dev.firstmate.account-usage
INTERVAL=300
CAPTURE_MAX_AGE_DAYS=8
LOCK_STALE_SECONDS=600

usage() {
  sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//'
}

die() {
  printf 'fm-account-usage-collect: %s\n' "$1" >&2
  exit 1
}

atomic_write() { # <target> ; content on stdin
  local target=$1 tmp
  tmp="$(dirname -- "$target")/.$(basename -- "$target").tmp.$$"
  if cat > "$tmp" && mv -f "$tmp" "$target"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

file_mtime() {
  stat -f %m "$1" 2>/dev/null || stat -c %Y "$1" 2>/dev/null
}

take_lock() { # <lock-dir>
  local lock=$1 mtime now
  mkdir "$lock" 2>/dev/null && return 0
  mtime=$(file_mtime "$lock") || return 1
  now=$(date +%s)
  case "$mtime" in '' | *[!0-9]*) return 1 ;; esac
  [ $((now - mtime)) -ge "$LOCK_STALE_SECONDS" ] || return 1
  rmdir "$lock" 2>/dev/null || return 1
  mkdir "$lock" 2>/dev/null
}

# shellcheck disable=SC2016
HISTORY_JQ='
($prev.accounts // {}) as $p
| $next.accounts | to_entries[] | .key as $a | .value | to_entries[]
| select(($p[$a][.key] // {}) as $o
    | [$o.used, $o.resets_at] != [.value.used, .value.resets_at])
| {at: $now, account: $a, window: .key, used: .value.used,
   resets_at: .value.resets_at, captured_at: .value.captured_at}
'

# shellcheck disable=SC2016
SNAPSHOT_JQ='
def iso: floor | todate;
def win($id):
  if $id == "five_hour" then {label: "session", kind: "session", windowSeconds: 18000}
  else {label: "week", kind: "weekly", windowSeconds: 604800} end;
($next.accounts[$account] // {}) as $w
| ["five_hour", "seven_day"] | map(select($w[.] != null)) as $ids
| {schemaVersion: 3, generatedAt: ($now | iso), account: $account,
   providers: (if $ids == [] then [] else [{
     provider: "claude", label: "Claude", source: "cli",
     windows: [$ids[] as $id | $w[$id] as $r
       | {id: $id} + win($id) + {
           percentUsed: $r.used, percentRemaining: (100 - $r.used),
           resetsAt: ($r.resets_at | iso)}
       | {id, label, kind, percentUsed, percentRemaining, resetsAt, windowSeconds}],
     state: {status: "fresh", stale: false,
       refreshedAt: ([$ids[] as $id | $w[$id].captured_at] | min | iso),
       sourcesTried: ["statusline"]}}] end)}
'

collect() {
  local dir now prev next account path slug snapshot
  command -v jq >/dev/null 2>&1 || die 'jq is not on PATH'
  dir=$(fm_account_usage_dir) || die 'cannot resolve the capture folder'
  mkdir -p "$dir/captures" "$dir/snapshots" || die "cannot create $dir"
  COLLECT_LOCK="$dir/.collect.lock"
  take_lock "$COLLECT_LOCK" || return 0
  trap 'rmdir "$COLLECT_LOCK" 2>/dev/null' EXIT
  now=$(date +%s)
  find "$dir/captures" -maxdepth 1 -type f -name '*.json' -mtime +"$CAPTURE_MAX_AGE_DAYS" -exec rm -f {} + 2>/dev/null
  prev='{}'
  if [ -f "$dir/latest.json" ] && jq -e 'type == "object"' "$dir/latest.json" >/dev/null 2>&1; then
    prev=$(cat "$dir/latest.json")
  fi
  next=$(fm_account_usage_merge "$dir" "$now") || die 'merging the captured readings failed'
  jq -n -c --argjson now "$now" --argjson prev "$prev" --argjson next "$next" "$HISTORY_JQ" \
    >> "$dir/history.jsonl" || die "cannot append to $dir/history.jsonl"
  while IFS= read -r account; do
    [ -n "$account" ] || continue
    slug=$(fm_account_usage_slug "$account")
    [ -n "$slug" ] || continue
    path="$dir/snapshots/$slug.json"
    snapshot=$(jq -n --argjson now "$now" --argjson next "$next" --arg account "$account" "$SNAPSHOT_JQ") ||
      die "cannot build the snapshot for $account"
    printf '%s\n' "$snapshot" | atomic_write "$path" || die "cannot write $path"
  done < <(printf '%s\n' "$next" | jq -r '.accounts | keys[]')
  next=$(printf '%s\n' "$next" | jq .) || die 'cannot format latest.json'
  printf '%s\n' "$next" | atomic_write "$dir/latest.json" || die "cannot write $dir/latest.json"
}

plist_safe() {
  case "$1" in *'&'* | *'<'* | *'>'* | *'"'* | *"'"*) return 1 ;; esac
}

render_plist() {
  local bash_bin jq_bin path_env log script p
  bash_bin=$(command -v bash) || die 'bash is not on PATH'
  jq_bin=$(command -v jq) || die 'jq is not on PATH'
  path_env="$(dirname -- "$jq_bin"):$(dirname -- "$bash_bin"):/usr/bin:/bin:/usr/sbin:/sbin"
  script="$SCRIPT_DIR/fm-account-usage-collect.sh"
  log="$HOME/Library/Logs/$LABEL.log"
  for p in "$bash_bin" "$path_env" "$script" "$log" "$HOME"; do
    plist_safe "$p" || die "path cannot be embedded in a property list: $p"
  done
  cat <<XML
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$bash_bin</string>
		<string>$script</string>
		<string>run</string>
	</array>
	<key>EnvironmentVariables</key>
	<dict>
		<key>HOME</key>
		<string>$HOME</string>
		<key>PATH</key>
		<string>$path_env</string>
	</dict>
	<key>StartInterval</key>
	<integer>$INTERVAL</integer>
	<key>RunAtLoad</key>
	<true/>
	<key>ProcessType</key>
	<string>Background</string>
	<key>StandardOutPath</key>
	<string>$log</string>
	<key>StandardErrorPath</key>
	<string>$log</string>
</dict>
</plist>
XML
}

launchagent_install() {
  local agents uid plist out rendered
  [ "$(uname)" = Darwin ] || die 'the LaunchAgent is macOS-only'
  agents="$HOME/Library/LaunchAgents"
  plist="$agents/$LABEL.plist"
  uid=$(id -u)
  rendered=$(render_plist) || exit 1
  mkdir -p "$agents" "$HOME/Library/Logs" || die "cannot create $agents"
  printf '%s\n' "$rendered" | atomic_write "$plist" || die "cannot write $plist"
  launchctl bootout "gui/$uid/$LABEL" >/dev/null 2>&1 || true
  out=$(launchctl bootstrap "gui/$uid" "$plist" 2>&1) || die "launchctl bootstrap refused: ${out:-no diagnostic}"
  printf 'installed %s (every %ss): %s\n' "$LABEL" "$INTERVAL" "$plist"
}

launchagent_uninstall() {
  local plist
  [ "$(uname)" = Darwin ] || die 'the LaunchAgent is macOS-only'
  plist="$HOME/Library/LaunchAgents/$LABEL.plist"
  launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
  rm -f "$plist"
  printf 'removed %s\n' "$LABEL"
}

case "${1:-run}" in
  run) collect ;;
  plist) render_plist ;;
  install) launchagent_install ;;
  uninstall) launchagent_uninstall ;;
  -h | --help) usage ;;
  *) usage >&2; exit 2 ;;
esac
