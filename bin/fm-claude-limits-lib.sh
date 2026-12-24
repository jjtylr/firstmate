# shellcheck shell=bash
# fm-claude-limits-lib.sh - the read side of the Claude limits gate: the pure
# decision over account readings. It never writes a file and never calls
# quota-axi; bin/fm-claude-limits.sh owns measuring, the gate file, and when
# it is read. Usage: . bin/fm-claude-limits-lib.sh
#
# The rule: under the standing rule each account's line is its own floor, the
# percentage of the week left the captain sets on the Bridge, and a low reading
# can hold a start; an account with no floor read (fm_claude_limits_floors)
# gets 15. Under the line means strictly less than it, so exactly the floor is
# not low. Only the account-wide scope counts: all_models, else all_products;
# model and product scopes are ignored. The dated exception file
# config/claude-limits-exception, read by fm_claude_limits_rule, sets one line
# for every account while it is in force and wins over the floors; no
# environment variable moves a line, so every process that reads the gate
# applies the same rule at the same clock.
#
# fm_claude_limits_floors <state-dir> <config-dir>
# Prints the last good read of the Bridge's floors that bin/fm-claude-limits.sh
# tick keeps in <state-dir>/claude-limits-floors.json, as {<account entry>:
# <percentage>} for the entries of <config-dir>/claude-accounts, or {} when the
# file is missing or not whole. An entry takes the floor of its account id
# (fm_claude_limits_account_rows) from the file's ids, so another form of the
# same reference still matches; an id two entries share matches neither, and
# an entry with no id match takes the floor of its exact key, else none.
#
# fm_claude_limits_rule <config-dir> [<now-epoch>] [<state-dir>]
# Prints the rule in force at <now-epoch> (default FM_CLAUDE_LIMITS_NOW, else
# the clock) as one JSON object:
#   {version: 1, kind: standing|temporary, from, until, holds, line, floors,
#    standing_line: 15, max_age_seconds: 1800, next_change, next, key, error}
# floors is fm_claude_limits_floors of <state-dir> under the standing rule and
# {} under a temporary one (or with no <state-dir>); an account's line is its
# floor there, else line.
# config/claude-limits-exception is data, read with jq and never sourced or
# run: at most 4096 bytes of `key=value` lines, blank lines and `#` comments,
# with exactly these four keys, each once:
#   from=<UTC time>    until=<UTC time>    (YYYY-MM-DDTHH:MMZ or ...:SSZ)
#   line=<percentage>  (0 to 100, at most one decimal)
#   holds=yes|no       (whether a reading under that line can hold a start)
# The file applies only while from <= now < until, so at until itself the
# standing rule is back; a file whose until has passed is never in force again,
# however late it is installed or the home restarts. The window may be at most
# 31 days. A missing file gives the standing rule with error null; a file that
# breaks any rule above (a missing, repeated or unknown key, a malformed value,
# until not after from, a longer window, a larger file) gives the standing rule
# with error naming the first fault from a fixed set of sentences, never any
# of the file's text. kind is temporary only
# while the file is in force; from, until (UTC) and line, holds then come from
# the file, and are null, null, 15, true otherwise. next_change is the next
# boundary still ahead (a valid file's from or until), else null, and next is
# the rule that takes effect there, as {kind, from, until, holds, line, key}
# (the temporary rule before from, the standing rule before until), else null.
# key is a decision key, not a revision of the record: the canonical string of
# the fields that decide (`standing:15`, `standing:15:floors-<checksum of the
# floors>` when any floor is not 15, or
# `temporary:<line>:<yes|no>:<from>:<until>`), the same for any two rules that
# judge every reading alike, so a reader can tell whether a gate file was
# decided under the rule in force now; next_change, next and error never
# change it.
#
# fm_claude_limits_readings <now-epoch>
# Reads a `claude-account-quota:` block (bin/fm-claude-account-quota.sh) on
# stdin and prints a JSON array with one reading per account, in report order:
#   {account, remaining, resetsAt, read_at, error}
# remaining is the account-wide effectivePercentRemaining (null when absent);
# resetsAt is that row's UTC reset time (null when `-`); read_at is when the
# provider snapshot was taken, the row's observedAt (bin/fm-account-quota-lib.sh)
# as epoch seconds, else <now-epoch>, and never later than <now-epoch>, so the
# age every reader judges is the reading's own age;
# error joins the account's uncertainty rows, or names a missing account-wide
# scope, and is null for a clean reading. A reading that contradicts itself (two
# different percentages for the chosen scope, or one outside 0 to 100) gets an
# error starting `contradictory:`. remaining is null whenever error is set. A block that says quota-axi is not
# installed gives one reading for account `*` carrying that error.
#
# fm_claude_limits_decide <readings-json> <previous-accounts-json> <now-epoch> [<rule-json>]
# Prints one JSON object {state, why, reset, best}. <rule-json> is
# fm_claude_limits_rule's object (default: the standing rule); the line below
# is each account's line, and while its holds is false nothing is low: the
# state is ok when any reading is measured, otherwise unknown as below. Each reading may carry
# eligible: true when its sign-in check (fm_worker_account_check) passed, false
# when it failed, and null or absent when the check did not finish. A reading
# with eligible false is left out: an account that cannot launch cannot be the
# roomier. <previous-accounts-json> is the accounts array of the last gate
# file ([] when none); its resetsAt for an account is that account's last
# known reset. Rules, in order:
#   - No launch-eligible reading: unknown.
#   - A reading counts as measured when it is eligible, has no error, has a
#     numeric remaining, was taken within the rule's max_age_seconds (1800) of
#     now, and was not taken before its account's last known reset that has
#     already passed.
#   - ok when any measured reading is at or above its line, or any reading is
#     measured while the rule's holds is false; best is the highest measured
#     remaining.
#   - Otherwise unknown when any counted reading is not measured; why names the
#     first such account and its reason.
#   - Otherwise every counted account is measured under its line: low when each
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
# missing. The gate does not trust a recorded state, and decides again with
# fm_claude_limits_decide over the file's own accounts (which also serve as the
# last known resets) under the rule in force, at the same clock, in two cases:
# when the file's rule key (rule.key, else rule_key; a file with neither,
# written before dated rules, counts as `standing:15`) is not the key of the
# rule in force now (a floor changed on the Bridge included), so a start one
# second after a rule boundary already gets the new rule's answer; and whenever the file records low, so a low reading
# holds only while it is still within max_age_seconds of now, exactly as long
# as the decision and fm_claude_limits_account_low count it, however long ago
# the tick last ran. <now-epoch> defaults to FM_CLAUDE_LIMITS_NOW, else the
# clock.
#
# fm_claude_limits_best <state-dir>
# Prints the gate file's best (the highest remaining percentage measured on a
# launch-eligible account), or `?` when the file has none. It reads only that
# file, for a message that names how much the roomier account has left.
#
# fm_claude_limits_account_low <state-dir> <config-dir> <account> [<now-epoch>]
# Succeeds and prints `<remaining> <reset UTC time>` when the rule in force
# lets a low reading hold and the gate file's reading of that one account,
# named as config/claude-accounts names it, has fresh evidence at <now-epoch>
# (fm_claude_limits_evidence: its sign-in check passed, it is clean and
# numeric, taken within the rule's max_age_seconds of now and not before its
# last passed reset), is under that account's line, and its reset is still
# ahead. It fails while the rule's holds is false, for an account at or above
# its line, and, like the gate, for a home with no list, a stale file, or any
# evidence but fresh (an unfinished or failed sign-in check included: a failed
# one is the sign-in check's own refusal at launch, never a low wait), so an
# unknown reading never stops a start. It judges only that one account, never
# the fleet's best.
#
# fm_claude_limits_line <config-dir> [<now-epoch>] [<state-dir> <account>]
# Prints the line of the rule in force (as fm_claude_limits_rule gives it), or
# with <state-dir> and <account> (named as config/claude-accounts names it) that
# account's own line, for a message that names it.
#
# fm_claude_limits_account_rows <config-dir>
# Prints `<id> TAB <entry>` for each entry of config/claude-accounts that has a
# safe id (letters, digits, dots and dashes): a plain name is its own id, an
# op://<vault>/<item>/<field> reference takes its item name, so the reference
# never leaves the home, and a folder path takes its last component. An id two
# entries share is printed for both; callers that name an account drop it.
#
# fm_claude_limits_evidence <accounts-json> <previous-accounts-json> <now-epoch> <rule-json> <config-dir>
# Prints the accounts array with three fields added to each reading, for the
# published gate file (docs/configuration.md "Bridge contract"):
#   id           the account's safe id (fm_claude_limits_account_rows), null
#                when it has none or shares it with another entry;
#   observed_at  read_at as a UTC time, null when there is none;
#   evidence     what the reading is worth at <now-epoch>, the first that fits:
#     ineligible     its sign-in check failed (eligible false);
#     rate-limited   the provider rate-limited the read;
#     contradictory  the reading contradicts itself (readings `contradictory:`);
#     stale          quota-axi said the reading is old;
#     missing        no quota-axi, no usage reading, no quota row, or no
#                    account-wide scope or percentage;
#     error          any other error;
#     unchecked      its sign-in check did not finish (eligible null);
#     missing        no percentage;
#     stale          read more than the rule's max_age_seconds ago, or before
#                    its account's last reset that has passed;
#     fresh          otherwise: a measured reading fm_claude_limits_decide counts.
# Only fresh evidence is a measurement; every other class means unknown, never
# zero.
#
# fm_claude_limits_central <UTC time>
# Prints that time as Central clock time for Josh, as `Sun 13 Dec, 5:00 PM
# Central` (America/Chicago, daylight saving included), or the UTC time itself
# when it cannot be read.

FM_CLAUDE_LIMITS_STANDING_LINE=15
FM_CLAUDE_LIMITS_STALE_SECONDS=${FM_CLAUDE_LIMITS_STALE_SECONDS:-7200}
FM_CLAUDE_LIMITS_STANDING_RULE='{"version":1,"kind":"standing","from":null,"until":null,"holds":true,"line":15,"standing_line":15,"max_age_seconds":1800,"next_change":null,"next":null,"key":"standing:15","error":null}'

# FM_CLAUDE_LIMITS_EVIDENCE_JQ: the jq definitions behind evidence (see
# fm_claude_limits_evidence), over $p (the last known accounts), $now and $rule,
# shared by the published evidence and fm_claude_limits_account_low so a picked
# account holds only on the evidence the fleet and the Bridge count as fresh.
# shellcheck disable=SC2016 # jq variables, not shell ones.
FM_CLAUDE_LIMITS_EVIDENCE_JQ='
    def epoch: if type == "string" then (sub("\\.[0-9]+"; "") | try fromdateiso8601 catch null)
      elif type == "number" then . else null end;
    def last_reset($a): ([$p[]? | select(.account == $a) | .resetsAt | epoch | numbers] | first) // null;
    def evidence:
      (.error // null) as $e |
      if .eligible == false then "ineligible"
      elif $e != null then
        ($e | tostring) as $t |
        if ($t | test("rate.?limit"; "i")) then "rate-limited"
        elif ($t | startswith("contradictory")) then "contradictory"
        elif ($t | test("reading is .* old")) then "stale"
        elif ($t | test("not installed|no usage reading|quota row|no applicable quota scope|no account-wide")) then "missing"
        else "error" end
      elif .eligible == null then "unchecked"
      elif (.remaining | type) != "number" then "missing"
      elif (.read_at | type) != "number" or ($now - .read_at) > $rule.max_age_seconds then "stale"
      elif (last_reset(.account) as $l | $l != null and $l <= $now and .read_at < $l) then "stale"
      else "fresh" end;'

fm_claude_limits_floors() {
  local out rows
  rows=$(fm_claude_limits_account_rows "$2" | jq -Rsc '[split("\n")[] | select(length > 0) | split("\t") | {id: .[0], entry: .[1]}]') || rows='[]'
  out=$(jq -c --argjson rows "$rows" '
    def good: type == "object" and all(.[]; type == "number" and . >= 0 and . <= 100);
    if (.floors | good) and ((.ids // {}) | good) then
      (.ids // {}) as $ids | .floors as $keys |
      [$rows[] | .id as $id | .entry as $e
        | (if ([$rows[] | select(.id == $id)] | length) == 1 then $ids[$id] else null end) // $keys[$e]
        | select(. != null) | {($e): .}] | add // {}
    else {} end' "$1/claude-limits-floors.json" 2>/dev/null) || out=
  [ -n "$out" ] || out='{}'
  printf '%s\n' "$out"
}

fm_claude_limits_rule() {
  local config=$1 now=${2:-${FM_CLAUDE_LIMITS_NOW:-}} file text=null size fault='' floors='{}' sum=''
  [ -n "$now" ] || now=$(date +%s)
  if [ -n "${3:-}" ]; then
    floors=$(fm_claude_limits_floors "$3" "$config")
    sum=$(printf '%s' "$floors" | jq -cS . | cksum | awk '{print $1}')
  fi
  file="$config/claude-limits-exception"
  # fault is one of a fixed set of diagnostics, kept apart from the file's text,
  # so nothing the file holds can ever become the published error.
  if [ -e "$file" ] || [ -L "$file" ]; then
    if [ ! -f "$file" ] || [ ! -r "$file" ]; then
      fault='the exception file is not a readable file'
    else
      size=$(wc -c < "$file" 2>/dev/null | tr -d ' ')
      case "$size" in
        '' | *[!0-9]*) fault='the exception file could not be read' ;;
        *) if [ "$size" -gt 4096 ]; then
             fault='the exception file is over 4096 bytes'
           else
             text=$(jq -Rs . "$file" 2>/dev/null) || { text=null; fault='the exception file could not be read'; }
           fi ;;
      esac
    fi
  fi
  jq -cn --argjson text "$text" --arg fault "$fault" --argjson now "$now" --argjson floors "$floors" --arg sum "$sum" \
    --argjson standing "$FM_CLAUDE_LIMITS_STANDING_RULE" '
    ($standing + {floors: $floors}
      + (if all($floors[]; . == 15) then {} else {key: "standing:15:floors-\($sum)"} end)) as $standing |
    def when: if test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(:[0-9]{2})?Z$") | not then null
      else (if length == 17 then sub("Z$"; ":00Z") else . end) as $n
        | ($n | try fromdateiso8601 catch null) as $e
        | if $e != null and ($e | todate) == $n then $e else null end end;
    def fault($why): $standing + {error: $why};
    if $fault != "" then fault($fault)
    elif $text == null then $standing
    else
      [$text | split("\n")[] | sub("\r$"; "") | sub("^[ \t]+"; "") | sub("[ \t]+$"; "")
        | select(length > 0 and (startswith("#") | not))] as $lines |
      [$lines[] | (capture("^(?<k>[a-z_]+)[ \t]*=[ \t]*(?<v>[^ \t=]*)$") // {bad: true})] as $kv |
      ([$kv[] | .k | strings]) as $keys |
      ([$kv[] | select(.k != null) | {(.k): .v}] | add // {}) as $f |
      ($f.from // "" | when) as $from | ($f.until // "" | when) as $until |
      if any($kv[]; .bad) then fault("a line is not key=value")
      elif any($keys[]; IN("from", "until", "line", "holds") | not)
        then fault("a key is not from, until, line or holds")
      elif ($keys | length) != ($keys | unique | length) then fault("a key is repeated")
      elif (["from", "until", "line", "holds"] - $keys | length) > 0
        then fault("missing key \((["from", "until", "line", "holds"] - $keys) | first)")
      elif $from == null then fault("from is not a UTC time")
      elif $until == null then fault("until is not a UTC time")
      elif ($f.line | test("^(100(\\.0)?|[0-9]{1,2}(\\.[0-9])?)$") | not) then fault("line is not a percentage from 0 to 100")
      elif ($f.holds | IN("yes", "no") | not) then fault("holds is not yes or no")
      elif $until <= $from then fault("until is not after from")
      elif ($until - $from) > 31 * 86400 then fault("the window is longer than 31 days")
      else
        ($f.line | tonumber) as $line |
        {kind: "temporary", from: ($from | todate), until: ($until | todate),
          holds: ($f.holds == "yes"), line: $line, floors: {},
          key: "temporary:\($line):\($f.holds):\($from | todate):\($until | todate)"} as $temporary |
        ($standing | {kind, from, until, holds, line, key}) as $back |
        if $now < $from then $standing + {next_change: ($from | todate), next: ($temporary | del(.floors))}
        elif $now >= $until then $standing
        else $standing + $temporary + {next_change: ($until | todate), next: $back} end
      end
    end'
}

fm_claude_limits_line() {
  local out
  out=$(fm_claude_limits_rule "$1" "${2:-}" "${3:-}" | jq -r --arg a "${4:-}" '(.floors // {})[$a] // .line') || out=
  printf '%s\n' "${out:-$FM_CLAUDE_LIMITS_STANDING_LINE}"
}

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
      scope = ""; remaining = ""; reset = ""; observed = ""
      for (i = 3; i <= NF; i++) {
        if ($i ~ /^scope=/) scope = substr($i, 7)
        else if ($i ~ /^remaining=/) { remaining = substr($i, 11); sub(/%$/, "", remaining) }
        else if ($i ~ /^observedAt=/) observed = substr($i, 12)
        else if ($i ~ /^resetsAt=/) reset = substr($i, 10)
      }
      printf "%s\tscope\t%s\t%s\t%s\t%s\n", account, scope, remaining, reset, observed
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
        ([$rows[] | select(.[1] == "scope" and .[2] == $wide[2]) | .[3]] | unique | length) as $versions |
        (if $errors != "" then $errors
         elif $wide == null then "no account-wide quota scope"
         elif $versions > 1 then "contradictory: two different \($wide[2]) readings"
         elif $remaining == null then "no account-wide percentage"
         elif $remaining < 0 or $remaining > 100 then "contradictory: \($wide[3])% is outside 0 to 100"
         else null end) as $error |
        {account: $a,
         remaining: (if $error == null then $remaining else null end),
         resetsAt: (if $wide == null or ($wide[4] // "-") == "-" or ($wide[4] // "") == "" then null else $wide[4] end),
         read_at: (($wide[5] // "") | try fromdateiso8601 catch null
           | if . == null or . > $now then $now else . end),
         error: $error})
  '
}

fm_claude_limits_decide() {
  local readings=$1 previous=$2 now=$3 rule=${4:-$FM_CLAUDE_LIMITS_STANDING_RULE}
  jq -cn --argjson r "$readings" --argjson p "$previous" --argjson now "$now" --argjson rule "$rule" '
    ($rule.line | numbers) as $line | ($rule.max_age_seconds | numbers) as $fresh |
    def line_of($a): (($rule.floors // {})[$a] | numbers) // $line;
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
    elif any($measured[]; .remaining >= line_of(.account)) or ($rule.holds == false and ($measured | length) > 0) then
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
  local out rule key accounts
  rule=$(fm_claude_limits_rule "$config" "$now" "$state") || rule=$FM_CLAUDE_LIMITS_STANDING_RULE
  key=$(jq -r '.key' <<< "$rule")
  out=$(jq -s -r --argjson now "$now" --argjson stale "$stale" --arg key "$key" '
    def epoch: if type == "string" then (sub("\\.[0-9]+"; "") | try fromdateiso8601 catch null)
      elif type == "number" then . else null end;
    if length != 1 or (.[0] | type) != "object" then "unknown the gate file is not one JSON object" else .[0] |
    if (.checked_at | type) != "number" then "unknown the gate file has no check time"
    elif ($now - .checked_at) > $stale then "unknown the gate file is stale (no tick for over \($stale / 60 | floor) minutes)"
    elif ((.rule | objects | .key) // .rule_key // "standing:15") != $key then "redecide"
    elif .state == "ok" then "go"
    elif .state == "low" then
      ((.reset // null) | epoch) as $r |
      if $r == null then "unknown a low gate has no reset time"
      elif $r <= $now then "unknown the reset has passed since the last check"
      else "redecide" end
    elif .state == "unknown" then "unknown \(.why // "the last reading could not be trusted")"
    else "unknown the gate file has no state" end end
  ' "$state/claude-limits.json" 2>/dev/null) || out='unknown the gate file is not valid JSON'
  if [ "$out" = redecide ]; then
    accounts=$(jq -c '.accounts | if type == "array" then [.[] | objects] else [] end' "$state/claude-limits.json" 2>/dev/null) || accounts='[]'
    out=$(fm_claude_limits_decide "$accounts" "$accounts" "$now" "$rule" | jq -r '
      if .state == "ok" then "go"
      elif .state == "low" then "low \(.reset)"
      else "unknown \(.why)" end' 2>/dev/null) || out='unknown the gate file could not be judged under the rule in force'
  fi
  printf '%s\n' "$out"
}

fm_claude_limits_account_low() {
  local now=${4:-${FM_CLAUDE_LIMITS_NOW:-}} stale=$FM_CLAUDE_LIMITS_STALE_SECONDS rule
  [ -n "$now" ] || now=$(date +%s)
  case "$stale" in '' | *[!0-9]*) stale=7200 ;; esac
  [ -e "$2/claude-accounts" ] && [ -s "$1/claude-limits.json" ] || return 1
  rule=$(fm_claude_limits_rule "$2" "$now" "$1") || return 1
  jq -er --arg a "$3" --argjson now "$now" --argjson stale "$stale" --argjson rule "$rule" '
    select($rule.holds == true)
    | select((.checked_at | type) == "number" and ($now - .checked_at) <= $stale)
    | (.accounts | if type == "array" then [.[] | objects] else [] end) as $p
    | '"$FM_CLAUDE_LIMITS_EVIDENCE_JQ"'
    [$p[] | select(.account == $a)] | first // empty
    | select(evidence == "fresh" and .remaining < ((($rule.floors // {})[$a] | numbers) // $rule.line))
    | select((.resetsAt | epoch) as $r | $r != null and $r > $now)
    | "\(.remaining * 10 | round / 10) \(.resetsAt)"' "$1/claude-limits.json" 2>/dev/null
}

fm_claude_limits_account_rows() {
  local list="$1/claude-accounts" line entry id rest
  [ -f "$list" ] && [ -r "$list" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    entry=${line#default }
    id=''
    case "$entry" in
      '') continue ;;
      op://*) rest=${entry#op://}; case "$rest" in */*) rest=${rest#*/}; id=${rest%%/*} ;; esac ;;
      /*) rest=${entry%/}; id=${rest##*/} ;;
      *) id=$entry ;;
    esac
    [[ $id =~ ^[A-Za-z0-9.-]+$ ]] && printf '%s\t%s\n' "$id" "$entry"
  done < "$list"
}

fm_claude_limits_evidence() {
  local ids
  ids=$(fm_claude_limits_account_rows "$5" | jq -Rsc '
    [split("\n")[] | select(length > 0) | split("\t") | {id: .[0], entry: .[1]}] as $rows
    | reduce $rows[] as $r ({}; .[$r.entry] = (if ([$rows[] | select(.id == $r.id)] | length) == 1 then $r.id else null end))') || ids='{}'
  jq -c --argjson p "$2" --argjson now "$3" --argjson rule "$4" --argjson ids "$ids" "$FM_CLAUDE_LIMITS_EVIDENCE_JQ"'
    [.[]? | objects | . + {id: (if (.account | type) == "string" then $ids[.account] // null else null end),
      observed_at: (.read_at | if type == "number" then todate else null end),
      evidence: evidence}]' <<< "$1"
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
