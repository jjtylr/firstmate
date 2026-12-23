#!/usr/bin/env bash
# fm-version.sh - give one firstmate home one exact version, and say which
# version each home runs.
#
# Usage:
#   fm-version.sh --home <main-home> --root <main-code-root> <command>
#     init                        start the record from what each home has checked out
#     status                      each home's version, the one before, the move under way,
#                                 the trial mate's check, and this clone's standing
#     give <mate> <commit> [--anyway "<reason>"]
#                                 move that home to that exact commit and see its mate come up
#     back <mate>                 give the version before, from the record
#     resume                      finish (or say what is left of) a move a killed command left
#     check <mate> <commit>       passed, failed or can't tell, with why (exit 0, 1, 3)
#     pass <commit>               move `live` to a commit every local home runs, then give
#                                 each remote mate (bliss) that commit
#     advance-self <commit>       move this command's own clone, once every local home has
#                                 run that commit for a day
#
# RUN IT FROM A CLONE OF ITS OWN, outside every home, so it still works when the
# new version is the fault. Main's home and its code root are named explicitly
# and checked to belong together (the root is the top of a firstmate checkout;
# the home is the root, a checkout of the same repository, or a home that is no
# checkout at all, and once the record exists, the root must be the one it
# names; the home is not a second mate's home); the clone may be neither and may be inside no home in main's
# registry. Every helper it runs is the clone's own (fm-mate-status.sh look,
# fm-secondmate-restart.sh, fm-spawn.sh, fm-inbox.sh, fm-on.sh), with
# FM_HOME=<main-home> and FM_ROOT_OVERRIDE=<main-code-root>; only a home's own
# fm-procevent-when.sh is used, for that home's own watches.
#
# THE RECORD is state/versions.json in main's home, written whole (a temporary
# file, then a rename) before anything moves. For each home - main, each local
# second mate, each remote mate in data/secondmates.md - it keeps the version,
# the version before, every version it ran with when it started and stopped
# running it, each --anyway reason with the version it let through, and the
# workers live before its last move. It also keeps the move under way: the
# home, from, to, each step reached and when, the session seen before, the
# workers live before, and the folder holding the watch snapshot
# (state/versions-moves/). Its presence is what holds every home at its version
# (bin/fm-version-lib.sh); a record that cannot be read moves nothing anywhere.
# Two commands at once: state/versions.lock (pid and process start time) makes
# the second refuse; a holder that is gone is taken over.
#
# MOVING A CHECKOUT, for any home: a changed tracked file refuses with nothing
# moved; a missing commit is fetched from main's code root (and for a home, its
# origin); a detached home moves with `checkout --detach`; a home on a branch
# (main's, or a second mate cloned from main's home) moves that branch with
# `merge --ff-only` forward and `reset --keep` back, and back only when a remote
# branch still holds the commit it leaves - one of the home's own, or one of main's
# code root's, where a given commit came from - so no commit is ever lost. A move
# refused before anything moved is cleared from the record, so it holds nothing
# up. Gitignored operational folders are never touched.
#
# GIVE, step by step, each written to the record before it is taken:
#   checked      the mate is main or in main's registry; the commit is a full
#                commit id main's code root has; the try-gate passes or
#                --anyway gives a reason; no other move is under way
#   snapshotted  the session (look), the live workers, the armed watches
#   moved        the checkout moved; the home's own fm-procevent-when.sh
#                rebind-all, then any watch the move broke (its fire refused
#                for the binding while bin/ changed) armed again from the
#                snapshot, its deadline counted from its first arming, and one
#                that cannot be armed again handed to the mate as a note
#   restarted    the clone's fm-secondmate-restart.sh (its open work saved
#                first), or for a mate that is down the clone's
#                `fm-spawn.sh <id> --secondmate`
#   then the confirm: `look` every 15 seconds until a session that is not the
#   one from before reads working (can_receive) on the new commit. It waits
#   while the reading is starting, so up to 30 minutes for a live session in
#   its first turn, and gives up at 35 minutes. Down or not-listening on the
#   new commit, or no fresh session by then, puts the home back (put-back,
#   put-back-moved, put-back-restarted) and exits 3 saying so. If no mate comes
#   up on the old version either, or the put-back itself is refused, it writes
#   state/bridge-status.json as down with a reason naming both versions, prints
#   the same, and exits 4.
#   Finished, the record gets the version, the one before and its history.
# MAIN'S HOME is moved the same way, but nothing restarts main's session: give
# prints that main must read its instructions again, records the step
# waiting-for-main, and waits up to 30 minutes for main to answer a note that
# reached it through the Bridge (request id bridge-*, written after the move,
# with a reply). Run it in the background so main's own turn is free to answer.
# No answer puts main's home back. A version that changes how main is launched
# (bin/fm-claude-main.sh, .claude/settings.json, .claude/hooks) is named in the
# output and takes effect when main is next started by hand.
#
# A KILLED COMMAND, run again (the same give or back, or resume), reads the
# move under way and what is really checked out and running, and goes on: HEAD
# at "from" redoes the move, HEAD at "to" with a fresh working session
# finishes, HEAD at "to" without one restarts or confirms, a put-back under way
# finishes the put-back; a HEAD at neither is reported and left for main.
#
# THE TRY-GATE. A version a home ran before is always allowed. The trial mate
# (config/version-trial-mate in main's home, default rz) needs nothing. Any
# other second mate needs `check <trial> <commit>` to pass. Main needs every
# local second mate on the commit (record and HEAD) and working now.
# --anyway "<reason>" skips the gate for that one give, and the reason is
# recorded with the version.
#
# RESERVED BUILDS. Moving a home's checkout, by give, back or put-back, refuses a
# version whose bin/fm-moves.sh lacks reserved builds (its capability marker)
# while that home holds a live reservation or an acceptance in state/moves.json,
# or another local home's live reservation names it as the building home; a
# record in any of those homes that cannot be read (as bin/fm-moves.sh's header
# defines it, a damaged reservations section included) counts as one. --anyway
# does not skip it. Retire the reservation or drop the acceptance first.
#
# CHECK reads the mate's readings log (bin/fm-mate-status.sh) and records:
#   passed     one hour of working readings in one session on the commit, with
#              a reading at least every five minutes; in that hour a note main
#              sent through the Bridge answered (a bridge-* note and its reply
#              both in the hour), a worker started and finished (the fleet
#              ledger, or a status log's first and done lines), and each worker
#              live before the move still there or finished
#   failed     a down or not-listening reading on the commit, or a worker from
#              before the move gone unfinished
#   can't tell a gap, away mode, a spent usage allowance, no worker or no
#              answered note in the hour, or no hour yet; never passed. Where
#              no build is due, main asks the mate for one small read-only job.
# A new session starts the hour again, and starting never counts.
#
# PASS refuses unless every local home runs the commit (record and HEAD), moves
# `live` with `git push origin <commit>:refs/heads/live` from main's code root
# (no force, so live only moves forward), then for each remote mate runs the host's
# `fm-remote-secondmate-control.sh give-version <id> <commit>` through fm-on.sh;
# a host older than this command answers `unknown command`, and gets the old
# `update` verb instead, which follows `live` there (its code root's
# config/self-update-source). The printed commit must be the one asked for.
# Each mate is then restarted with today's restart, and recorded.
#
# THIS CLONE moves only by advance-self, once every local home's history shows
# the commit run for a day; with no record yet, the first move is allowed.
#
# Exit status: 0 done; 1 refused (nothing moved and no move recorded, or a move
# left part done stays recorded);
# 2 invalid use; 3 put back, or check could not tell, or a remote mate was not
# given; 4 no mate is running on either version.
#
# Test seams, read only under FM_TEST_SEAM=1: FM_VERSION_LOOK, FM_VERSION_RESTART,
# FM_VERSION_START, FM_VERSION_ON (commands run in place of the clone's helpers),
# FM_VERSION_AFTER_CHECKOUT (run between a checkout and the rebind),
# FM_VERSION_POLL, FM_VERSION_CONFIRM_SECONDS, FM_VERSION_MAIN_ANSWER_SECONDS,
# FM_VERSION_NOW, and FM_VERSION_KILL_AT=<step> (end the command as a kill would).
# bin/fm-version.py is the implementation.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

case "${1:-}" in
  -h|--help) sed -n '2,/^set -u$/{/^#/{s/^# \{0,1\}//;p;};}' "$0"; exit 0 ;;
  '') sed -n '2,/^set -u$/{/^#/{s/^# \{0,1\}//;p;};}' "$0" >&2; exit 2 ;;
esac

exec python3 -I "$SCRIPT_DIR/fm-version.py" "$@"
