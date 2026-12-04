#!/usr/bin/env bash
# Internal read-only enrichment for bin/fm-wake-drain.sh (no arguments).
# Reads the deduped main-owned wake rows on stdin. Only structured task keys
# and recorded endpoint bindings identify tasks; payload prose never does.
# The drain bounds the entire invocation and discards partial output on error.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-line-cap-lib.sh
. "$SCRIPT_DIR/fm-line-cap-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"

DATA=${FM_DATA_OVERRIDE:-$FM_HOME/data}
export FM_CREW_STATE_NO_FORGE=1 FM_CREW_STATE_NM_TIMEOUT=1 FM_BACKLOG_ROW_TIMEOUT_SECS=1
unset FM_CREW_STATE_META_OVERRIDE FM_CREW_STATE_STATUS_OVERRIDE

# Replace layout controls in record data, then clip each field independently
# so a long state detail cannot crowd out the stored PR or work-list row.
compact_field() {
  local text=$1 limit=$2
  text=${text//$'\r'/ }
  text=${text//$'\n'/ }
  text=${text//$'\t'/ }
  fm_cap_line "$text" "$limit"
}

packet='WAKE PACKET (current local task context):'
count=0
while IFS=$'\t' read -r _epoch seq kind key _payload; do
  case "$kind:$key" in
    signal:*) id=$key ;;
    stale:*)
      meta=$(fm_backend_meta_for_window "$key" "$STATE") || continue
      id=${meta##*/}; id=${id%.meta}.status
      ;;
    check:open-decision:*|check:captain-hold-due:*)
      id=${key#*:}; id=${id%%:*}.status
      ;;
    check:pr-follow:*) id=${key#pr-follow:}.status ;;
    *) continue ;;
  esac
  fm_wake_status_key_map "$id" || continue
  id=${FM_WAKE_STATUS_KEY%.status}
  meta="$STATE/$id.meta"
  [ -f "$meta" ] && [ -r "$meta" ] && [ ! -L "$meta" ] || continue
  [ "$(fm_meta_get "$meta" kind)" != secondmate ] || continue
  [ -z "$(fm_meta_get "$meta" remote_host)" ] || continue
  if [ "$count" -ge 8 ]; then
    packet="$packet"$'\n''(more context omitted)'
    break
  fi

  crew=$("$SCRIPT_DIR/fm-crew-state.sh" "$id" </dev/null) || exit 1
  case "$crew" in 'state: '* ) ;; *) exit 1 ;; esac
  pr='not recorded'
  if fm_pr_metadata_identity_parse "$meta"; then pr=$FM_PR_META_URL; fi
  if row=$(fm_backlog_row_show "$DATA" "$id" </dev/null); then
    row=$(printf '%s\n' "$row" | awk '/^  (title|state|held|blocked): / { sep = (n++ ? "; " : ""); sub(/^  /, ""); printf "%s%s", sep, $0 } END { if (!n) exit 1 }') || exit 1
  else
    case "$row" in *$'\n'"code: NOT_FOUND"|"code: NOT_FOUND") row='no row recorded' ;; *) exit 1 ;; esac
  fi
  line="row $seq $id: $(compact_field "$crew" 125) | recorded PR: $(compact_field "$pr" 160) | work list: $(compact_field "$row" 125)"
  bytes=$(LC_ALL=C printf '%s\n%s\n' "$packet" "$line" | LC_ALL=C wc -c) || exit 1
  if [ "$bytes" -gt 1870 ]; then
    packet="$packet"$'\n''(more context omitted)'
    break
  fi
  packet="$packet"$'\n'"$line"
  count=$((count + 1))
done
if [ "$count" -ne 0 ]; then printf '%s\n' "$packet"; fi
