# shellcheck shell=bash
# fm-standing-lib.sh - a task's standing record: what every later session of
# the task must be told until it is resolved. Sourced, never executed;
# bin/fm-standing.sh is the command firstmate runs, and its header owns the
# usage.
#
# WHY. A relaunch carries only its latest progress note (bin/fm-control.sh), so
# anything said once in a note is gone a session later. Two things must outlive
# a note: a standing instruction firstmate gave (a model change, a hold, an
# added item), and a quick-check gap no session has yet recorded as fixed
# (bin/fm-session-runner-lib.sh "QUICK CHECK").
#
# RECORD. data/<id>/standing.jsonl, one JSON object per entry:
#   id        I<n> for an instruction, G<n> for a gap, numbered per kind
#   kind      instruction | gap
#   item      the Done-when item a gap belongs to, else ""
#   text      one line
#   source    who added it: firstmate, or the quick-check file a gap came from
#   added     epoch
#   resolved  epoch, or null while the entry is open
#   how       how it was resolved, "" while open
# An entry is never removed. Every writer holds the home's session-runner lock
# (state/.session-runner.lock), which bin/fm-standing.sh takes itself.
#
# RENDER (fm_standing_render). bin/fm-spawn.sh puts every open entry into the
# launch brief of each launch and relaunch, after the task's own instructions.

_fm_standing_file() { printf '%s/%s/standing.jsonl' "$1" "$2"; }

# fm_standing_add <data> <id> <instruction|gap> <item> <text> <source> [now]:
# append one entry and print its id. A gap whose source and text an entry
# already holds is not added twice; its id is printed again.
fm_standing_add() {
  local file kind=$3 item=$4 text source=$6 now=${7:-} prefix n id
  file=$(_fm_standing_file "$1" "$2")
  case "$kind" in instruction) prefix=I ;; gap) prefix=G ;; *) return 1 ;; esac
  text=$(printf '%s' "$5" | tr '\n\r\t' '   ' | sed 's/^ *//; s/ *$//')
  [ -n "$text" ] || return 1
  [ -n "$now" ] || now=$(date +%s)
  mkdir -p "$1/$2" || return 1
  touch "$file" || return 1
  if [ "$kind" = gap ]; then
    id=$(jq -r --arg s "$source" --arg t "$text" 'select(.kind == "gap" and .source == $s and .text == $t) | .id' "$file" 2>/dev/null | head -n 1)
    [ -z "$id" ] || { printf '%s\n' "$id"; return 0; }
  fi
  n=$(jq -r --arg p "$prefix" 'select(.id | startswith($p)) | .id[1:] | tonumber' "$file" 2>/dev/null | sort -n | tail -n 1)
  id="$prefix$(( ${n:-0} + 1 ))"
  jq -nc --arg id "$id" --arg kind "$kind" --arg item "$item" --arg text "$text" --arg source "$source" --argjson added "$now" \
    '{id: $id, kind: $kind, item: $item, text: $text, source: $source, added: $added, resolved: null, how: ""}' >> "$file" || return 1
  printf '%s\n' "$id"
}

# fm_standing_resolve <data> <id> <entry-id> <how> [now]: close one open entry;
# fails when no open entry has that id.
fm_standing_resolve() {
  local file entry=$3 how=$4 now=${5:-} tmp
  file=$(_fm_standing_file "$1" "$2")
  [ -n "$now" ] || now=$(date +%s)
  jq -e --arg id "$entry" 'select(.id == $id and .resolved == null)' "$file" >/dev/null 2>&1 || return 1
  tmp=$(mktemp "$file.tmp.XXXXXX") || return 1
  jq -c --arg id "$entry" --arg how "$how" --argjson now "$now" \
    'if .id == $id and .resolved == null then .resolved = $now | .how = $how else . end' "$file" > "$tmp" \
    && mv -f "$tmp" "$file" && return 0
  rm -f "$tmp"
  return 1
}

# fm_standing_open <data> <id> [instruction|gap]: the open entries, one JSON
# object per line, oldest first.
fm_standing_open() {
  local file
  file=$(_fm_standing_file "$1" "$2")
  [ -f "$file" ] || return 0
  jq -c --arg k "${3:-}" 'select(.resolved == null and ($k == "" or .kind == $k))' "$file" 2>/dev/null
}

# fm_standing_render <data> <id> [notes-path]: the launch-brief section naming every open
# entry, or nothing when none is open.
fm_standing_render() {
  local open
  open=$(fm_standing_open "$1" "$2")
  [ -n "$open" ] || return 0
  printf '%s\n' "$open" | jq -rs --arg path "${3:-PROGRESS.md}" '
    def day: .added | strftime("%Y-%m-%d");
    (map(select(.kind == "instruction"))) as $ins | (map(select(.kind == "gap"))) as $gaps
    | "",
      "# Standing instructions and open gaps",
      "Firstmate keeps these in every session of this task until each is resolved.",
      (if ($ins | length) > 0 then
        "",
        "## Standing instructions",
        "Each of these holds for this session as if its progress note said it.",
        ($ins[] | "- \(.id) (added \(day)): \(.text)")
       else empty end),
      (if ($gaps | length) > 0 then
        "",
        "## Open quick-check gaps",
        "A quick check found each of these in an item that had passed. Fix them first, before your own item, and record each fix in `\($path)` under a `## Quick-check gaps` heading as `- [x] G<n>. <what you did>`: a gap is handed to every later session until that line is committed.",
        ($gaps[] | "- \(.id) (item \(.item)): \(.text)")
       else empty end)'
}
