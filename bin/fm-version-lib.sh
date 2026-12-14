#!/usr/bin/env bash
# fm-version-lib.sh - the one owner of "nothing else moves a home".
#
# Once main's home holds a version record (state/versions.json, written by
# bin/fm-version.sh), only that command moves a firstmate home. Every other path
# that could move one - the update (fm-update.sh), the sweep at main's start
# (fm-bootstrap.sh), the sync before a launch or relaunch (fm-spawn.sh, which the
# liveness recovery and the restart reach), the project refresh
# (fm-fleet-sync.sh, which a firstmate build's cleanup runs) and a local-only
# landing (fm-merge-local.sh) - asks this library first and leaves the home as
# it is: not moved, not marked diverged, not reset.
#
# Without the record everything behaves exactly as before, since firstmate is a
# shared template and a home that never ran fm-version.sh has none. A record
# that is present but cannot be read holds every path: it never falls back.
#
# fm_version_main_home <home>
#   Print main's home for <home>: the parent_home= of a second mate's
#   .fm-secondmate-parent, else <home> itself.
# fm_version_record_present <home>
#   0 when main's home (for <home>) has a version record.
# fm_version_holds_path <home> <path>
#   0 when the record holds <path>: main's home, the code root it names, or any
#   home in it (compared after resolving links); 0 too when the record cannot be
#   read. 1 when there is no record or the path is none of those.
# fm_version_held_line
#   The one line a held path prints.

fm_version_main_home() {  # <home>
  local home=$1 parent=''
  if [ -f "$home/.fm-secondmate-parent" ] && [ ! -L "$home/.fm-secondmate-parent" ]; then
    parent=$(sed -n 's/^parent_home=//p' "$home/.fm-secondmate-parent" 2>/dev/null | head -1)
  fi
  if [ -n "$parent" ] && [ -d "$parent" ]; then
    printf '%s\n' "$parent"
  else
    printf '%s\n' "$home"
  fi
}

fm_version_record_present() {  # <home>
  local main
  main=$(fm_version_main_home "$1")
  [ -e "$main/state/versions.json" ] || [ -L "$main/state/versions.json" ]
}

fm_version_holds_path() {  # <home> <path>
  local main
  main=$(fm_version_main_home "$1")
  fm_version_record_present "$1" || return 1
  python3 -I - "$main/state/versions.json" "$main" "$2" <<'PY'
import json, os, sys
record, main, path = sys.argv[1:4]
target = os.path.realpath(path)
try:
    with open(record) as f:
        rec = json.load(f)
    homes = rec["homes"]
    paths = [main, rec.get("root") or main]
    for entry in homes.values():
        if entry.get("kind") != "remote" and entry.get("path"):
            paths.append(entry["path"])
except Exception:
    sys.exit(0)  # unreadable: hold everything
sys.exit(0 if any(os.path.realpath(p) == target for p in paths) else 1)
PY
}

fm_version_held_line() {  # <label>
  printf '%s: held at its recorded version (state/versions.json); only fm-version.sh moves it\n' "$1"
}
