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
#    "rate_limits":{"five_hour":{"used_percentage":N,"resets_at":E}, ...},
#    "accounts":[{"account":"<label>","since":<epoch>}, ...]}
# `accounts` lists stretches in capture order; `since` is the first capture
# time of the stretch. Carry it forward unchanged on the same account, or
# append a stretch on a switch, keeping at most 16 (dropping the oldest).
# For an old capture, seed the first stretch from `account` and `captured_at`
# when available. Readers attributing session usage should use `accounts`
# when present and fall back to `account` with `captured_at` otherwise.
# The folder and the account label come from fm-account-usage-lib.sh: the label
# is FM_CLAUDE_ACCOUNT (an op:// reference that bin/fm-claude-token-launch.sh
# exports; never a token), else a non-default CLAUDE_CONFIG_DIR, else
# `ordinary`. An FM_CLAUDE_ACCOUNT that is not a single op:// reference makes
# the capture skip rather than record under a wrong name.
#
# It never breaks the status line: no output on either stream, exit 0 on every
# path, and nothing written when the input has no usable limits, no safe
# session id, or the folder cannot be written. It runs under macOS /bin/bash 3.2
# as well as newer Bash, and costs one jq call plus one to read a prior file.
exec >/dev/null 2>&1
set +e

capture_main() {
  local script_dir dir account now parsed sid record path merged tmp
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
              account: $account, rate_limits: $w,
              accounts: [{account: $account, since: $now}]} | tojson)') || return 0
  [ -n "$parsed" ] || return 0
  sid=${parsed%%$'\n'*}
  record=${parsed#*$'\n'}
  [ -n "$sid" ] && [ "$record" != "$parsed" ] || return 0
  mkdir -p "$dir/captures" || return 0
  path="$dir/captures/$sid.json"
  if [ -f "$path" ] && [ ! -L "$path" ]; then
    # A missing, unreadable, or invalid prior capture leaves the fresh record intact.
    merged=$(jq -c --rawfile previous "$path" '
      ((try ($previous | fromjson | objects) catch {}) // {}) as $old
      | (($old.accounts | arrays | select(length > 0 and all(.[];
           type == "object" and (.account | type) == "string" and (.since | type) == "number")))
         // (if ($old.account | type) == "string" and ($old.captured_at | type) == "number"
             then [{account: $old.account, since: $old.captured_at}] else [] end)) as $stretches
      | .accounts = (if $stretches[-1].account == .account then $stretches
                     else $stretches + .accounts end | .[-16:])' <<<"$record") && record=$merged
  fi
  tmp="$dir/captures/.$sid.json.$$"
  if printf '%s\n' "$record" > "$tmp" && mv -f "$tmp" "$path"; then
    return 0
  fi
  rm -f "$tmp"
  return 0
}

capture_main
exit 0
