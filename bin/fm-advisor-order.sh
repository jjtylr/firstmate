#!/usr/bin/env bash
# fm-advisor-order.sh - the one read of the Lead Advisor's order from the
# Bridge, and the one report back of what a start used (docs/configuration.md
# "Lead Advisor's order").
#
# Usage: fm-advisor-order.sh read
#        fm-advisor-order.sh report <owner/repo#N> <revision or ''> <reason or ''>
#
# READ prints one line of JSON and always exits 0:
#   {"use":"list","revision":N,"specs":["owner/repo#N",...]}  the list to use
#   {"use":"none","reason":"off|none|unread|old"}               today's order
# It asks GET <bridge>/api/work/advisor-order once, waiting at most 5 seconds.
# The switch off gives `off`; on with no list since it was last turned on
# gives `none`; a list set more than 24 hours ago gives `old`; no address, no
# answer in time, any answer but 200, or a body that is not the v1 shape gives
# `unread`. Nothing here ever stops or delays a build beyond that one wait.
#
# REPORT posts {"home","spec","used_revision","reason"} once to
# <bridge>/api/work/advisor-order/picks, waiting at most 5 seconds, never
# retries, prints nothing and always exits 0: it is shown and decides nothing.
#
# The Bridge's address is `url=` in this home's config/bridge-chat (the
# setting bin/fm-bridge-chat.py reads), else in the local root home's; `home`
# is that file's `lead=`, else this home's directory name.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
SECS=5
MAX_AGE=86400

setting() {  # <key>: from this home's config/bridge-chat, else the root home's
  local file root v
  for file in "$CONFIG/bridge-chat" ""; do
    if [ -z "$file" ]; then
      # shellcheck source=bin/fm-wake-lib.sh
      . "$SCRIPT_DIR/fm-wake-lib.sh" 2>/dev/null || return 1
      root=$(fm_firstmate_root_home "$FM_HOME" 2>/dev/null) || return 1
      file=$root/config/bridge-chat
    fi
    v=$(sed -n "s/^[[:space:]]*$1=[[:space:]]*//p" "$file" 2>/dev/null | head -n 1 | sed 's/[[:space:]]*$//')
    [ -z "$v" ] || { printf '%s' "$v"; return 0; }
  done
  return 1
}

bridge() {
  local url
  url=$(setting url) || return 1
  [[ $url =~ ^https?://[^[:space:]/]+(/[^[:space:]]*)?$ ]] || return 1
  printf '%s' "${url%/}"
}

none() { printf '{"use":"none","reason":"%s"}\n' "$1"; exit 0; }

cmd_read() {
  local url body code
  url=$(bridge) || none unread
  body=$(curl -sS -m "$SECS" -H 'Accept: application/json' -w '\n%{http_code}' "$url/api/work/advisor-order" 2>/dev/null) || none unread
  code=${body##*$'\n'}
  [ "$code" = 200 ] || none unread
  printf '%s' "${body%$'\n'*}" | jq -ce --argjson now "$(date +%s)" --argjson max "$MAX_AGE" '
    .data as $d
    | if ($d | type) != "object" or $d.revision != "v1" then error("shape") else . end
    | if $d.switch == "off" then {use: "none", reason: "off"}
      elif $d.switch != "on" then error("shape")
      elif $d.list == null then {use: "none", reason: "none"}
      else $d.list as $l
        | if ($l.revision | type) != "number" or ($l.specs | type) != "array"
             or any($l.specs[]; type != "string" or (test("^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+#[0-9]+$") | not))
          then error("shape") else . end
        | ($l.set_at | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) as $at
        | if $now - $at > $max then {use: "none", reason: "old"}
          else {use: "list", revision: $l.revision, specs: $l.specs} end
      end' 2>/dev/null || none unread
}

cmd_report() {
  local url home rev=$2 reason=$3
  url=$(bridge) || exit 0
  home=$(setting lead) || home=$(basename "$FM_HOME")
  [ -n "$rev" ] || [ -n "$reason" ] || exit 0
  jq -cn --arg h "$home" --arg s "$1" --arg r "$rev" --arg why "$reason" \
    '{home: $h, spec: $s, used_revision: (if $r == "" then null else ($r | tonumber) end),
      reason: (if $r == "" then $why else null end)}' 2>/dev/null |
    curl -sS -m "$SECS" -o /dev/null -X POST -H 'Content-Type: application/json' --data-binary @- \
      "$url/api/work/advisor-order/picks" >/dev/null 2>&1 || true
}

case "${1:-}:$#" in
  read:1) cmd_read ;;
  report:4) cmd_report "$2" "$3" "$4" ;;
  *) sed -n '6,7s/^# \{0,1\}//p' "$0" >&2; exit 2 ;;
esac
