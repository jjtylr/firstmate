# shellcheck shell=bash
# tests/fixtures/fm-cut-trap.sh - cut a command after its Nth write.
# Loaded through BASH_ENV by tests/fm-review-proof.test.sh's cut sweep, so it
# runs in every bash process of the command under test, and only there.
# Before each simple command, when anything under FM_CUT_WATCH is newer than
# $FM_CUT_DIR/marker, it takes the signature of every file under
# FM_CUT_WATCH (space-separated folders): the sorted names and their sums,
# leaving out temp files and lock folders, so a write is any created,
# changed or removed file. Each change counts one write in $FM_CUT_DIR/count;
# when the count reaches FM_CUT_AT the command's own process group,
# FM_CUT_PGID (set by the launcher, never the test's), is killed. With
# FM_CUT_AT=0 it only counts.
if [ -n "${FM_CUT_DIR:-}" ] && [ -n "${FM_CUT_WATCH:-}" ] && [ -n "${FM_CUT_PGID:-}" ]; then
  set -T
  _fm_cut_sig() {
    # shellcheck disable=SC2086 # FM_CUT_WATCH is a list of folders
    find $FM_CUT_WATCH -type f ! -name '*.tmp*' ! -name '.dedup.*' ! -path '*.lock*' -print0 2>/dev/null \
      | LC_ALL=C sort -z | xargs -0 cksum 2>/dev/null | cksum
  }
  _fm_cut_check() {
    local sig n
    # Cheap first: nothing (file or folder) changed since the last look.
    # shellcheck disable=SC2086
    [ -n "$(find $FM_CUT_WATCH -newer "$FM_CUT_DIR/marker" -print -quit 2>/dev/null)" ] || return 0
    touch "$FM_CUT_DIR/marker"
    sig=$(_fm_cut_sig)
    [ "$sig" != "$(cat "$FM_CUT_DIR/sig" 2>/dev/null)" ] || return 0
    printf '%s\n' "$sig" > "$FM_CUT_DIR/sig"
    n=$(( $(cat "$FM_CUT_DIR/count" 2>/dev/null || echo 0) + 1 ))
    printf '%s\n' "$n" > "$FM_CUT_DIR/count"
    if [ "$n" = "${FM_CUT_AT:-0}" ]; then
      kill -KILL -- "-$FM_CUT_PGID" 2>/dev/null
    fi
    return 0
  }
  trap '_fm_cut_check' DEBUG
fi
