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
#    "rate_limits":{"five_hour":{"used_percentage":N,"resets_at":E,"changed_at":<epoch>}, ...},
#    "accounts":[{"account":"<label>","since":<epoch>}, ...]}
# Each window carries at most one of two times, in epoch seconds with jq's
# sub-second clock, which fm-account-usage-lib.sh's merge ranks:
#   - changed_at: when this session saw the window's (used_percentage,
#     resets_at) pair change from the pair in its prior capture on the same
#     account, or, with FM_ACCOUNT_USAGE_VENDOR_READ=1 (set by
#     fm-account-usage-fallback.sh for a live vendor response), when it was read;
#   - seen_at: when this session first showed the window with no prior pair to
#     compare (a new session, a new account stretch, or a prior capture that is
#     missing, unreadable, or has no numeric pair for the window), which may be
#     a cached line rather than a new reading.
# A redraw with the same pair on the same account keeps the prior time as it
# was, and none when the prior capture had none (one written before these
# fields), so an idle session redrawing old numbers never looks like a new
# reading. captured_at stays the time of the latest write.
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
# A redraw whose session, account, and limits match the session's existing
# capture, and whose capture is under FM_ACCOUNT_USAGE_REFRESH_SECS (default
# 300) old, writes nothing: readers take captured_at as the reading's age, so
# an unchanged record is still rewritten at least that often.
#
# It never breaks the status line: no output on either stream, exit 0 on every
# path, and nothing written when the input has no usable limits, no safe
# session id, or the folder cannot be written. It runs under macOS /bin/bash 3.2
# as well as newer Bash. A redraw costs one jq call, which parses the input,
# merges the prior capture, and decides whether anything changed, plus one mv
# when it writes.
exec >/dev/null 2>&1
set +e

capture_main() {
  local script_dir dir account now input guess path prior=0 parsed sid action record merged tmp refresh dated vendor
  # cd -P and $PWD give the physical folder without a command substitution.
  script_dir=${BASH_SOURCE[0]%/*}
  [ "$script_dir" != "${BASH_SOURCE[0]}" ] || script_dir=.
  cd -P -- "$script_dir" 2>/dev/null || return 0
  script_dir=$PWD
  # shellcheck source=bin/fm-account-usage-lib.sh
  . "$script_dir/fm-account-usage-lib.sh" || return 0
  fm_account_usage_label_to account || return 0
  if [ -n "${FM_ACCOUNT_USAGE_DIR:-}" ]; then
    dir=$FM_ACCOUNT_USAGE_DIR
  else
    dir="${script_dir%/bin}/state/account-usage"
  fi
  now=${EPOCHSECONDS:-$(date +%s)}
  case "$now" in '' | *[!0-9]*) return 0 ;; esac
  refresh=${FM_ACCOUNT_USAGE_REFRESH_SECS:-300}
  case "$refresh" in '' | *[!0-9]*) refresh=300 ;; esac
  IFS= read -r -d '' input || [ -n "$input" ] || return 0
  # Only to find the prior capture: jq below re-reads the real session id and
  # merges nothing unless the two agree.
  guess=
  if [[ $input =~ \"session_id\"[[:space:]]*:[[:space:]]*\"([A-Za-z0-9._-]{1,128})\" ]]; then
    guess=${BASH_REMATCH[1]}
  fi
  path=
  [ -z "$guess" ] || path="$dir/captures/$guess.json"
  if [ -n "$path" ] && [ -f "$path" ] && [ ! -L "$path" ] && [ -r "$path" ]; then
    prior=1
  else
    path=/dev/null
  fi
  vendor=false
  [ "${FM_ACCOUNT_USAGE_VENDOR_READ:-}" != 1 ] || vendor=true
  # dated_from($old): date each window against the prior capture $old (or {}),
  # with jq's sub-second clock. See the header for the rule.
  # shellcheck disable=SC2016
  dated='def dated_from($old):
    now as $t
    | (if $old.account == .account then (($old.rate_limits | objects) // {}) else {} end) as $p
    | .rate_limits |= with_entries(.key as $k
        | (($p[$k] | objects | select((.used_percentage | type) == "number"
             and (.resets_at | type) == "number")) // null) as $o
        | .value |= (del(.changed_at, .seen_at)
            | if $vendor then .changed_at = $t
              elif $o == null then .seen_at = $t
              elif $o.used_percentage == .used_percentage and $o.resets_at == .resets_at
              then . + ($o | {changed_at, seen_at} | with_entries(select((.value | type) == "number")))
              else .changed_at = $t end));'
  # Prints the session id, then write, skip, or merge (the guess was wrong),
  # then the record. A missing, unreadable, or invalid prior capture leaves the
  # fresh record intact.
  # The here-string feeds the whole group, so the command substitution holds
  # one simple command and starts jq without an extra shell.
  { parsed=$(jq -r -c --arg account "$account" --argjson now "$now" --arg guess "$guess" \
    --argjson vendor "$vendor" --argjson prior "$prior" --argjson refresh "$refresh" --rawfile previous "$path" "$dated"'
    objects
    | (.session_id | strings | select(test("^[A-Za-z0-9._-]{1,128}$"))) as $sid
    | ((.rate_limits // {}) | objects) as $rl
    | ({five_hour: $rl.five_hour, seven_day: $rl.seven_day}
       | with_entries(select((.value | type) == "object")
           | .value |= {used_percentage, resets_at}
           | select((.value.used_percentage | type) == "number"
                and (.value.resets_at | type) == "number"))) as $w
    | select($w != {})
    | {schema: 1, captured_at: $now, session_id: $sid,
       account: $account, rate_limits: $w,
       accounts: [{account: $account, since: $now}]} as $fresh
    | if $prior == 1 and $sid == $guess then
        ((try ($previous | fromjson | objects) catch {}) // {}) as $old
        | (($old.accounts | arrays | select(length > 0 and all(.[];
             type == "object" and (.account | type) == "string" and (.since | type) == "number")))
           // (if ($old.account | type) == "string" and ($old.captured_at | type) == "number"
               then [{account: $old.account, since: $old.captured_at}] else [] end)) as $stretches
        | ($fresh | dated_from($old) | .accounts = (if $stretches[-1].account == .account then $stretches
                     else $stretches + .accounts end | .[-16:])) as $record
        | (if ($old.captured_at | type) == "number"
              and $now - $old.captured_at >= 0 and $now - $old.captured_at < $refresh
              and ($old | del(.captured_at)) == ($record | del(.captured_at))
           then "skip" else "write" end) as $action
        | $sid, $action, ($record | tojson)
      else
        $sid, (if $sid == $guess then "write" else "merge" end), ($fresh | dated_from({}) | tojson)
      end'); } <<<"$input" || return 0
  [ -n "$parsed" ] || return 0
  sid=${parsed%%$'\n'*}
  parsed=${parsed#*$'\n'}
  action=${parsed%%$'\n'*}
  record=${parsed#*$'\n'}
  [ -n "$sid" ] && [ "$record" != "$parsed" ] || return 0
  [ "$action" != skip ] || return 0
  [ -d "$dir/captures" ] || mkdir -p "$dir/captures" || return 0
  path="$dir/captures/$sid.json"
  if [ "$action" = merge ] && [ -f "$path" ] && [ ! -L "$path" ]; then
    # The guessed id missed: merge the prior capture as a second step.
    merged=$(jq -c --argjson vendor "$vendor" --rawfile previous "$path" "$dated"'
      ((try ($previous | fromjson | objects) catch {}) // {}) as $old
      | dated_from($old)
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
