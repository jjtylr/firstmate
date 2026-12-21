# shellcheck shell=bash
# fm-claude-limits-lib.sh - the read side of the Claude limits gate: the pure
# decision over account readings. It never writes a file and never calls
# quota-axi; bin/fm-claude-limits.sh owns measuring, the gate file, and when
# it is read. Usage: . bin/fm-claude-limits-lib.sh
#
# The line is FM_CLAUDE_LIMITS_LINE percent of the week left (default 15).
# Under the line means strictly less than it, so exactly 15 is not low. Only
# the account-wide scope counts: all_models, else all_products; model and
# product scopes are ignored.
#
# fm_claude_limits_readings <now-epoch>
# Reads a `claude-account-quota:` block (bin/fm-claude-account-quota.sh) on
# stdin and prints a JSON array with one reading per account, in report order:
#   {account, remaining, resetsAt, read_at, error}
# remaining is the account-wide effectivePercentRemaining (null when absent);
# resetsAt is that row's UTC reset time (null when `-`); read_at is <now-epoch>;
# error joins the account's uncertainty rows, or names a missing account-wide
# scope, and is null for a clean reading. A block that says quota-axi is not
# installed gives one reading for account `*` carrying that error.
#
# fm_claude_limits_decide <readings-json> <previous-accounts-json> <now-epoch>
# Prints one JSON object {state, why, reset, best}. Each reading may carry
# eligible: true when its sign-in check (fm_worker_account_check) passed, false
# when it failed, and null or absent when the check did not finish. A reading
# with eligible false is left out: an account that cannot launch cannot be the
# roomier. <previous-accounts-json> is the accounts array of the last gate
# file ([] when none); its resetsAt for an account is that account's last
# known reset. Rules, in order:
#   - No launch-eligible reading: unknown.
#   - A reading counts as measured when it is eligible, has no error, has a
#     numeric remaining, was taken within FM_CLAUDE_LIMITS_FRESH_SECONDS (1800)
#     of now, and was not taken before its account's last known reset that has
#     already passed.
#   - ok when any measured reading is at or above the line; best is the
#     highest measured remaining.
#   - Otherwise unknown when any counted reading is not measured; why names the
#     first such account and its reason.
#   - Otherwise every counted account is measured under the line: low when each
#     carries a reset time and the earliest of them is still in the future,
#     with reset that earliest time (UTC) and best the highest remaining;
#     unknown when a reset is missing, malformed, or already past.
# why is empty except for unknown; reset and best are null where they do not
# apply.
#
# fm_claude_limits_gate <state-dir> <config-dir> [<now-epoch>]
# Reads <state-dir>/claude-limits.json, the gate file bin/fm-claude-limits.sh
# tick writes, and prints one line: `go` (the gate reads ok), `low <reset UTC
# time>`, or `unknown <why>`. It always returns 0. Unknown fails open: a caller
# starts work exactly as it would without a gate. The gate reads unknown when
# the home declares no config/claude-accounts, when the file is missing, empty,
# or not a JSON object, when its checked_at is older than
# FM_CLAUDE_LIMITS_STALE_SECONDS (7200, so a dead tick never stops builds for
# ever), when it records unknown, and when a low file's reset has passed or is
# missing. <now-epoch> defaults to FM_CLAUDE_LIMITS_NOW, else the clock.
#
# fm_claude_limits_best <state-dir>
# Prints the gate file's best (the highest remaining percentage measured on a
# launch-eligible account), or `?` when the file has none. It reads only that
# file, for a message that names how much the roomier account has left.
#
# fm_claude_limits_account_low <state-dir> <config-dir> <account> [<now-epoch>]
# Succeeds and prints `<remaining> <reset UTC time>` when the gate file's
# reading of that one account, named as config/claude-accounts names it, is
# under the line and its reset is still ahead. It fails for an account at or
# above the line, and, like the gate, for a home with no list, a stale file, or
# a reading that cannot be trusted, so an unknown reading never stops a start.
#
# fm_claude_limits_central <UTC time>
# Prints that time as Central clock time for Josh, as `Sun 13 Dec, 5:00 PM
# Central` (America/Chicago, daylight saving included), or the UTC time itself
# when it cannot be read.

FM_CLAUDE_LIMITS_LINE=${FM_CLAUDE_LIMITS_LINE:-15}
FM_CLAUDE_LIMITS_FRESH_SECONDS=1800
FM_CLAUDE_LIMITS_STALE_SECONDS=${FM_CLAUDE_LIMITS_STALE_SECONDS:-7200}

fm_claude_limits_readings() {
  local now=$1
  awk '
    BEGIN { FS = "  " }
    /^  error: / { sub(/^  error: /, ""); printf "*\terror\t%s\n", $0; next }
    /^  row: / {
      account = substr($2, 6)
      rest = ""
      for (i = 3; i <= NF; i++) rest = rest (i > 3 ? "  " : "") $i
      if (index(rest, "uncertainty: ") > 0) {
        sub(/^.*uncertainty: /, "", rest); printf "%s\terror\t%s\n", account, rest; next
      }
      scope = ""; remaining = ""; reset = ""
      for (i = 3; i <= NF; i++) {
        if ($i ~ /^scope=/) scope = substr($i, 7)
        else if ($i ~ /^remaining=/) { remaining = substr($i, 11); sub(/%$/, "", remaining) }
        else if ($i ~ /^resetsAt=/) reset = substr($i, 10)
      }
      printf "%s\tscope\t%s\t%s\t%s\n", account, scope, remaining, reset
    }
  ' | jq -R -s --argjson now "$now" '
    [split("\n")[] | select(length > 0) | split("\t")] as $lines |
    reduce $lines[] as $l ([];
      if any(.[]; .account == $l[0]) then . else . + [{account: $l[0], rows: []}] end
      | map(if .account == $l[0] then .rows += [$l] else . end))
    | map(.account as $a | .rows as $rows |
        ([$rows[] | select(.[1] == "error") | .[2]] | join("; ")) as $errors |
        (([$rows[] | select(.[1] == "scope" and .[2] == "all_models")] | first) //
         ([$rows[] | select(.[1] == "scope" and .[2] == "all_products")] | first)) as $wide |
        ($wide[3] // "" | tonumber? // null) as $remaining |
        {account: $a,
         remaining: (if $errors == "" then $remaining else null end),
         resetsAt: (if $wide == null or ($wide[4] // "-") == "-" or ($wide[4] // "") == "" then null else $wide[4] end),
         read_at: $now,
         error: (if $errors != "" then $errors
                 elif $wide == null then "no account-wide quota scope"
                 elif $remaining == null then "no account-wide percentage"
                 else null end)})
  '
}

fm_claude_limits_decide() {
  local readings=$1 previous=$2 now=$3
  jq -cn --argjson r "$readings" --argjson p "$previous" --argjson now "$now" \
    --argjson line "$FM_CLAUDE_LIMITS_LINE" --argjson fresh "$FM_CLAUDE_LIMITS_FRESH_SECONDS" '
    def epoch: if type == "string" then (sub("\\.[0-9]+"; "") | try fromdateiso8601 catch null)
      elif type == "number" then . else null end;
    def last_reset($a): ([$p[]? | select(.account == $a) | .resetsAt | epoch | numbers] | first) // null;
    def problem:
      if .eligible == null then "its sign-in check did not finish"
      elif .error != null then .error
      elif (.remaining | type) != "number" then "no percentage"
      elif (.read_at | type) != "number" or ($now - .read_at) > $fresh then "no reading in the last 30 minutes"
      elif (last_reset(.account) as $l | $l != null and $l <= $now and .read_at < $l) then "no reading since its last reset"
      else null end;
    [$r[] | select(.eligible != false) | . + {problem: problem}] as $counted |
    [$counted[] | select(.problem == null)] as $measured |
    ([$measured[] | .remaining] | max) as $best |
    if ($counted | length) == 0 then
      {state: "unknown", why: "no launch-eligible Claude account", reset: null, best: null}
    elif any($measured[]; .remaining >= $line) then
      {state: "ok", why: "", reset: null, best: $best}
    elif any($counted[]; .problem != null) then
      ([$counted[] | select(.problem != null)] | first) as $u |
      {state: "unknown", why: "\($u.account): \($u.problem)", reset: null, best: null}
    else
      [$measured[] | .resetsAt | epoch] as $resets |
      if any($resets[]; . == null) then
        {state: "unknown", why: "a low reading has no usable reset time", reset: null, best: null}
      elif ($resets | min) <= $now then
        {state: "unknown", why: "the reset has passed with no fresh reading", reset: null, best: null}
      else
        {state: "low", why: "", reset: ($resets | min | todate), best: $best}
      end
    end'
}

fm_claude_limits_gate() {
  local state=$1 config=$2 now=${3:-${FM_CLAUDE_LIMITS_NOW:-}} stale=$FM_CLAUDE_LIMITS_STALE_SECONDS
  [ -n "$now" ] || now=$(date +%s)
  case "$stale" in '' | *[!0-9]*) stale=7200 ;; esac
  if [ ! -e "$config/claude-accounts" ]; then
    printf 'unknown no Claude accounts are declared\n'
    return 0
  fi
  if [ ! -s "$state/claude-limits.json" ]; then
    printf 'unknown no gate file\n'
    return 0
  fi
  local out
  out=$(jq -s -r --argjson now "$now" --argjson stale "$stale" '
    def epoch: if type == "string" then (sub("\\.[0-9]+"; "") | try fromdateiso8601 catch null)
      elif type == "number" then . else null end;
    if length != 1 or (.[0] | type) != "object" then "unknown the gate file is not one JSON object" else .[0] |
    if (.checked_at | type) != "number" then "unknown the gate file has no check time"
    elif ($now - .checked_at) > $stale then "unknown the gate file is stale (no tick for over \($stale / 60 | floor) minutes)"
    elif .state == "ok" then "go"
    elif .state == "low" then
      ((.reset // null) | epoch) as $r |
      if $r == null then "unknown a low gate has no reset time"
      elif $r <= $now then "unknown the reset has passed since the last check"
      else "low \(.reset)" end
    elif .state == "unknown" then "unknown \(.why // "the last reading could not be trusted")"
    else "unknown the gate file has no state" end end
  ' "$state/claude-limits.json" 2>/dev/null) || out='unknown the gate file is not valid JSON'
  printf '%s\n' "$out"
}

fm_claude_limits_account_low() {
  local now=${4:-${FM_CLAUDE_LIMITS_NOW:-}} stale=$FM_CLAUDE_LIMITS_STALE_SECONDS
  [ -n "$now" ] || now=$(date +%s)
  case "$stale" in '' | *[!0-9]*) stale=7200 ;; esac
  [ -e "$2/claude-accounts" ] && [ -s "$1/claude-limits.json" ] || return 1
  jq -er --arg a "$3" --argjson now "$now" --argjson stale "$stale" --argjson line "$FM_CLAUDE_LIMITS_LINE" '
    select((.checked_at | type) == "number" and ($now - .checked_at) <= $stale)
    | [.accounts[]? | select(.account == $a)] | first // empty
    | select(.error == null and (.remaining | type) == "number" and .remaining < $line)
    | select((.resetsAt | strings | sub("\\.[0-9]+"; "") | try fromdateiso8601 catch 0) > $now)
    | "\(.remaining * 10 | round / 10) \(.resetsAt)"' "$1/claude-limits.json" 2>/dev/null
}

fm_claude_limits_best() {
  local out
  out=$(jq -r '.best | if type == "number" then (. * 10 | round / 10 | tostring) else "?" end' "$1/claude-limits.json" 2>/dev/null) || out='?'
  printf '%s\n' "${out:-?}"
}

fm_claude_limits_central() {
  local out
  out=$(TZ=America/Chicago jq -rn --arg t "$1" '$t | sub("\\.[0-9]+"; "") | fromdateiso8601
    | strflocaltime("%a %d %b, %I:%M %p") | sub("^(?<w>[A-Za-z]+) 0"; "\(.w) ") | sub(", 0"; ", ") | . + " Central"' 2>/dev/null) || out=
  printf '%s\n' "${out:-$1}"
}
