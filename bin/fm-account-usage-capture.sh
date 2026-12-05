#!/usr/bin/env bash
# fm-account-usage-capture.sh - record a Claude session's usage limits from its
# status-line input.
#
# Usage: <status-line JSON> | fm-account-usage-capture.sh
#
# Called by the global Claude status-line command with the same JSON on stdin
# that Claude Code hands the status line. When that JSON carries
# rate_limits.five_hour and/or rate_limits.seven_day (used_percentage and
# resets_at), it writes <folder>/captures/<session id>.json atomically:
#   {"schema":1,"captured_at":<epoch>,"session_id":"...","account":"<label>",
#    "rate_limits":{"five_hour":{"used_percentage":N,"resets_at":E}, ...}}
# The folder and the account label come from fm-account-usage-lib.sh: the label
# is FM_CLAUDE_ACCOUNT (an op:// reference that bin/fm-claude-token-launch.sh
# exports; never a token), else a non-default CLAUDE_CONFIG_DIR, else
# `ordinary`. An FM_CLAUDE_ACCOUNT that is not a single op:// reference makes
# the capture skip rather than record under a wrong name.
#
# It never breaks the status line: no output on either stream, exit 0 on every
# path, and nothing written when the input has no usable limits, no safe
# session id, or the folder cannot be written. It runs under macOS /bin/bash 3.2
# as well as newer Bash, and costs one jq call.
exec >/dev/null 2>&1
set +e

capture_main() {
  local script_dir dir account now parsed sid record tmp
  script_dir=$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || return 0
  # shellcheck source=bin/fm-account-usage-lib.sh
  . "$script_dir/fm-account-usage-lib.sh" || return 0
  account=$(fm_account_usage_label) || return 0
  dir=$(fm_account_usage_dir) || return 0
  now=${EPOCHSECONDS:-$(date +%s)}
  case "$now" in '' | *[!0-9]*) return 0 ;; esac
  parsed=$(jq -r -c --arg account "$account" --argjson now "$now" '
    objects
    | (.session_id | strings | select(test("^[A-Za-z0-9._-]{1,128}$"))) as $sid
    | ((.rate_limits // {}) | objects) as $rl
    | ({five_hour: $rl.five_hour, seven_day: $rl.seven_day}
       | with_entries(select((.value | type) == "object")
           | .value |= {used_percentage, resets_at}
           | select((.value.used_percentage | type) == "number"
                and (.value.resets_at | type) == "number"))) as $w
    | select($w != {})
    | $sid, ({schema: 1, captured_at: $now, session_id: $sid,
              account: $account, rate_limits: $w} | tojson)') || return 0
  [ -n "$parsed" ] || return 0
  sid=${parsed%%$'\n'*}
  record=${parsed#*$'\n'}
  [ -n "$sid" ] && [ "$record" != "$parsed" ] || return 0
  mkdir -p "$dir/captures" || return 0
  tmp="$dir/captures/.$sid.json.$$"
  if printf '%s\n' "$record" > "$tmp" && mv -f "$tmp" "$dir/captures/$sid.json"; then
    return 0
  fi
  rm -f "$tmp"
  return 0
}

capture_main
exit 0
