#!/usr/bin/env bash
# fm-account-usage.sh - print each Claude account's captured usage, one line
# per account.
#
# Usage: fm-account-usage.sh [--help]
#
# Each line names the account (config/claude-accounts' label: `ordinary`, a
# Claude config folder, or an op:// reference) and shows its five-hour and
# weekly used percent, each window's reset in local time, and how long ago a
# session last reported it:
#   op://firstmate/claude-account-2/credential  5h 36% (resets 02:10 UTC)  week 45% (resets Sun 23:00 UTC)  read 4m ago
# A window with no current reading prints `-`; an account with neither prints
# `no current reading`. It computes the same merge the collector does
# (fm-account-usage-lib.sh) from the latest record and any newer captures, so
# it is current even between collector runs, and it writes nothing.
set -u

SCRIPT_DIR=$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
# shellcheck source=bin/fm-account-usage-lib.sh
. "$SCRIPT_DIR/fm-account-usage-lib.sh"

case "${1:-}" in
  -h | --help) sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//'; exit 0 ;;
  '') ;;
  *) printf 'usage: fm-account-usage.sh [--help]\n' >&2; exit 2 ;;
esac

command -v jq >/dev/null 2>&1 || { echo 'fm-account-usage: jq is not on PATH' >&2; exit 1; }
dir=$(fm_account_usage_dir) || exit 1
now=$(date +%s)
merged=$(fm_account_usage_merge "$dir" "$now") || { echo 'fm-account-usage: cannot read the captured readings' >&2; exit 1; }

# shellcheck disable=SC2016
printf '%s\n' "$merged" | jq -r --argjson now "$now" '
def ago: ($now - .) as $s
  | if $s < 60 then "\($s)s" elif $s < 3600 then "\($s / 60 | floor)m"
    elif $s < 86400 then "\($s / 3600 | floor)h\($s % 3600 / 60 | floor)m"
    else "\($s / 86400 | floor)d\($s % 86400 / 3600 | floor)h" end;
def pct: if . == (. | floor) then "\(.)%" else "\(. * 10 | round / 10)%" end;
def win($name; $fmt):
  if . == null then "\($name) -"
  else "\($name) \(.used | pct) (resets \(.resets_at | strflocaltime($fmt)))" end;
if (.accounts | length) == 0 then "no Claude usage captured yet"
else .accounts | to_entries[] | .key as $a | .value as $w
  | if ($w | length) == 0 then "\($a)  no current reading"
    else "\($a)  \($w.five_hour | win("5h"; "%H:%M %Z"))  \($w.seven_day | win("week"; "%a %d %b %H:%M %Z"))  read \([$w[].captured_at] | max | ago) ago"
    end
end'
