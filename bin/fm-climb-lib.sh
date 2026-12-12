#!/usr/bin/env bash
# fm-climb-lib.sh - run a climb: a build that raises a score one round at a
# time, each round kept or undone by a scorer the builder cannot edit.
# Sourced, never executed, after bin/fm-session-runner-lib.sh (whose reader,
# fm_session_runner_spec and fm_session_runner_climb, owns the spec lines),
# bin/fm-wake-lib.sh, bin/fm-backend.sh, bin/fm-busy-lib.sh,
# bin/fm-classify-lib.sh, bin/fm-timeout-lib.sh, and
# bin/fm-worker-account-lib.sh. docs/configuration.md "Climbs" owns a
# climb's spec lines and settings; this header owns the mechanics below.
#
# PRIVATE FOLDER (fm_climb_dir). $DATA/climbs/<repo>/<issue>/, outside every
# project copy, from the brief's `Spec: https://github.com/<owner>/<repo>/issues/<n>`
# line, else <project basename>/<task id>:
#   spec.md   the brief as it stood when the climb started; the climb reads
#             only this copy, so editing the issue mid-climb changes nothing
#   task      the task id that owns the folder; another task is refused
#   note.md   the architect's private note, filed by firstmate when the
#             Held-back rule is "private note"; the climb waits for it
#   start/    the starting commit, checked out, for the scorer worker
#   scorer/   what the scorer worker delivers: score, worse.patch, and one
#             broken-<floor>.patch per floor
#   scorer.failed-<k>/, dryrun-<k>.why, dryrun-<k>.detail
#             a scorer that failed its dry run, the reasons, one a line,
#             and what in its output made a reading void
#   lock      "<sha256>  scorer/<path>" per scorer file, sorted by path
#   results   one JSON line per worker run and per scoring
# Prompts and session records of the climb's workers are kept in
# data/<task>/climb/, never in the project copy.
#
# THE LOCK (fm_climb_lock, fm_climb_lock_ok). Once the dry run passes the
# scorer files are made read-only, their fingerprints written to `lock`, and
# the fingerprint of `lock` kept as climb_lock in the run record. Before that
# fm_climb_lock_ok checks nothing. The lock catches a changed scorer; the
# sandbox below keeps a builder from reading it.
#
# SCORING (fm_climb_score). Every scoring checks the lock, checks out a fresh
# clean copy of a commit (_fm_climb_materialize) into a temporary folder, applies a
# patch to it when asked, runs `scorer/score <copy> visible|held-back` from
# the private folder behind the fence below (scorer/ read-only, the copy
# writable, no network), times it, checks the lock
# again, and reads the last line, `SCORE <number>; <floor>=pass|fail; ...`,
# which must name every Floor of the spec exactly once and nothing else, from
# a command that exited 0 (a failing floor is its verdict, not its exit
# status); a judged climb's reads `FLOORS; <floor>=pass|fail; ...` instead.
# Anything else is a void reading.
#
# DRY RUN (fm_climb_dryrun). Before round 1: the scorer's deliverables exist
# and scorer/ holds only plain files and folders (the lock list refuses
# anything else, a symbolic link above all);
# the starting version scores twice on visible and twice on held-back cases
# (the gap of each pair is its noise, the middle its starting score), passes
# every floor on all four, and does not already meet its target;
# worse.patch scores worse than the start by more than the noise; each
# broken-<floor>.patch fails its floor. The slowest visible scoring, setup
# included, over climb-score-seconds stops the climb unless the spec's Gates
# for release reads `Slow scorer: Josh's yes` (gate_slow_scorer). A first
# failure starts one fresh scorer worker given the reasons; a second stops
# the climb. A pass locks the scorer and starts the rounds from the start.
#
# STOP RULES (fm_climb_after_round, fm_climb_caps, fm_climb_budget). After
# every round, in this order: a broken lock stops the climb; so does the
# hours or tokens cap; the best score meeting every Target moves to the
# held-back scoring; 3 flat rounds in a row (undone or unchanged) or 2 void
# rounds in a row stop it; so does the rounds cap. Hours run from the task's
# start; tokens are the input, output, and cache writes of every worker the
# climb started. Those two caps are hard (_fm_climb_deadline,
# _fm_climb_reserve, _fm_climb_run): checked before every step; one deadline
# bounds every copy, worker, and scoring, and voids a reading taken past it;
# no worker starts with fewer tokens left than its reserve, two model calls
# (climb-call-tokens), and one is stopped, its whole process group, once its
# record leaves less; and a worker whose tokens cannot be read stops the
# climb.
#
# ENDINGS (fm_climb_heldback, fm_climb_deliver, _fm_climb_stop). The best
# version is scored on the held-back cases; better than their start by more
# than their noise, every floor passing, with the branch clean at that
# version before and after (_fm_climb_at_best), relaunches the task's own
# window with a note to push that exact commit (deliver_rev) and open the
# pull request with `Closes #<n>` and the Report fields (fm_climb_fields);
# its done line or recorded PR finishes the run only while the branch, here
# and as pushed, is still at deliver_rev (_fm_climb_published), and else
# stops it saying not to merge. A
# Screen: yes climb also wakes firstmate, since it waits for the captain's
# look. Anything else stops the climb with one `check: session-runner` wake
# naming why and where the best version stays; nothing is opened. A climb
# that cannot start (a spec error, a judged climb, a model no headless worker
# runs, a folder another task owns) is stopped the same way.
#
# PASSES (fm_climb_task). bin/fm-session-runner.sh's pass hands every climb
# task here: once the window's first turn has ended, each pass starts one
# detached step (fm-session-runner.sh climb <id>) under the task's climb
# lock, or runs it in the foreground with FM_CLIMB_INLINE=1 (tests). An open
# decision, blocker, wait, or unread steer of the window holds the climb.
#
# WORKERS (_fm_climb_worker_command). One headless, one-shot run on the
# model the spec names, on the harness of the first config/crew-dispatch.json
# profile with that model, else the task's own harness, honoring the home's
# worker account pin (_fm_sr_check_command). FM_CLIMB_WORKER names a stand-in
# command for tests: it is run as `<stand-in> <role> <harness> <model>
# <effort>` with the prompt on stdin, behind the same fence.
#
# FENCE (_fm_climb_fence, _fm_climb_fenced_env). Every worker and every
# scoring runs under macOS sandbox-exec with a profile written for it. It
# may write only its own folders (the project copy, the private folder, or a
# scoring's copy) and its fence; in $HOME it may read only PATH's tool
# folders (_fm_climb_home_tools), git's settings, and its harness's files,
# writing none of them but Pi's auth.json and settings lock; the home's
# state/, data/, and config/, ~/.ssh, gh's config, git's stored credentials,
# other climb steps' temporary folders, and firstmate's Claude temp folder
# show it names, never contents; a project copy's git metadata is read-only,
# as the runner runs git there unfenced. It may not run gh, gh-axi, the
# board command, a git credential helper, security, open, osascript, or
# launchctl, and gets a bare environment. A worker may connect to TCP 443,
# DNS, and the system resolver only, and a judged climb's scorer worker also
# to the climb's own ports (below); a scoring may read only scorer/ and
# reach no network. A Claude worker signs in through the keychain relay
# (_FM_CLIMB_KEYCHAIN_RELAY). Whatever a worker leaves running is stopped
# when it ends (_fm_climb_run). Without sandbox-exec no climb starts
# (FM_CLIMB_SANDBOX_EXEC names a stand-in for tests elsewhere; tests name
# the stand-in's variables in FM_CLIMB_TEST_ENV and its log in
# FM_CLIMB_TEST_RW).
#
# THE CLIMB'S OWN PORTS (_fm_climb_ports_take). 47100 to 47199 on this
# machine are kept for climbs, in blocks of four. A judged climb's scorer
# worker, so that it can try its capture and serve commands, is lent one
# block, named to it in FM_CLIMB_PORTS, and its fence lets it connect to
# those four TCP ports of this machine and no other. A block is lent only
# while nothing listens on it, under a lock all of this user's homes share
# (/tmp/fm-climb-ports-<uid>/<first port>), so no other climb's block and no
# other local service is in reach. Every capture and preview gets a block in
# FM_CLIMB_PORTS too, so it runs as the worker tried it.
#
# CONFIG (config/session-runner, optional): climb-scorer-seconds=<n> (3600),
# the time limit of one scorer worker; climb-score-seconds=<n> (180), the
# longest one scoring may take without the Gates for release yes;
# climb-score-limit=<n> (1800), the time limit of one scoring;
# climb-round-seconds=<n> (3600), the time limit of one builder worker;
# climb-call-tokens=<n> (100000), the most tokens (input, output, and cache
# write) one model call may count, of which a worker keeps two in reserve;
# climb-board=<board command> and climb-board-as=<speaker>, both needed to
# publish the climb board (below); the board command alone also puts a judged
# screen climb's preview in the Workshop (bin/fm-climb-judge-lib.sh).
#
# THE CLIMB BOARD (fm_climb_board). Once the dry run passes, every step
# rewrites data/<task>/climb-board.html: the goal, where the climb stands, a
# chart of the score per round (shapes and words, never colour alone), the
# Report fields, and a table of rounds. Firstmate's runner publishes it, never
# a worker: with both board keys set, `<board command> publish
# climb-<repo>-<issue> <page> --as <speaker> --your-part <key|nothing> --json`,
# --new with --repo the first time and --expect-revision after, whenever the
# page changed. A finished climb with a Spec issue adds --finishes <repo>#<n>.
# A failed publish is kept as board_error in the run record and never stops it.
# The private folder's path never reaches the page.

# fm_climb_config <config-dir>: read the climb's keys.
# shellcheck disable=SC2034 # FM_CLIMB_SERVE_SECS is bin/fm-climb-judge-lib.sh's.
fm_climb_config() {
  local file=$1/session-runner line key value
  FM_CLIMB_CONFIG_DIR=$1
  FM_CLIMB_SCORER_SECS=3600
  FM_CLIMB_SCORE_SECS=180
  FM_CLIMB_SCORE_LIMIT=1800
  FM_CLIMB_ROUND_SECS=3600
  FM_CLIMB_CALL_TOKENS=100000
  FM_CLIMB_JUDGE_SECS=1200
  FM_CLIMB_SERVE_SECS=120
  FM_CLIMB_BOARD=''
  FM_CLIMB_BOARD_AS=''
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    key=${line%%=*}
    value=${line#*=}
    case "$key" in
      climb-board) FM_CLIMB_BOARD=$value; continue ;;
      climb-board-as) FM_CLIMB_BOARD_AS=$value; continue ;;
    esac
    case "$value" in '' | 0* | *[!0-9]*) continue ;; esac
    case "$key" in
      climb-scorer-seconds) FM_CLIMB_SCORER_SECS=$value ;;
      climb-score-seconds) FM_CLIMB_SCORE_SECS=$value ;;
      climb-score-limit) FM_CLIMB_SCORE_LIMIT=$value ;;
      climb-round-seconds) FM_CLIMB_ROUND_SECS=$value ;;
      climb-call-tokens) FM_CLIMB_CALL_TOKENS=$value ;;
      climb-judge-seconds) FM_CLIMB_JUDGE_SECS=$value ;;
      climb-serve-seconds) FM_CLIMB_SERVE_SECS=$value ;;
    esac
  done < "$file"
  return 0
}

_fm_climb_sha() {  # <file> -> its SHA-256 in hex; fails with no tool for it
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{ print $1 }'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{ print $1 }'
  else
    return 1
  fi
}

# fm_climb_dir <data> <brief> <meta> <id>: the climb's private folder.
fm_climb_dir() {
  local data=$1 brief=$2 meta=$3 id=$4 spec repo issue
  spec=$(_fm_sr_plain < "$brief" | grep -i -m 1 '^spec:' | grep -o 'https://github\.com/[^/ ]*/[^/ ]*/issues/[0-9]*' | head -n 1)
  if [ -n "$spec" ]; then
    repo=$(printf '%s\n' "$spec" | sed 's#https://github.com/[^/]*/\([^/]*\)/issues/.*#\1#')
    issue=${spec##*/}
  else
    repo=$(basename "$(fm_meta_get "$meta" project)")
    issue=$id
  fi
  case "$repo" in '' | . | .. | */*) repo=$id ;; esac
  printf '%s/climbs/%s/%s\n' "$data" "$repo" "$issue"
}

# _fm_climb_materialize <wt> <rev> <dest> [seconds]: write commit <rev>'s
# tracked files into the folder <dest> as a fresh checkout writes them, with
# the repository's own attributes and filters, never git archive's
# export-ignore or export-subst, which would leave a file out or rewrite it;
# within <seconds> when given. Fails when it cannot.
_fm_climb_materialize() {
  local idx rc=0
  local -a timed=()
  [ -z "${4:-}" ] || timed=(fm_run_timed "$4")
  idx=$(mktemp "${TMPDIR:-/tmp}/fm-climb-index.XXXXXX") || return 1
  rm -f "$idx"
  # shellcheck disable=SC2016 # expanded by the inner shell.
  ${timed[@]+"${timed[@]}"} sh -c 'GIT_INDEX_FILE=$4 git -C "$1" --work-tree="$3" read-tree "$2" &&
    GIT_INDEX_FILE=$4 git -C "$1" --work-tree="$3" checkout-index -a -f' _ "$1" "$2" "$3" "$idx" >/dev/null 2>&1 || rc=1
  rm -f "$idx"
  return "$rc"
}

# _fm_climb_results <dir> <json>: append one line to the folder's results.
_fm_climb_results() { printf '%s\n' "$2" >> "$1/results"; }

# fm_climb_start <state> <data> <meta> <id> <now>: take the climb's private
# copies and open its run record: spec.md, task, start/, and the record keys
# climb=1, climb_dir, start_rev, first, the Limits caps, and the phase
# (climb-note while a private note is wanted, else climb-scorer). Prints why
# and fails when the climb cannot start.
fm_climb_start() {
  local state=$1 data=$2 meta=$3 id=$4 now=$5 brief dir owner wt branch rev spec climb started phase judges
  brief=$(fm_session_runner_brief "$data" "$id") || { printf 'the task has no instructions file\n'; return 1; }
  dir=$(fm_climb_dir "$data" "$brief" "$meta" "$id")
  owner=$(cat "$dir/task" 2>/dev/null) || owner=
  if [ -n "$owner" ] && [ "$owner" != "$id" ]; then
    printf 'its private folder %s belongs to task %s\n' "$dir" "$owner"
    return 1
  fi
  wt=$(fm_meta_get "$meta" worktree)
  branch=$(fm_meta_get "$meta" branch)
  rev=$(git -C "$wt" rev-parse --verify -q "refs/heads/$branch^{commit}" 2>/dev/null) || rev=
  [ -n "$rev" ] || { printf 'its branch %s has no commit in %s\n' "$branch" "$wt"; return 1; }
  mkdir -p "$dir" "$data/$id/climb" || { printf 'its private folder %s cannot be made\n' "$dir"; return 1; }
  printf '%s\n' "$id" > "$dir/task"
  cp "$brief" "$dir/spec.md" || { printf 'the spec cannot be copied to %s\n' "$dir"; return 1; }
  rm -rf "${dir:?}/start"
  mkdir -p "$dir/start"
  if ! _fm_climb_materialize "$wt" "$rev" "$(cd "$dir/start" && pwd -P)"; then
    printf 'the starting commit %s cannot be copied to %s/start\n' "$rev" "$dir"
    return 1
  fi
  spec=$(fm_session_runner_spec "$dir/spec.md")
  climb=$(fm_session_runner_climb "$dir/spec.md")
  # A judged climb's judges are picked once, and its examples copied and
  # locked from the starting commit (bin/fm-climb-judge-lib.sh).
  if [ "$(_fm_sr_kv "$spec" climb)" = judged ]; then
    judges=$(fm_climb_pick_judges "${FM_CLIMB_CONFIG_DIR:-}" "$(_fm_sr_model "$(_fm_sr_kv "$spec" build)")") \
      || { printf '%s\n' "$judges"; return 1; }
    fm_session_runner_set "$state" "$id" "judge_1=$(printf '%s\n' "$judges" | sed -n 1p)" "judge_2=$(printf '%s\n' "$judges" | sed -n 2p)" \
      || { printf 'its run record cannot be written\n'; return 1; }
    fm_climb_examples_copy "$state" "$id" "$dir" "$climb" || { printf "its judges' examples cannot be copied from the starting commit\n"; return 1; }
  fi
  phase='climb-scorer'
  [ "$(_fm_sr_kv "$climb" private_note)" != 1 ] || [ -f "$dir/note.md" ] || phase='climb-note'
  started=$(_fm_sr_gen_epoch "$(fm_meta_get "$meta" spawn_gen)")
  fm_session_runner_set "$state" "$id" climb=1 "climb_dir=$dir" "start_rev=$rev" "first=${started:-$now}" \
    session=1 "started=${started:-$now}" open=0 outcome=running "phase=$phase" climb_tokens=0 scorer_runs=0 \
    "limit_rounds=$(_fm_sr_kv "$spec" limit_rounds)" "limit_hours=$(_fm_sr_kv "$spec" limit_hours)" \
    "limit_tokens=$(_fm_sr_kv "$spec" limit_tokens)" || { printf 'its run record cannot be written\n'; return 1; }
}

# fm_climb_note <state> <id>: with the private note filed, move on to the
# scorer and print note-filed; else tell firstmate once where to file it and
# print note-waiting.
fm_climb_note() {
  local state=$1 id=$2 dir
  dir=$(fm_session_runner_get "$state" "$id" climb_dir)
  if [ -f "$dir/note.md" ]; then
    fm_session_runner_set "$state" "$id" phase=climb-scorer
    printf 'note-filed\n'
    return 0
  fi
  if [ "$(fm_session_runner_get "$state" "$id" note_asked)" != 1 ]; then
    fm_wake_append check "session-runner:$id:climb-note" \
      "check: session-runner $id: its climb's Held-back rule is a private note; file the architect's note at $dir/note.md and the climb starts on the next pass" \
      2>/dev/null || true
    fm_session_runner_set "$state" "$id" note_asked=1
  fi
  printf 'note-waiting\n'
}

# _fm_climb_harness <config> <meta> <model>: the harness of the first
# config/crew-dispatch.json profile naming <model>, else the task's own.
_fm_climb_harness() {
  local h
  h=$(_fm_sr_model_harnesses "$1" "$3" | head -n 1)
  [ -n "$h" ] || h=$(fm_meta_get "$2" harness)
  printf '%s\n' "$h"
}

# _fm_climb_sandbox: the program that runs a command in the climb's sandbox
# (FENCE in the header): FM_CLIMB_SANDBOX_EXEC when set (a stand-in for
# tests on a machine without one), else macOS's /usr/bin/sandbox-exec. Fails
# when there is none, and then no climb worker or scoring runs.
_fm_climb_sandbox() {
  if [ -n "${FM_CLIMB_SANDBOX_EXEC:-}" ]; then printf '%s\n' "$FM_CLIMB_SANDBOX_EXEC"; return 0; fi
  [ "$(uname -s 2>/dev/null)" = Darwin ] && [ -x /usr/bin/sandbox-exec ] || return 1
  printf '/usr/bin/sandbox-exec\n'
}

# _fm_climb_real <path>...: each path with every symbolic link resolved, one
# a line; a path that does not exist keeps its missing tail.
_fm_climb_real() {
  perl -MCwd=abs_path -e '
    for my $p (@ARGV) {
      my $rest = "";
      while (!-e $p && $p =~ m{^(.*)/([^/]+)/*$}) { $rest = "/$2$rest"; $p = $1 eq "" ? "/" : $1 }
      my $a = abs_path($p) // $p;
      $a = "" if $a eq "/";
      print "$a$rest\n";
    }' "$@"
}

# _fm_climb_sb <path>: <path> as a sandbox profile string.
_fm_climb_sb() { printf '"%s"' "$(printf '%s' "$1" | sed 's/[\\"]/\\&/g')"; }

# _fm_climb_home_tools: the folders under $HOME a fenced command may read
# because they hold tools: each PATH folder there, the folder each link in it
# points into, and, for a bin folder at least two levels down (a node or
# Python install), the install around it. One a line, links resolved.
_fm_climb_home_tools() {
  perl -MCwd=abs_path -MFile::Basename -e '
    my $home = abs_path($ENV{HOME} // "") // ""; my %seen;
    exit 0 if $home eq "" || $home eq "/";
    sub under { my $p = shift; return defined $p && index("$p/", "$home/") == 0 && $p ne $home }
    sub deep { my $p = shift; my $r = substr($p, length $home); return ($r =~ tr{/}{}) >= 2 }
    sub add { my $d = shift; return unless under($d); print "$d\n" unless $seen{$d}++;
      my $up = dirname($d); print "$up\n" if basename($d) eq "bin" && deep($up) && under($up) && !$seen{$up}++ }
    for my $dir (split /:/, $ENV{PATH} // "") {
      my $real = abs_path($dir); next unless under($real) && -d $real;
      add($real);
      opendir(my $h, $real) or next;
      for my $e (readdir $h) { my $p = "$real/$e"; next unless -l $p; my $t = abs_path($p); add(dirname($t)) if under($t) }
    }'
}

# _fm_climb_ports_take: lend a free block of the climb's own ports (header):
# its four ports in FM_CLIMB_PORTS, its lock in FM_CLIMB_PORTS_LOCK until
# _fm_climb_ports_give. Fails, with both empty, when no block is free. Call it
# directly, never in a command substitution, which would end holding the lock.
_fm_climb_ports_take() {
  local dir p
  FM_CLIMB_PORTS='' FM_CLIMB_PORTS_LOCK=''
  dir=/tmp/fm-climb-ports-$(id -u)
  mkdir -p "$dir" 2>/dev/null && chmod 700 "$dir" 2>/dev/null || return 1
  for ((p = 47100; p <= 47196; p += 4)); do
    fm_lock_try_acquire "$dir/$p" || continue
    # Free on every address of this machine, IPv4 and IPv6, not 127.0.0.1 alone.
    if perl -MSocket=:all -e '
      for my $p (@ARGV) {
        for my $a ([PF_INET, pack_sockaddr_in($p, INADDR_ANY)], [PF_INET6, pack_sockaddr_in6($p, IN6ADDR_ANY)]) {
          socket(my $s, $a->[0], SOCK_STREAM, 0) or next;
          setsockopt($s, IPPROTO_IPV6, IPV6_V6ONLY, 1) if $a->[0] == PF_INET6;
          bind($s, $a->[1]) && listen($s, 1) or exit 1;
        }
      }' "$p" "$((p + 1))" "$((p + 2))" "$((p + 3))" 2>/dev/null; then
      FM_CLIMB_PORTS="$p $((p + 1)) $((p + 2)) $((p + 3))" FM_CLIMB_PORTS_LOCK=$dir/$p
      return 0
    fi
    fm_lock_release "$dir/$p" >/dev/null 2>&1 || true
  done
  return 1
}

# _fm_climb_ports_give: give back the block this process was lent, if any.
_fm_climb_ports_give() {
  [ -z "${FM_CLIMB_PORTS_LOCK:-}" ] || fm_lock_release "$FM_CLIMB_PORTS_LOCK" >/dev/null 2>&1 || true
  FM_CLIMB_PORTS='' FM_CLIMB_PORTS_LOCK=''
}

# _fm_climb_fence <dir> <harness> <state> <data> <net> <rw-dir>... [-- <ro-dir>...]:
# make <dir> the fence of one worker or scoring (FENCE in the header): its
# refusing shims in <dir>/bin, an empty gh config in <dir>/gh, its own temp
# folder <dir>/tmp, and the sandbox profile <dir>/sandbox.sb. <rw-dir>s are
# the folders it works in, <ro-dir>s folders it may only read; <net> yes
# allows HTTPS and DNS, yes:<port>,<port>... also those TCP ports of this
# machine (a judged climb's scorer worker), local only this machine itself (a
# judged climb's capture and preview, bin/fm-climb-judge-lib.sh), no allows no
# network at all. A claude <harness> gets
# the keychain relay (_fm_climb_keychain_start), never the keychain tool.
_fm_climb_fence() {
  local fence=$1 harness=$2 state=$3 data=$4 net=$5 tool p home tmp git ports=''
  local -a deny=() exec=() rw=() ro=() reads=() writes=() rwd=() rod=() gitw=()
  shift 5
  case "$net" in yes:*) ports=${net#yes:} net=yes ;; esac
  case "$ports" in *[!0-9,]*) return 1 ;; esac
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do rwd+=("$1"); shift; done
  [ "$#" = 0 ] || shift
  rod=("$@")
  mkdir -p "$fence/bin" "$fence/gh" "$fence/tmp" || return 1
  for tool in gh gh-axi board.py; do
    printf '#!/bin/sh\necho "%s is not available to a climb worker" >&2\nexit 1\n' "$tool" > "$fence/bin/$tool" || return 1
    chmod +x "$fence/bin/$tool"
  done
  # Its `security` calls the keychain relay, which only a claude fence runs.
  printf '%s\n' "$_FM_CLIMB_KEYCHAIN_SHIM" > "$fence/bin/security" && chmod +x "$fence/bin/security" || return 1
  # Firstmate's records and stored credentials, wherever they live, and
  # FM_CLIMB_FENCE_HIDE, a folder a judge must not read (the project copy).
  while IFS= read -r p; do
    [ -z "$p" ] || deny+=("(subpath $(_fm_climb_sb "$p"))")
  done < <(_fm_climb_real "$state" "$data" "${FM_CLIMB_CONFIG_DIR:-$state/../config}" \
    "$HOME/.ssh" "$HOME/.config/gh" "$HOME/.git-credentials" "$HOME/.netrc" "$HOME/.config/git/credentials" \
    ${FM_CLIMB_FENCE_HIDE:+"$FM_CLIMB_FENCE_HIDE"})
  # Other climb steps' temporary folders, and firstmate's own Claude temp folder.
  tmp=$(_fm_climb_real "${TMPDIR:-/tmp}")
  deny+=("(regex #\"^$(printf '%s' "${tmp%/}" | sed 's/[][\\.^$*+?(){}|]/\\&/g')/fm-climb-\")")
  deny+=("(subpath $(_fm_climb_sb "$(_fm_climb_real "/tmp/claude-$(id -u)")"))")
  for tool in gh gh-axi "${FM_CLIMB_BOARD:-}"; do
    [ -n "$tool" ] || continue
    tool=$(type -P "${tool%% *}" 2>/dev/null) || continue
    while IFS= read -r p; do
      exec+=("(literal $(_fm_climb_sb "$p"))")
    done < <(printf '%s\n' "$tool"; _fm_climb_real "$tool")
  done
  exec+=('(literal "/usr/bin/security")' '(literal "/usr/bin/open")' '(literal "/usr/bin/osascript")' '(literal "/bin/launchctl")')
  while IFS= read -r p; do
    [ -z "$p" ] || rw+=("(subpath $(_fm_climb_sb "$p"))")
  done < <(_fm_climb_real "$fence" ${rwd[@]+"${rwd[@]}"} ${FM_CLIMB_TEST_RW:+"$FM_CLIMB_TEST_RW"})
  [ "${#rod[@]}" = 0 ] || while IFS= read -r p; do
    [ -z "$p" ] || ro+=("(subpath $(_fm_climb_sb "$p"))")
  done < <(_fm_climb_real "${rod[@]}")
  # A git copy's metadata may be read, never written: the runner runs git there
  # outside the fence, so a written hook or config would run outside it too.
  for p in ${rwd[@]+"${rwd[@]}"}; do
    [ -e "$p/.git" ] || continue
    gitw+=("(subpath $(_fm_climb_sb "$(_fm_climb_real "$p/.git")"))")
    for git in --absolute-git-dir --git-common-dir; do
      git=$(cd "$p" && git rev-parse "$git" 2>/dev/null && :) || continue
      case "$git" in /*) ;; *) git=$p/$git ;; esac
      gitw+=("(subpath $(_fm_climb_sb "$(_fm_climb_real "$git")"))")
    done
  done
  # The home folder: only tools, git's own settings, and the harness's files.
  home=$(_fm_climb_real "$HOME")
  while IFS= read -r p; do
    [ -z "$p" ] || reads+=("(subpath $(_fm_climb_sb "$p"))")
  done < <(_fm_climb_home_tools; _fm_climb_real "$HOME/.gitconfig" "$HOME/.config/git")
  case "$harness" in
    claude)
      reads+=("(subpath $(_fm_climb_sb "$(_fm_climb_real "${FM_CLIMB_CLAUDE_DIR:-$HOME/.claude}")"))")
      reads+=("(regex #\"^$(printf '%s' "$home" | sed 's/[][\\.^$*+?(){}|]/\\&/g')/\\.claude\\.json\")")
      ;;
    pi)
      p=$(_fm_climb_real "${FM_CLIMB_PI_DIR:-$HOME/.pi/agent}")
      reads+=("(subpath $(_fm_climb_sb "$p"))")
      # Pi renews its sign-in in auth.json, under a lock beside it, and
      # reads its settings under a lock; it may write nothing else there.
      writes+=("(regex #\"^$(printf '%s' "$p" | sed 's/[][\\.^$*+?(){}|]/\\&/g')/(auth\\.json|settings\\.json\\.lock)\")")
      ;;
  esac
  for p in "${gitw[@]+"${gitw[@]}"}"; do reads+=("$p"); done
  {
    printf '(version 1)\n(allow default)\n'
    printf '(deny file-write*)\n(allow file-write* (subpath "/dev") %s)\n' "${writes[*]}"
    # Its files' contents, not its folders' names, which finding the current
    # folder reads.
    [ -z "$home" ] || printf '(deny file-read-data (require-all (subpath %s) (vnode-type REGULAR-FILE)))\n' "$(_fm_climb_sb "$home")"
    # An allow names file-read-data itself, or that deny would still win.
    printf '(allow file-read* file-read-data %s)\n' "${reads[*]}"
    # Their files' contents and any write; not the names a program starting
    # there looks up.
    printf '(deny file-write* %s)\n' "${deny[*]}"
    printf '(deny file-read-data (require-all (require-any %s) (vnode-type REGULAR-FILE)))\n' "${deny[*]}"
    printf '(allow file-read* file-read-data file-write* %s)\n' "${rw[*]}"
    [ "${#ro[@]}" = 0 ] || printf '(allow file-read* file-read-data %s)\n(deny file-write* %s)\n' "${ro[*]}" "${ro[*]}"
    [ "${#gitw[@]}" = 0 ] || printf '(deny file-write* %s)\n' "${gitw[*]}"
    printf '(deny file-read* file-read-data process-exec %s)\n' "${exec[*]}"
    printf '(deny process-exec (regex #"/git-credential-[^/]*$"))\n'
    printf '(deny mach-lookup (global-name "com.apple.coreservices.launchservicesd") (global-name "com.apple.coreservices.appleevents"))\n'
    printf '(deny network-outbound)\n'
    [ "$net" != yes ] || printf '(allow network-outbound (remote tcp "*:443") (remote udp "*:53") (remote unix-socket (path-literal "/private/var/run/mDNSResponder")))\n'
    for p in ${ports//,/ }; do printf '(allow network-outbound (remote tcp "localhost:%s"))\n' "$p"; done
    [ "$net" != local ] || printf '(allow network-outbound (remote ip "localhost:*"))\n'
    [ "$harness" != claude ] || printf '(allow network-outbound (remote unix-socket (path-literal %s)))\n' "$(_fm_climb_sb "$(_fm_climb_real "$fence")/kc")"
  } > "$fence/sandbox.sb"
  [ "$harness" != claude ] || _fm_climb_keychain_start "$fence"
}

# The keychain relay. A Claude worker signs in through `security`, the
# keychain tool, which the fence cannot let it run: the tool reads the login
# keychain's file, and could read any item the tool itself stored there,
# gh's or git's included. So the fence's own `security` passes each call to
# this relay, running outside the fence on the socket <fence>/kc, which runs
# the real tool (FM_CLIMB_SECURITY in tests) only for find-, add-, and
# delete-generic-password on items whose service starts "Claude Code", with
# no keychain file named, and refuses anything else.
# shellcheck disable=SC2016 # the dollar signs are Perl's.
_FM_CLIMB_KEYCHAIN_RELAY='
use strict; use warnings; use IO::Socket::UNIX; use IPC::Open3; use Text::ParseWords; use Symbol qw(gensym);
my ($path, $tool) = @ARGV;
my %flags = ("find-generic-password" => {map { $_ => 1 } qw(-w -g)}, "add-generic-password" => {map { $_ => 1 } qw(-U)},
  "delete-generic-password" => {});
my %opts = map { $_ => 1 } qw(-a -s -l -D -j -c -C);
sub allowed {
  my @a = @_; my $c = shift(@a) // return 0; my $f = $flags{$c} or return 0; my $svc = 0;
  while (@a) {
    my $o = shift @a;
    if ($f->{$o}) { next }
    elsif ($opts{$o} || ($c eq "add-generic-password" && ($o eq "-w" || $o eq "-X"))) {
      my $v = shift(@a); return 0 unless defined $v;
      if ($o eq "-s") { return 0 unless $v =~ /^Claude Code/; $svc++ }
    } else { return 0 }
  }
  return $svc > 0;
}
unlink $path;
my $srv = IO::Socket::UNIX->new(Local => $path, Listen => 5) or exit 1;
while (my $c = $srv->accept) {
  my $n = <$c>; my @args;
  if (defined $n && $n =~ /^(\d+)\n$/ && $1 <= 64) { for (1 .. $1) { my $a = <$c>; last unless defined $a; chomp $a; push @args, $a } }
  my $in = do { local $/; <$c> } // "";
  my $ok = 0;
  if (@args && @args == ($n // 0) + 0) {
    if (@args == 1 && $args[0] eq "-i") {
      my @l = grep { /\S/ } split /\n/, $in;
      $ok = @l > 0 && !grep { !allowed(shellwords($_)) } @l;
    } else { $ok = allowed(@args) && $in eq "" }
  }
  my ($rc, $out, $err) = (1, "", "security: a climb worker may use only its own sign-in\n");
  if ($ok) {
    my $e = gensym; my $pid = open3(my $w, my $r, $e, $tool, @args);
    print $w $in; close $w;
    $out = do { local $/; <$r> } // ""; $err = do { local $/; <$e> } // "";
    waitpid($pid, 0); $rc = $? >> 8;
  }
  print $c "$rc " . length($out) . "\n" . $out . $err; close $c;
}'

# shellcheck disable=SC2016 # the dollar signs are Perl's.
_FM_CLIMB_KEYCHAIN_SHIM='#!/usr/bin/perl
use strict; use warnings; use IO::Socket::UNIX;
my $s = IO::Socket::UNIX->new(Peer => $ENV{FM_CLIMB_KEYCHAIN} // "") or do { print STDERR "security: the keychain is not available\n"; exit 1 };
exit 1 if grep { /\n/ } @ARGV;
print $s scalar(@ARGV), "\n", map({ "$_\n" } @ARGV);
if (grep { $_ eq "-i" } @ARGV) { local $/; my $in = <STDIN>; print $s $in if defined $in }
shutdown($s, 1);
my $h = <$s> // exit 1; my ($rc, $len) = $h =~ /^(\d+) (\d+)$/ or exit 1;
read($s, my $out, $len); my $err = do { local $/; <$s> } // "";
print $out; print STDERR $err; exit $rc;'

# _fm_climb_keychain_start <fence>: start the keychain relay on <fence>/kc,
# its process id in <fence>/kc.pid.
_fm_climb_keychain_start() {
  local fence=$1 k
  perl -e "$_FM_CLIMB_KEYCHAIN_RELAY" "$(_fm_climb_real "$fence")/kc" "${FM_CLIMB_SECURITY:-/usr/bin/security}" </dev/null >/dev/null 2>&1 &
  printf '%s\n' "$!" > "$fence/kc.pid"
  for k in 1 2 3 4 5 6 7 8 9 10; do [ ! -S "$fence/kc" ] || return 0; sleep 0.1; done
  return 1
}

# _fm_climb_fence_end <fence>: stop the fence's keychain relay, if any, and
# remove the fence.
_fm_climb_fence_end() {
  [ ! -f "$1/kc.pid" ] || kill "$(cat "$1/kc.pid")" 2>/dev/null || true
  rm -rf "${1:?}"
}

# _fm_climb_fenced_env <fence-dir> [harness] [ports]: fill FM_CLIMB_ENV with the prefix
# that runs a command in the fence's sandbox with a bare environment: HOME,
# USER, LOGNAME, SHELL, TERM, the locale, proxy and certificate settings, the
# harness's own ANTHROPIC_ (claude) or PI_ (pi) variables, and the names in
# FM_CLIMB_TEST_ENV (tests), nothing else; [ports], when given, as
# FM_CLIMB_PORTS; the fence's temp folder as TMPDIR, its empty gh config, its shims first on PATH, and no git credential helper.
# Fails when this machine has no sandbox (_fm_climb_sandbox).
_fm_climb_fenced_env() {
  local sandbox name re
  sandbox=$(_fm_climb_sandbox) || return 1
  re='^(HOME|USER|LOGNAME|SHELL|TERM|LANG|LC_[A-Z]+|HTTPS?_PROXY|https?_proxy|NO_PROXY|no_proxy|SSL_CERT_FILE|SSL_CERT_DIR|NODE_EXTRA_CA_CERTS)$'
  case "${2:-}" in
    claude) re="${re%)\$}|ANTHROPIC_[A-Z0-9_]+)\$" ;;
    pi) re="${re%)\$}|PI_[A-Z0-9_]+)\$" ;;
  esac
  FM_CLIMB_ENV=(env -i)
  while IFS= read -r name; do
    [[ $name =~ $re ]] || case " ${FM_CLIMB_TEST_ENV:-} " in *" $name "*) ;; *) continue ;; esac
    FM_CLIMB_ENV+=("$name=${!name}")
  done < <(compgen -e)
  FM_CLIMB_ENV+=(GIT_TERMINAL_PROMPT=0 GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0=
    "GH_CONFIG_DIR=$1/gh" "PATH=$1/bin:$PATH" "TMPDIR=$1/tmp" "CLAUDE_CODE_TMPDIR=$1/tmp" "FM_CLIMB_KEYCHAIN=$(_fm_climb_real "$1")/kc"
    ${3:+"FM_CLIMB_PORTS=$3"} "$sandbox" -f "$1/sandbox.sb")
}

# _fm_climb_worker_command <config> <harness> <model> <effort> <prompt-file> <role> <fence-dir> <state> <data> <own-dir>
# fills FM_CLIMB_ARGV and FM_CLIMB_STDIN with one headless worker run in the
# climb's sandbox that may read, write, and run commands in <own-dir>, or,
# when <role> is judge, only read it with read tools (no command or web
# tool; bin/fm-climb-judge-lib.sh); a scorer <role> may also connect to the
# climb's own ports named in FM_CLIMB_FENCE_PORTS, no other role; makes
# <fence-dir> its fence (_fm_climb_fence), with a copy of the prompt the
# worker reads; sets FM_CLIMB_WHY and fails when it cannot. With <fence-dir>
# /dev/null it only says whether it could (a climb's start). Call it
# directly, never in a command substitution.
_fm_climb_worker_command() {
  local config=$1 harness=$2 model=$3 effort=$4 prompt=$5 role=$6 fence=$7 state=${8:-} data=${9:-} workdir=${10:-} a mode=write ports=''
  local -a dirs=("$workdir")
  [ "$role" != judge ] || { mode=judge; dirs=(-- "$workdir"); }
  [ "$role" != scorer ] || ports=${FM_CLIMB_FENCE_PORTS:-}
  FM_CLIMB_WHY=
  if ! _fm_climb_sandbox >/dev/null; then
    FM_CLIMB_WHY='this machine has no worker sandbox (sandbox-exec, on macOS)'
    return 1
  fi
  if [ -d "$fence" ]; then
    cp "$prompt" "$fence/prompt.md" || { FM_CLIMB_WHY='its prompt cannot be copied into its fence'; return 1; }
    prompt=$fence/prompt.md
  fi
  FM_CLIMB_STDIN=$prompt
  if [ -n "${FM_CLIMB_WORKER:-}" ]; then
    FM_SR_CHECK_ARGV=("$FM_CLIMB_WORKER" "$role" "$harness" "$model" "$effort")
  elif ! _fm_sr_check_command "$config" "$harness" "$model" "$effort" "$prompt" "$mode"; then
    FM_CLIMB_WHY=$FM_SR_CHECK_WHY
    return 1
  else
    FM_CLIMB_STDIN=$FM_SR_CHECK_STDIN
  fi
  [ -d "$fence" ] || return 0
  # A worker account pin's own folder is the harness's folder, wherever it lives.
  FM_CLIMB_CLAUDE_DIR=${CLAUDE_CONFIG_DIR:-} FM_CLIMB_PI_DIR=${PI_CODING_AGENT_DIR:-}
  for a in "${FM_SR_CHECK_ARGV[@]}"; do
    case "$a" in
      PI_CODING_AGENT_DIR=?*) FM_CLIMB_PI_DIR=${a#*=} ;;
      CLAUDE_CONFIG_DIR=?*) FM_CLIMB_CLAUDE_DIR=${a#*=} ;;
    esac
  done
  if ! _fm_climb_fence "$fence" "$harness" "$state" "$data" "yes${ports:+:${ports// /,}}" "${dirs[@]}" \
    || ! _fm_climb_fenced_env "$fence" "$harness" "$ports"; then
    FM_CLIMB_WHY='its worker fence cannot be made'
    return 1
  fi
  FM_CLIMB_ARGV=("${FM_CLIMB_ENV[@]}" "${FM_SR_CHECK_ARGV[@]}")
}

# _fm_climb_usage <session-record>: the worker's tokens as JSON {input,
# output, cache_read, cache_write}, or null when the record holds none. Reads
# Claude's stream-json `result` event, else (a run still going, or stopped)
# the last usage of each of its assistant messages, else the sum of Pi's
# json-mode assistant `message_end` events; a line cut short is skipped.
_fm_climb_usage() {
  [ -s "$1" ] || { printf 'null\n'; return 0; }
  jq -Rsc '
    [split("\n")[] | fromjson? | objects] as $ev
    | ([$ev[] | select(.type == "result" and (.usage | type) == "object") | .usage] | last) as $c
    | ([$ev[] | select(.type == "assistant" and (.message.usage | type) == "object") | .message]
       | group_by(.id // "") | map(last.usage)) as $a
    | [$ev[] | select(.type == "message_end" and .message.role == "assistant" and (.message.usage | type) == "object") | .message.usage] as $p
    | if $c != null then
        {input: ($c.input_tokens // 0), output: ($c.output_tokens // 0),
         cache_read: ($c.cache_read_input_tokens // 0), cache_write: ($c.cache_creation_input_tokens // 0)}
      elif ($a | length) > 0 then
        {input: ([$a[].input_tokens // 0] | add), output: ([$a[].output_tokens // 0] | add),
         cache_read: ([$a[].cache_read_input_tokens // 0] | add), cache_write: ([$a[].cache_creation_input_tokens // 0] | add)}
      elif ($p | length) > 0 then
        {input: ([$p[].input // 0] | add), output: ([$p[].output // 0] | add),
         cache_read: ([$p[].cacheRead // 0] | add), cache_write: ([$p[].cacheWrite // 0] | add)}
      else null end' "$1" 2>/dev/null || printf 'null\n'
}

# _fm_climb_spent <usage-json>: the tokens that count toward the cap (input,
# output, cache write); 0 for null.
_fm_climb_spent() { printf '%s' "$1" | jq 'if . == null then 0 else .input + .output + .cache_write end' 2>/dev/null || printf '0\n'; }

# _fm_climb_run <seconds> <tokens> <record> <stdin> <cwd> <command>...: run one
# climb worker in <cwd>, its output into <record>, in a process group of its
# own, and stop the whole group once <seconds> pass or the record shows more
# than <tokens> tokens. Callers pass the tokens left less the reserve
# (_fm_climb_reserve), so a worker stopped there, with a call under way, ends
# within the cap. Status: the worker's own, 124 at the time bound, and
# 125 when its tokens passed <tokens>, whether it was stopped for that or
# ended first. Whatever it leaves running in its group is stopped after it.
_fm_climb_run() {
  local secs=$1 tokens=$2 record=$3 input=$4 cwd=$5 pid start rc=0 bound=0 k
  shift 5
  start=$(date +%s)
  # The worker writes into a pipe, never the record itself, which lies in a
  # folder its fence hides even from a file it holds open.
  ( cd "$cwd" && exec perl -e '
      my $rec = shift; setpgrp(0, 0); pipe(my $r, my $w) or exit 127;
      my $pid = fork // exit 127;
      if (!$pid) { close $r; open(STDOUT, ">&", $w) or exit 127; exec @ARGV or exit 127 }
      close $w; open(my $o, ">", $rec) or exit 127; $o->autoflush(1);
      # Until the worker ends; a process it left holding the pipe is no reason to wait.
      my ($st, $in, $b) = (-1, "");
      vec($in, fileno($r), 1) = 1;
      while (1) {
        if (select(my $ready = $in, undef, undef, 0.2) > 0) { sysread($r, $b, 65536) or last; print $o $b; next }
        if (waitpid($pid, 1) > 0) { $st = $?; while (select(my $x = $in, undef, undef, 0) > 0 && sysread($r, $b, 65536)) { print $o $b } last }
      }
      if ($st < 0) { waitpid($pid, 0); $st = $? }
      exit($st & 127 ? 128 + ($st & 127) : $st >> 8)' "$record" "$@" ) < "$input" 2>/dev/null &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    sleep 0.2
    if [ $(( $(date +%s) - start )) -ge "$secs" ]; then bound=124; break; fi
    if [ "$(_fm_climb_spent "$(_fm_climb_usage "$record")")" -gt "$tokens" ]; then bound=125; break; fi
  done
  if [ "$bound" != 0 ]; then
    kill -TERM -- "-$pid" 2>/dev/null
    for k in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
  fi
  wait "$pid" 2>/dev/null || rc=$?
  # Nothing the worker started outlives it.
  kill -KILL -- "-$pid" 2>/dev/null
  [ "$(_fm_climb_spent "$(_fm_climb_usage "$record")")" -le "$tokens" ] || bound=125
  [ "$bound" = 0 ] || return "$bound"
  return "$rc"
}

# _fm_climb_deadline <state> <id>: the second the climb's hours cap ends,
# from the task's start; FM_CLIMB_DEADLINE, when set, instead (the scoring of
# a review round's fixes, which comes after the climb). Every step measures
# its setup, its workers, its scorings, and whether a reading counts against
# this one deadline.
_fm_climb_deadline() {
  if [ -n "${FM_CLIMB_DEADLINE:-}" ]; then printf '%s\n' "$FM_CLIMB_DEADLINE"; return 0; fi
  awk -v f="$(fm_session_runner_get "$1" "$2" first)" -v h="$(fm_session_runner_get "$1" "$2" limit_hours)" \
    'BEGIN { printf "%d\n", (f == "" ? 0 : f) + int((h == "" ? 6 : h) * 3600) }'
}

# _fm_climb_left <state> <id> <now>: print the seconds and the tokens the
# climb has left under its hours and tokens caps, as "<seconds> <tokens>".
_fm_climb_left() {
  local limit used
  limit=$(fm_session_runner_get "$1" "$2" limit_tokens)
  used=$(fm_session_runner_get "$1" "$2" climb_tokens)
  printf '%d %d\n' "$(( $(_fm_climb_deadline "$1" "$2") - $3 ))" "$(( ${limit:-20000000} - ${used:-0} ))"
}

# _fm_climb_reserve: the tokens a worker keeps in reserve, two model calls'
# worth: one that may be under way when its record is read, and the next.
_fm_climb_reserve() { printf '%s\n' "$(( 2 * ${FM_CLIMB_CALL_TOKENS:-100000} ))"; }

# _fm_climb_bound <configured-seconds> <seconds-left>: the smaller; fails,
# printing nothing, when no second is left.
_fm_climb_bound() { local b=$1; [ "$2" -ge 1 ] || return 1; [ "$2" -ge "$b" ] || b=$2; printf '%s\n' "$b"; }

# _fm_climb_scorer_prompt <dir> <climb> [failure-reasons]: the scorer
# worker's instructions on stdout: the Scorer lines, the Score line, the
# targets, floors, paths, and the private note, never the Goal.
# shellcheck disable=SC2016 # the backticks are markdown in the prompt.
_fm_climb_scorer_prompt() {
  local dir=$1 climb=$2 reasons=${3:-} floors floor judged=''
  floors=$(_fm_sr_kv_all "$climb" floor)
  [ -n "$(_fm_sr_kv "$climb" score)" ] || judged=1
  printf 'You are writing the scorer for a climb: a build that tries to raise one score a round at a time, each change kept only when this scorer says it is better.\n'
  printf 'Another worker makes the changes later; it never sees your files or this folder, and you never change the project.\n\n'
  printf 'Your working folder is %s.\n' "$dir"
  printf 'start/ holds a clean copy of the project at its starting version. Read it; do not change it.\n'
  printf 'Write everything you deliver into scorer/, and write nowhere else.\n\n'
  printf '## What the spec asks the scorer to measure\n\n'
  [ -n "$judged" ] || printf 'Score: %s\n' "$(_fm_sr_kv "$climb" score)"
  printf 'Measures: %s\n' "$(_fm_sr_kv "$climb" measures)"
  printf 'Held-back rule: %s\n' "$(_fm_sr_kv "$climb" heldback_rule)"
  [ -z "$(_fm_sr_kv "$climb" capture)" ] || printf 'Capture: %s\n' "$(_fm_sr_kv "$climb" capture)"
  [ -n "$judged" ] || _fm_sr_kv_all "$climb" target | while read -r name num dir_; do printf 'Target %s: %s or %s\n' "$name" "$num" "$dir_"; done
  while IFS= read -r floor; do
    [ -n "$floor" ] || continue
    printf 'Floor %s: %s\n' "${floor%% *}" "${floor#* }"
  done <<< "$floors"
  printf 'May change (the only paths the builder may change): %s\n' "$(_fm_sr_kv_all "$climb" may_change | paste -sd ';' - | sed 's/;/; /g')"
  printf 'Locked (the builder may never change these): %s\n' "$(_fm_sr_kv_all "$climb" locked | paste -sd ';' - | sed 's/;/; /g' | grep . || printf 'none')"
  if [ -f "$dir/note.md" ]; then
    printf "\n## The architect's private note\n\n"
    cat "$dir/note.md"
    printf '\n'
  fi
  printf '\n## What to deliver in scorer/\n\n'
  if [ -n "$judged" ]; then
    _fm_climb_judged_deliverables "$climb" "$floors"
  else
    printf -- '- scorer/score: an executable run as `scorer/score <copy-folder> visible` or `scorer/score <copy-folder> held-back`, where <copy-folder> is a fresh clean copy of some version of the project. It scores that copy on the visible cases, or on the held-back cases the builder is never shown, and prints as its last line exactly `SCORE <number>; <floor>=pass|fail; ...`'
    if [ -n "$floors" ]; then
      printf ', naming every floor: %s' "$(printf '%s\n' "$floors" | cut -d ' ' -f 1 | paste -sd ' ' - | sed 's/ /, /g')"
    fi
    printf '.\n'
    printf -- '- scorer/worse.patch: a patch `git apply` takes on the starting version that makes it score clearly worse.\n'
    while IFS= read -r floor; do
      [ -n "$floor" ] || continue
      printf -- '- scorer/broken-%s.patch: a patch on the starting version that makes the %s floor fail.\n' "${floor%% *}" "${floor%% *}"
    done <<< "$floors"
    printf -- '- Anything else the score command needs, such as the held-back cases, also under scorer/.\n\n'
    printf 'Each scoring runs from this folder with no network, may read only scorer/ and the copy, and may write only the copy and its own temporary folder ($TMPDIR); so put everything it needs, dependencies included, under scorer/.\n'
    printf 'One scoring, setup included, should take under about two minutes. Score the starting copy yourself before you finish to see it works.\n'
    printf 'The score command must exit 0 whenever it prints its SCORE line, a failing floor included; any other exit status voids the reading. It names each floor once, must not change the copy it is given in a way that changes a second scoring, and must print no test output or failure text on its last line.\n'
  fi
  printf 'Do not use gh, GitHub, or any board; push nothing. End when the files are in scorer/.\n'
  if [ -n "$reasons" ]; then
    printf '\n## A first scorer failed its dry run\n\n%s\n\nWrite a new scorer that does not fail these checks.\n' "$reasons"
  fi
}

# fm_climb_scorer <config> <state> <data> <meta> <id> [failure-reasons]: run
# one scorer worker in the private folder, record it, and move on to the dry
# run. Prints scorer-ran, or scorer-unstartable after stopping the climb with
# the reason.
fm_climb_scorer() {
  local config=$1 state=$2 data=$3 meta=$4 id=$5 reasons=${6:-}
  local dir spec climb scorer model effort harness k prompt record fence started rc usage fresh secs left why=''
  dir=$(fm_session_runner_get "$state" "$id" climb_dir)
  spec=$(fm_session_runner_spec "$dir/spec.md")
  climb=$(fm_session_runner_climb "$dir/spec.md")
  scorer=$(_fm_sr_kv "$spec" scorer)
  model=$(_fm_sr_model "$scorer")
  effort=$(_fm_sr_effort "$scorer")
  harness=$(_fm_climb_harness "$config" "$meta" "$model")
  k=$(( $(fm_session_runner_get "$state" "$id" scorer_runs) + 1 ))
  mkdir -p "$dir/scorer" "$data/$id/climb"
  prompt=$data/$id/climb/scorer-$k.prompt.md
  record=$data/$id/climb/scorer-$k.jsonl
  _fm_climb_scorer_prompt "$dir" "$climb" "$reasons" > "$prompt"
  fence=$(mktemp -d "${TMPDIR:-/tmp}/fm-climb-fence.XXXXXX") || return 1
  # A judged climb's scorer worker tries its capture and serve commands on
  # ports of the climb's own.
  FM_CLIMB_PORTS='' FM_CLIMB_PORTS_LOCK=''
  if [ "$(_fm_sr_kv "$spec" climb)" = judged ] && ! _fm_climb_ports_take; then
    FM_CLIMB_WHY='none of its own ports, 47100 to 47199, is free'
    why=1
  elif ! FM_CLIMB_FENCE_PORTS=$FM_CLIMB_PORTS \
    _fm_climb_worker_command "$config" "$harness" "$model" "$effort" "$prompt" scorer "$fence" "$state" "$data" "$dir"; then
    why=1
  fi
  if [ -n "$why" ]; then
    _fm_climb_ports_give
    _fm_climb_fence_end "$fence"
    fm_session_runner_set "$state" "$id" "scorer_runs=$k"
    _fm_sr_stop "$state" "$data" "$id" "the climb's scorer worker on $model cannot start: ${FM_CLIMB_WHY}"
    printf 'scorer-unstartable\n'
    return 0
  fi
  started=$(date +%s)
  read -r secs left <<< "$(_fm_climb_left "$state" "$id" "$started")"
  left=$(( left - $(_fm_climb_reserve) ))
  if ! secs=$(_fm_climb_bound "$FM_CLIMB_SCORER_SECS" "$secs") || [ "$left" -lt 0 ]; then
    _fm_climb_ports_give
    _fm_climb_fence_end "$fence"
    _fm_climb_stop "$state" "$data" "$meta" "$id" "$(fm_climb_budget "$state" "$id" "$started") before its scorer worker could start"
    printf 'scorer-unstartable\n'
    return 0
  fi
  rc=0
  _fm_climb_run "$secs" "$left" "$record" "$FM_CLIMB_STDIN" "$dir" "${FM_CLIMB_ARGV[@]}" || rc=$?
  _fm_climb_ports_give
  _fm_climb_fence_end "$fence"
  usage=$(_fm_climb_usage "$record")
  fresh=$(_fm_climb_spent "$usage")
  _fm_climb_results "$dir" "$(jq -nc --argjson run "$k" --arg harness "$harness" --arg model "$model" --arg effort "$effort" \
    --argjson started "$started" --argjson ended "$(date +%s)" --argjson exit "$rc" --argjson tokens "$usage" \
    '{kind: "scorer", run: $run, harness: $harness, model: $model, effort: $effort, started: $started, ended: $ended, exit: $exit, tokens: $tokens}')"
  fm_session_runner_set "$state" "$id" "scorer_runs=$k" "scorer_exit=$rc" phase=climb-dryrun \
    "climb_tokens=$(( $(fm_session_runner_get "$state" "$id" climb_tokens) + fresh ))"
  if [ "$usage" = null ]; then
    _fm_sr_stop "$state" "$data" "$id" "the tokens the climb's scorer worker used cannot be read from its session record, so the climb cannot keep its token cap"
    printf 'scorer-unaccounted\n'
    return 0
  fi
  printf 'scorer-ran\n'
}

# _fm_climb_lock_list <dir>: "<sha256>  scorer/<path>" for every scorer file,
# sorted by path. Fails, printing nothing, when scorer/ holds anything but
# plain files and folders (a symbolic link, a device), a name with a line
# break, nothing at all, or a file or folder it cannot read.
_fm_climb_lock_list() {
  perl -MFile::Find -MDigest::SHA -e '
    my (@out, $bad);
    local $SIG{__WARN__} = sub { $bad = 1 };
    chdir $ARGV[0] or exit 1;
    lstat "scorer" && -d _ or exit 1;
    find({ no_chdir => 1, wanted => sub {
      my $p = $File::Find::name;
      return if $bad;
      lstat $p or do { $bad = 1; return };
      return if -d _;
      if (!-f _ || $p =~ /\n/) { $bad = 1; return }
      my $d = Digest::SHA->new(256);
      eval { $d->addfile($p, "b"); 1 } or do { $bad = 1; return };
      push @out, $d->hexdigest . "  $p";
    } }, "scorer");
    exit 1 if $bad || !@out;
    print "$_\n" for sort @out;' "$1"
}

# fm_climb_lock <state> <id> <dir>: make the scorer files read-only, write
# their fingerprints to <dir>/lock, and keep lock's own fingerprint as
# climb_lock in the run record.
fm_climb_lock() {
  local state=$1 id=$2 dir=$3 list sum
  list=$(_fm_climb_lock_list "$dir") || return 1
  find "$dir/scorer" -type f -exec chmod a-w {} + 2>/dev/null || return 1
  rm -f "$dir/lock"
  printf '%s\n' "$list" > "$dir/lock" || return 1
  chmod a-w "$dir/lock"
  sum=$(_fm_climb_sha "$dir/lock") || return 1
  fm_session_runner_set "$state" "$id" "climb_lock=$sum"
}

# fm_climb_lock_ok <state> <id> <dir>: succeed while the scorer is as locked
# (or not yet locked); else print what changed and fail.
fm_climb_lock_ok() {
  local state=$1 id=$2 dir=$3 want sum list
  want=$(fm_session_runner_get "$state" "$id" climb_lock)
  [ -n "$want" ] || return 0
  sum=$(_fm_climb_sha "$dir/lock" 2>/dev/null) || sum=
  if [ "$sum" != "$want" ]; then
    printf "the scorer's lock list %s/lock changed or is gone\n" "$dir"
    return 1
  fi
  if ! list=$(_fm_climb_lock_list "$dir"); then
    printf 'a scorer file in %s/scorer cannot be read or is no longer a plain file\n' "$dir"
    return 1
  fi
  if [ "$list" != "$(cat "$dir/lock")" ]; then
    printf 'a scorer file in %s/scorer changed, appeared, or went missing since the lock\n' "$dir"
    return 1
  fi
  return 0
}

# Scores are decimals as the scorer prints them, and every decision on them
# is exact (Math::BigFloat), never rounded; only the board rounds, to show.
# _fm_climb_gap <a> <b>: |a - b|.  _fm_climb_mid <a> <b>: their middle.
_fm_climb_gap() { perl -MMath::BigFloat -e 'print Math::BigFloat->new($ARGV[0])->bsub($ARGV[1])->babs->bstr, "\n"' -- "$1" "$2"; }
_fm_climb_mid() { perl -MMath::BigFloat -e 'print Math::BigFloat->new($ARGV[0])->badd($ARGV[1])->bmul("0.5")->bstr, "\n"' -- "$1" "$2"; }

# _fm_climb_better <a> <b> <lower|higher> <margin>: succeed when score <a> is
# better than <b> by more than <margin> in the Score line's direction.
_fm_climb_better() {
  perl -MMath::BigFloat -e '
    my ($a, $b, $d, $m) = map { Math::BigFloat->new($_) } @ARGV[0, 1], 0, $ARGV[3];
    my $g = $ARGV[2] eq "lower" ? $b->copy->bsub($a) : $a->copy->bsub($b);
    exit($g->bcmp($m) > 0 ? 0 : 1)' -- "$1" "$2" "$3" "$4"
}

# fm_climb_score <state> <id> <worktree> <rev> <visible|held-back> <label> [patch]:
# score a fresh clean copy of <rev>, with <patch> applied when given, with
# the climb's scorer, and append the scoring to the folder's results. Prints
# score=, failed= (the failing floors, comma-separated), line= (the reading
# as `SCORE <n>; <floor>=pass|fail; ...` in the spec's floor order),
# seconds=, and why= for a void reading, one of a fixed set of reasons, with
# detail= what in the scorer's own output made it void, which only the
# private records and the scorer worker see. Status 0 is a reading, 1 a void
# one, 2 a lock that no longer holds (stop the climb).
fm_climb_score() {
  local state=$1 id=$2 wt=$3 rev=$4 set=$5 label=$6 patch=${7:-}
  local dir why broken tmp started secs rc=0 last re score rest name verdict line failed='' status=0 left limit deadline hours detail='' word=SCORE
  dir=$(fm_session_runner_get "$state" "$id" climb_dir)
  [ "$(_fm_sr_kv "$(fm_session_runner_spec "$dir/spec.md")" climb)" != judged ] || word=FLOORS
  if ! why=$(fm_climb_lock_ok "$state" "$id" "$dir"); then
    printf 'why=%s\n' "$why"
    return 2
  fi
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-climb-copy.XXXXXX") || { printf 'why=no temporary folder for a clean copy\n'; return 1; }
  started=$(date +%s)
  # One deadline covers the copy, the scoring, and whether its reading counts.
  deadline=$(_fm_climb_deadline "$state" "$id")
  hours=$(fm_session_runner_get "$state" "$id" limit_hours)
  mkdir -p "$tmp/copy"
  if ! left=$(_fm_climb_bound "$FM_CLIMB_SCORE_LIMIT" "$(( deadline - started ))"); then
    why="the climb had no time left under its limit of $hours hours"
  elif ! _fm_climb_materialize "$wt" "$rev" "$tmp/copy" "$left"; then
    why="commit $rev cannot be copied within the time left"
  elif [ -n "$patch" ] && ! ( cd "$tmp/copy" && GIT_CEILING_DIRECTORIES=$tmp git apply "$patch" ) >/dev/null 2>&1; then
    why="$(basename "$patch") does not apply to commit $rev"
  # The scorer, and every program it runs on the copy, may read only scorer/,
  # write only the copy, and reach no network.
  elif ! _fm_climb_fence "$tmp/fence" '' "$state" "${dir%/climbs/*}" no "$tmp/copy" -- "$dir/scorer" || ! _fm_climb_fenced_env "$tmp/fence"; then
    why='its sandbox cannot be made'
  elif ! limit=$(_fm_climb_bound "$FM_CLIMB_SCORE_LIMIT" "$(( deadline - $(date +%s) ))"); then
    why="the climb reached its limit of $hours hours before the scoring could start"
  else
    ( cd "$dir" && fm_run_timed "$limit" "${FM_CLIMB_ENV[@]}" "$dir/scorer/score" "$tmp/copy" "$set" \
        < /dev/null > "$tmp/fence/out" 2>/dev/null ) || rc=$?
    why=
    if [ "$(date +%s)" -gt "$deadline" ] || { [ "$rc" = 124 ] && [ "$limit" -lt "$FM_CLIMB_SCORE_LIMIT" ]; }; then
      why="the climb reached its limit of $hours hours during the scoring"
    elif [ "$rc" = 124 ]; then
      why="the scoring took longer than its limit of $FM_CLIMB_SCORE_LIMIT seconds"
    elif [ "$rc" != 0 ]; then
      why="the score command ended with exit status $rc"
    else
      last=$(grep . "$tmp/fence/out" | tail -n 1)
      re='^SCORE (-?[0-9]+(\.[0-9]+)?)(;.*)?$'
      [ "$word" = SCORE ] || re='^FLOORS()()(;.*)?$'
      if [[ $last =~ $re ]]; then
        score=${BASH_REMATCH[1]}
        rest=${BASH_REMATCH[3]}
        line="$word${score:+ $score}"
        # Each floor once, as <floor>=pass or <floor>=fail, and nothing else.
        detail=$(printf '%s\n' "${rest#;}" | tr ';' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' \
          | awk -v floors="$(_fm_sr_kv_all "$(fm_session_runner_climb "$dir/spec.md")" floor | cut -d ' ' -f 1 | paste -sd ' ' -)" '
            BEGIN { n = split(floors, f, " "); for (i = 1; i <= n; i++) known[f[i]] = 1 }
            $0 == "" && NR == 1 { next }
            !/^[a-z][a-z0-9-]*=(pass|fail)$/ { print "its last line has \"" $0 "\", not <floor>=pass|fail"; exit }
            { split($0, kv, "="); if (!(kv[1] in known)) { print "its last line names " kv[1] ", which is not a floor of the spec"; exit }
              if (kv[1] in seen) { print "its last line names the " kv[1] " floor twice"; exit }
              seen[kv[1]] = kv[2] }
            END { for (i = 1; i <= n; i++) if (!(f[i] in seen)) { print "its last line names no pass or fail for the " f[i] " floor"; exit } }')
        # What the scorer printed stays in the private records; the reason
        # given anywhere else is this fixed one.
        [ -z "$detail" ] || why='its last line does not name each floor of the spec once, as <floor>=pass or <floor>=fail'
        if [ -z "$why" ]; then
          while IFS= read -r name; do
            [ -n "$name" ] || continue
            verdict=$(printf '%s\n' "${rest#;}" | tr ';' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | sed -n "s/^$name=//p")
            line="$line; $name=$verdict"
            [ "$verdict" = pass ] || failed=${failed:+$failed,}$name
          done < <(_fm_sr_kv_all "$(fm_session_runner_climb "$dir/spec.md")" floor | cut -d ' ' -f 1)
        fi
      else
        why="its last line is not $word$([ "$word" = FLOORS ] || printf ' <number>'); <floor>=pass|fail; ... (exit status $rc)"
      fi
    fi
  fi
  secs=$(( $(date +%s) - started ))
  chmod -R u+w "$tmp" 2>/dev/null
  rm -rf "${tmp:?}"
  if [ -n "$why" ]; then
    score='' line='' failed='' status=1
  fi
  _fm_climb_results "$dir" "$(jq -nc --arg label "$label" --arg set "$set" --arg rev "$rev" --arg patch "${patch:+$(basename "$patch")}" \
    --arg score "$score" --arg failed "$failed" --argjson seconds "$secs" --arg why "$why" --arg detail "$detail" '
    {kind: "scoring", label: $label, set: $set, rev: $rev, patch: (if $patch == "" then null else $patch end),
     score: (if $score == "" then null else ($score | tonumber) end),
     failed: ($failed | split(",") | map(select(. != ""))), seconds: $seconds,
     reading: (if $why == "" then "ok" else "void" end), why: (if $why == "" then null else $why end),
     detail: (if $detail == "" then null else $detail end)}')"
  if ! broken=$(fm_climb_lock_ok "$state" "$id" "$dir"); then
    printf 'why=%s\n' "$broken"
    return 2
  fi
  printf 'score=%s\nfailed=%s\nline=%s\nseconds=%s\nwhy=%s\ndetail=%s\n' "$score" "$failed" "$line" "$secs" "$why" "${detail//$'\n'/ }"
  return "$status"
}

# _fm_climb_dry <label> <set> [patch]: one dry-run scoring of the start into
# FM_CLIMB_OUT; its status is fm_climb_score's. Reads the dry run's locals,
# keeps the slowest visible scoring's seconds in its `slow`, and what made a
# reading void in its `details`.
_fm_climb_dry() {
  local rc=0 t
  FM_CLIMB_OUT=$(fm_climb_score "$state" "$id" "$wt" "$rev" "$2" "$1" ${3:+"$3"}) || rc=$?
  t=$(_fm_sr_kv "$FM_CLIMB_OUT" detail)
  [ -z "$t" ] || details+=("$1 ($2): $t")
  t=$(_fm_sr_kv "$FM_CLIMB_OUT" seconds)
  [ "$2" != visible ] || [ -z "$t" ] || [ "$t" -le "$slow" ] || slow=$t
  return "$rc"
}

# _fm_climb_dry_floors <format>: add a dry-run reason, from <format> with the
# floor's name, for each floor the last dry-run scoring failed.
_fm_climb_dry_floors() {
  local f
  for f in $(printf '%s\n' "$(_fm_sr_kv "$FM_CLIMB_OUT" failed)" | tr , ' '); do
    # shellcheck disable=SC2059 # the format is the caller's own text.
    reasons+=("$(printf "$1" "$f")")
  done
}

# _fm_climb_dry_slow: when the slowest visible dry-run scoring so far took
# over climb-score-seconds and the spec has no Gates for release yes for a
# slow scorer, stop the climb, print dryrun-slow, and succeed.
_fm_climb_dry_slow() {
  [ "$slow" -gt "$FM_CLIMB_SCORE_SECS" ] && [ "$(_fm_sr_kv "$climb" gate_slow_scorer)" != 1 ] || return 1
  _fm_sr_stop "$state" "$data" "$id" "one scoring took $slow seconds, over the $FM_CLIMB_SCORE_SECS seconds a climb's scoring may take (climb-score-seconds); to run it anyway, add the line \`Slow scorer: Josh's yes\` under the spec's Gates for release once the captain agrees to a scorer that takes about $(( (slow + 59) / 60 )) minutes"
  printf 'dryrun-slow\n'
}

# fm_climb_dryrun <state> <data> <meta> <id>: the dry run (header). Prints
# dryrun-passed, dryrun-retry (a fresh scorer worker runs next),
# dryrun-failed or dryrun-slow (the climb is stopped).
fm_climb_dryrun() {
  local state=$1 data=$2 meta=$3 id=$4
  local dir wt rev climb sdir names f k reasons=() details=() v1 v2 h1 h2 line1 secs='' slow=0 noise start hb_noise hb_start w why rc first
  dir=$(fm_session_runner_get "$state" "$id" climb_dir)
  wt=$(fm_meta_get "$meta" worktree)
  rev=$(fm_session_runner_get "$state" "$id" start_rev)
  k=$(fm_session_runner_get "$state" "$id" scorer_runs)
  climb=$(fm_session_runner_climb "$dir/spec.md")
  sdir=$(_fm_sr_kv "$climb" score_dir)
  names=$(_fm_sr_kv_all "$climb" floor | cut -d ' ' -f 1)
  [ -f "$dir/scorer/score" ] && [ ! -L "$dir/scorer/score" ] && [ -x "$dir/scorer/score" ] \
    || reasons+=("scorer/score is missing, not executable, or not a plain file")
  while IFS= read -r f; do
    reasons+=("$f is not a plain file or folder, so the lock could not hold it")
  done < <(cd "$dir" 2>/dev/null && find scorer ! -type f ! -type d -print 2>/dev/null)
  [ -f "$dir/scorer/worse.patch" ] || reasons+=("scorer/worse.patch is missing")
  for f in $names; do
    [ -f "$dir/scorer/broken-$f.patch" ] || reasons+=("scorer/broken-$f.patch is missing")
  done
  if [ "${#reasons[@]}" -gt 0 ] && [ "$(fm_session_runner_get "$state" "$id" scorer_exit)" != 0 ]; then
    reasons+=("the scorer worker ended with exit status $(fm_session_runner_get "$state" "$id" scorer_exit)")
  fi
  if [ "${#reasons[@]}" -eq 0 ]; then
    if ! _fm_climb_dry dry-start visible; then
      reasons+=("scoring the starting version: $(_fm_sr_kv "$FM_CLIMB_OUT" why)")
    else
      v1=$(_fm_sr_kv "$FM_CLIMB_OUT" score)
      line1=$(_fm_sr_kv "$FM_CLIMB_OUT" line)
      secs=$(_fm_sr_kv "$FM_CLIMB_OUT" seconds)
      # A slow first scoring stops the dry run at once.
      _fm_climb_dry_slow && return 0
      _fm_climb_dry_floors 'the starting version fails the %s floor'
      if _fm_climb_dry dry-start visible; then
        v2=$(_fm_sr_kv "$FM_CLIMB_OUT" score)
        _fm_climb_dry_floors 'the starting version fails the %s floor on its second scoring'
      else
        reasons+=("scoring the starting version a second time: $(_fm_sr_kv "$FM_CLIMB_OUT" why)")
      fi
    fi
    if _fm_climb_dry dry-start held-back; then
      h1=$(_fm_sr_kv "$FM_CLIMB_OUT" score)
      _fm_climb_dry_floors 'the starting version fails the %s floor on the held-back cases'
    else
      reasons+=("scoring the starting version on the held-back cases: $(_fm_sr_kv "$FM_CLIMB_OUT" why)")
    fi
    if _fm_climb_dry dry-start held-back; then
      h2=$(_fm_sr_kv "$FM_CLIMB_OUT" score)
      _fm_climb_dry_floors 'the starting version fails the %s floor on the held-back cases, scored a second time'
    else
      reasons+=("scoring the starting version on the held-back cases a second time: $(_fm_sr_kv "$FM_CLIMB_OUT" why)")
    fi
    if [ -n "${v2:-}" ]; then
      noise=$(_fm_climb_gap "$v1" "$v2")
      start=$(_fm_climb_mid "$v1" "$v2")
      ! _fm_climb_target_met "$climb" "$start" \
        || reasons+=("the starting version already meets its target, scoring $start")
      if ! _fm_climb_dry dry-worse visible "$dir/scorer/worse.patch"; then
        reasons+=("scoring the known-worse copy: $(_fm_sr_kv "$FM_CLIMB_OUT" why)")
      else
        w=$(_fm_sr_kv "$FM_CLIMB_OUT" score)
        _fm_climb_better "$start" "$w" "$sdir" "$noise" \
          || reasons+=("the known-worse copy (worse.patch) scored $w, not worse than the starting version's $start by more than the noise of $noise")
      fi
    fi
    for f in $names; do
      if ! _fm_climb_dry "dry-broken-$f" visible "$dir/scorer/broken-$f.patch"; then
        reasons+=("scoring the broken-$f copy: $(_fm_sr_kv "$FM_CLIMB_OUT" why)")
      else
        case ",$(_fm_sr_kv "$FM_CLIMB_OUT" failed)," in
          *",$f,"*) ;;
          *) reasons+=("broken-$f.patch did not make the $f floor fail") ;;
        esac
      fi
    done
    # Every visible scoring is a round's scoring, so the slowest one decides.
    [ -z "$secs" ] || ! _fm_climb_dry_slow || return 0
  fi
  if [ "${#reasons[@]}" -gt 0 ]; then
    printf '%s\n' "${reasons[@]}" > "$dir/dryrun-$k.why"
    # The scorer's own output, for the next scorer worker only.
    [ "${#details[@]}" = 0 ] || printf '%s\n' "${details[@]}" > "$dir/dryrun-$k.detail"
    why=$(printf '%s; ' "${reasons[@]}")
    why=${why%; }
    _fm_climb_results "$dir" "$(printf '%s\n' "${reasons[@]}" | jq -Rsc --argjson run "$k" '{kind: "dryrun", run: $run, passed: false, why: (split("\n") | map(select(. != "")))}')"
    if [ "$k" -lt 2 ]; then
      rm -rf "${dir:?}/scorer.failed-$k"
      mv "$dir/scorer" "$dir/scorer.failed-$k"
      fm_session_runner_set "$state" "$id" phase=climb-scorer
      printf 'dryrun-retry\n'
      return 0
    fi
    first=$(paste -sd ';' "$dir/dryrun-$((k - 1)).why" 2>/dev/null | sed 's/;/; /g')
    _fm_sr_stop "$state" "$data" "$id" "the climb's scorer failed its dry run twice: first ${first:-for reasons not kept}; then $why"
    printf 'dryrun-failed\n'
    return 0
  fi
  hb_noise=$(_fm_climb_gap "$h1" "$h2")
  hb_start=$(_fm_climb_mid "$h1" "$h2")
  if ! fm_climb_lock "$state" "$id" "$dir"; then
    _fm_sr_stop "$state" "$data" "$id" "the climb's scorer passed its dry run but cannot be locked in $dir"
    printf 'dryrun-failed\n'
    return 0
  fi
  rc=${line1#SCORE "$v1"}
  _fm_climb_results "$dir" "$(jq -nc --argjson run "$k" --argjson start "$start" --argjson noise "$noise" \
    --argjson hb_start "$hb_start" --argjson hb_noise "$hb_noise" --argjson seconds "$slow" \
    '{kind: "dryrun", run: $run, passed: true, start: $start, noise: $noise, hb_start: $hb_start, hb_noise: $hb_noise, seconds: $seconds}')"
  fm_session_runner_set "$state" "$id" phase=climb-round "start_score=$start" "noise=$noise" "hb_start=$hb_start" \
    "hb_noise=$hb_noise" "score_secs=$slow" "best=$start" "best_rev=$rev" "best_line=SCORE $start$rc" rounds=0 flat=0 void=0
  printf 'dryrun-passed\n'
}

# _fm_climb_paths <climb> <key>: the path lines of <key> (may_change, locked).
_fm_climb_paths() { _fm_sr_kv_all "$1" "$2" | grep .; }

# _fm_climb_path_in <file> <paths>: succeed when <file> is one of <paths> or
# lies under one of them; the path `.` is the whole project.
_fm_climb_path_in() {
  local p
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    [ "$p" != . ] || return 0
    case "$1" in "$p" | "$p"/*) return 0 ;; esac
  done <<< "$2"
  return 1
}

# fm_climb_round_prompt <spec-file> <climb> <best-line> <results>: the
# builder worker's instructions on stdout, in place of the item-by-item ones:
# the spec's Builder part word for word (or, without one, its Goal, Score and
# Screen lines), the score line of the best version so far, how the last few
# rounds ended (from the folder's results: kept, undone, no change or void,
# with only their score lines), the paths it may and may not change, and the
# rules. Never the round number, a target, the noise, the Scorer or Judges
# part, anything held back, a failure's text, or a private path.
# shellcheck disable=SC2016 # the backticks are markdown in the prompt.
fm_climb_round_prompt() {
  local spec=$1 climb=$2 best=$3 results=$4 part locked k earlier=''
  locked=$(_fm_climb_paths "$climb" locked | paste -sd ';' - | sed 's/;/; /g')
  if [ -n "$(_fm_sr_kv "$climb" score)" ]; then
    printf 'You are improving this project toward one goal by making one focused change. A scorer you cannot see measures each change; a change is kept only when it scores better and every floor still passes.\n\n'
  else
    printf 'You are improving this project toward one goal by making one focused change. Judges you cannot see compare each change with the version you start from; a change is kept only when both prefer it, no score of theirs falls, and every floor still passes.\n\n'
  fi
  if part=$(fm_session_runner_climb_part "$spec" builder); then
    printf 'What to improve:\n\n%s\n\n' "$part"
  else
    for k in goal score screen; do
      [ -z "$(_fm_sr_kv "$climb" "$k")" ] || printf '%s: %s\n' "$(printf '%s' "${k:0:1}" | tr '[:lower:]' '[:upper:]')${k:1}" "$(_fm_sr_kv "$climb" "$k")"
    done
    printf '\n'
  fi
  printf 'The best version so far, which is the project as you find it, scored: %s\n' "$best"
  [ ! -s "$results" ] || earlier=$(jq -r 'select(.kind == "round") | if .outcome == "kept" then "- kept; it scored \(.line)"
      elif .outcome == "undone" and .line != null then "- undone; it scored \(.line)"
      elif .outcome == "undone" then "- undone before scoring, because it changed a path it may not change (\(.why | sub("^.*may not: "; "")))"
      elif .outcome == "no-change" then "- it changed nothing"
      else "- void; it did not end cleanly, or its change could not be scored" end' "$results" 2>/dev/null | tail -n 5)
  [ -z "$earlier" ] || printf '\nHow the last few changes before yours ended, oldest first (kept changes are already in the project; undone ones are gone):\n%s\n' "$earlier"
  printf '\nYou may change only these paths: %s\n' "$(_fm_climb_paths "$climb" may_change | paste -sd ';' - | sed 's/;/; /g')"
  printf 'Never change these paths: %s\n\n' "${locked:-none}"
  printf 'Make one focused change toward the goal, then end. A change outside the paths you may change, or inside one you may not, is undone without scoring.\n'
  printf 'Do not commit; the runner commits your change. Do not look for, run, or guess at the scorer.\n'
  printf 'Do not use gh, GitHub, or any board; push nothing.\n'
}

# _fm_climb_snapshot <wt> <message>: print a new commit holding the project
# copy exactly as it is, tracked and untracked files alike (not ignored
# ones), whose parent is whatever HEAD is, with a second parent holding the
# copy's index, what was staged, whenever that differs from HEAD; it touches
# neither the copy, its index, nor any branch. Fails when it cannot, an index
# with an unresolved conflict included.
_fm_climb_snapshot() {
  local wt=$1 msg=$2 idx real head tree itree c rc=1
  local -a staged=()
  idx=$(mktemp "${TMPDIR:-/tmp}/fm-climb-index.XXXXXX") || return 1
  rm -f "$idx"
  real=$(git -C "$wt" rev-parse --git-path index 2>/dev/null) || real=
  case "$real" in '' | /*) ;; *) real=$wt/$real ;; esac
  if head=$(git -C "$wt" rev-parse --verify -q 'HEAD^{commit}') \
    && itree=$(if [ -f "$real" ]; then cp "$real" "$idx.real" && GIT_INDEX_FILE=$idx.real git -C "$wt" write-tree; \
      else git -C "$wt" rev-parse "$head^{tree}"; fi) \
    && GIT_INDEX_FILE=$idx git -C "$wt" read-tree "$head" \
    && GIT_INDEX_FILE=$idx git -C "$wt" add -A >/dev/null 2>&1 \
    && tree=$(GIT_INDEX_FILE=$idx git -C "$wt" write-tree); then
    if [ "$itree" = "$(git -C "$wt" rev-parse "$head^{tree}")" ] \
      || staged=(-p "$(git -C "$wt" commit-tree "$itree" -p "$head" -m "$msg: its index")"); then
      c=$(git -C "$wt" commit-tree "$tree" -p "$head" "${staged[@]+"${staged[@]}"}" -m "$msg") && rc=0
    fi
  fi
  [ "$rc" != 0 ] || printf '%s\n' "$c"
  rm -f "$idx" "$idx.real"
  return "$rc"
}

# _fm_climb_round_undo <wt> <branch> <best-rev>: put the project copy back on
# its branch at the best version, clean. The round's work must already be
# kept (_fm_climb_snapshot); fails when the copy cannot be put back.
_fm_climb_round_undo() {
  local wt=$1 branch=$2 best=$3
  git -C "$wt" checkout -q -f "$branch" >/dev/null 2>&1 || return 1
  git -C "$wt" reset -q --hard "$best" >/dev/null 2>&1 && git -C "$wt" clean -fdq >/dev/null 2>&1 || return 1
  [ "$(git -C "$wt" rev-parse --verify -q HEAD 2>/dev/null)" = "$best" ] && [ -z "$(git -C "$wt" status --porcelain 2>/dev/null)" ]
}

# fm_climb_round <config> <state> <data> <meta> <id>: run one round (header)
# and record it in the folder's results, data/<id>/sessions.jsonl, and the
# run record (rounds, flat, void, best, best_rev, best_line, climb_tokens).
# Prints round-kept, round-undone, round-no-change, round-void, or
# round-stopped after stopping the climb with the reason.
fm_climb_round() {
  local config=$1 state=$2 data=$3 meta=$4 id=$5
  local dir wt branch best best_rev best_line noise r spec climb build model effort harness prompt record fence
  local started ended rc=0 usage fresh=0 secs left head tip committed phys rec_dir snap stuck outcome='' why='' score='' line='' failed='' out src f bad='' n flat void ref
  local values='' verdict=''
  dir=$(fm_session_runner_get "$state" "$id" climb_dir)
  wt=$(fm_meta_get "$meta" worktree)
  branch=$(fm_meta_get "$meta" branch)
  best=$(fm_session_runner_get "$state" "$id" best)
  best_rev=$(fm_session_runner_get "$state" "$id" best_rev)
  best_line=$(fm_session_runner_get "$state" "$id" best_line)
  noise=$(fm_session_runner_get "$state" "$id" noise)
  r=$(( $(fm_session_runner_get "$state" "$id" rounds) + 1 ))
  ref=refs/climb/$id/round-$r
  head=$(git -C "$wt" symbolic-ref -q --short HEAD 2>/dev/null) || head=
  tip=$(git -C "$wt" rev-parse --verify -q "refs/heads/$branch^{commit}" 2>/dev/null) || tip=
  if [ "$head" != "$branch" ] || [ "$tip" != "$best_rev" ] || [ -n "$(git -C "$wt" status --porcelain 2>/dev/null)" ]; then
    _fm_sr_stop "$state" "$data" "$id" "round $r cannot start: the project copy $wt is not the branch $branch, clean, at the best version $best_rev"
    printf 'round-stopped\n'
    return 0
  fi
  spec=$(fm_session_runner_spec "$dir/spec.md")
  climb=$(fm_session_runner_climb "$dir/spec.md")
  build=$(_fm_sr_kv "$spec" build)
  model=$(_fm_sr_model "$build")
  effort=$(_fm_sr_effort "$build")
  harness=$(_fm_climb_harness "$config" "$meta" "$model")
  mkdir -p "$data/$id/climb"
  prompt=$data/$id/climb/r$r.prompt.md
  record=$data/$id/climb/r$r.jsonl
  fm_climb_round_prompt "$dir/spec.md" "$climb" "$best_line" "$dir/results" > "$prompt"
  fence=$(mktemp -d "${TMPDIR:-/tmp}/fm-climb-fence.XXXXXX") || return 1
  if ! _fm_climb_worker_command "$config" "$harness" "$model" "$effort" "$prompt" builder "$fence" "$state" "$data" "$wt"; then
    _fm_climb_fence_end "$fence"
    _fm_sr_stop "$state" "$data" "$id" "the climb's builder worker on $model cannot start: ${FM_CLIMB_WHY}"
    printf 'round-stopped\n'
    return 0
  fi
  started=$(date +%s)
  read -r secs left <<< "$(_fm_climb_left "$state" "$id" "$started")"
  left=$(( left - $(_fm_climb_reserve) ))
  if ! secs=$(_fm_climb_bound "$FM_CLIMB_ROUND_SECS" "$secs") || [ "$left" -lt 0 ]; then
    _fm_climb_fence_end "$fence"
    _fm_climb_stop "$state" "$data" "$meta" "$id" "$(fm_climb_budget "$state" "$id" "$started") before round $r's builder could start"
    printf 'round-stopped\n'
    return 0
  fi
  _fm_climb_run "$secs" "$left" "$record" "$FM_CLIMB_STDIN" "$wt" "${FM_CLIMB_ARGV[@]}" || rc=$?
  ended=$(date +%s)
  _fm_climb_fence_end "$fence"
  usage=$(_fm_climb_usage "$record")
  fresh=$(_fm_climb_spent "$usage")
  # The copy as the builder left it is kept before anything is judged or undone.
  if ! snap=$(_fm_climb_snapshot "$wt" "climb round $r, as the builder left it"); then
    _fm_sr_stop "$state" "$data" "$id" "round $r's work cannot be saved before it is judged, so the project copy $wt is left as the builder left it"
    printf 'round-stopped\n'
    return 0
  fi
  if [ "$(git -C "$wt" rev-parse "$snap^{tree}")" != "$(git -C "$wt" rev-parse "$best_rev^{tree}")" ] \
    || [ "$(git -C "$wt" rev-parse "$snap^")" != "$best_rev" ] || git -C "$wt" rev-parse -q --verify "$snap^2" >/dev/null; then
    if ! git -C "$wt" update-ref "$ref" "$snap"; then
      _fm_sr_stop "$state" "$data" "$id" "round $r's work cannot be kept under $ref, so the project copy $wt is left as the builder left it"
      printf 'round-stopped\n'
      return 0
    fi
  fi
  head=$(git -C "$wt" symbolic-ref -q --short HEAD 2>/dev/null) || head=
  committed=0
  if [ "$head" = "$branch" ] && [ -n "$(git -C "$wt" status --porcelain 2>/dev/null)" ]; then
    { git -C "$wt" add -A && git -C "$wt" commit -q --no-verify -m "climb round $r"; } >/dev/null 2>&1 || committed=1
  fi
  phys=$(cd "$dir" 2>/dev/null && pwd -P) || phys=$dir
  rec_dir=$(cd "$data/$id/climb" 2>/dev/null && pwd -P) || rec_dir=$data/$id/climb
  if [ "$head" != "$branch" ]; then
    outcome=void why="the builder left the branch $branch"
  elif [ "$rc" = 125 ]; then
    outcome=void why="the builder was stopped to keep within the climb's limit of $(fm_session_runner_get "$state" "$id" limit_tokens) tokens"
  elif [ "$rc" = 124 ] && [ "$secs" -lt "$FM_CLIMB_ROUND_SECS" ]; then
    outcome=void why="the builder ran into the climb's limit of $(fm_session_runner_get "$state" "$id" limit_hours) hours"
  elif [ "$rc" = 124 ]; then
    outcome=void why="the builder took longer than its limit of $FM_CLIMB_ROUND_SECS seconds"
  elif [ "$rc" != 0 ]; then
    outcome=void why="the builder ended with exit status $rc"
  elif [ "$usage" = null ]; then
    outcome=void why="the tokens the builder used cannot be read from its session record"
  elif grep -qF -e "$dir" -e "$phys" -e 'data/climbs' -e "$data/$id/climb" -e "$rec_dir" "$record" 2>/dev/null; then
    outcome=void why="the builder's session record names the climb's private folder"
  elif [ "$committed" != 0 ]; then
    outcome=void why="the builder's change cannot be committed"
  fi
  tip=$(git -C "$wt" rev-parse --verify -q "refs/heads/$branch^{commit}" 2>/dev/null) || tip=
  if [ -z "$outcome" ] && [ "$tip" = "$best_rev" ]; then
    outcome=no-change why='the builder changed nothing'
  elif [ -z "$outcome" ]; then
    # Raw paths, one per NUL, so a name git would quote is matched as written.
    src=$(mktemp "${TMPDIR:-/tmp}/fm-climb-paths.XXXXXX") || src=
    if [ -z "$src" ] || ! git -C "$wt" diff -z --name-only --no-renames "$best_rev" "$tip" > "$src" 2>/dev/null; then
      bad=unread
    else
      while IFS= read -r -d '' f; do
        [ -n "$f" ] || continue
        if _fm_climb_path_in "$f" "$(_fm_climb_paths "$climb" locked)"; then
          bad="$f is locked"
          break
        elif ! _fm_climb_path_in "$f" "$(_fm_climb_paths "$climb" may_change)"; then
          bad="$f is outside May change"
          break
        fi
      done < "$src"
    fi
    [ -z "$src" ] || rm -f "$src"
    if [ "$bad" = unread ]; then
      outcome=void why="the paths the builder changed cannot be read"
    elif [ -n "$bad" ]; then
      outcome=undone why="the builder changed a path it may not: $bad"
    elif [ "$(_fm_sr_kv "$spec" climb)" = judged ]; then
      # Floors, then the judges (bin/fm-climb-judge-lib.sh).
      if ! _fm_climb_judged_score "$state" "$data" "$meta" "$id" "$wt" "$best_rev" "$tip" "$r"; then
        _fm_climb_round_undo "$wt" "$branch" "$best_rev" || true
        fm_session_runner_set "$state" "$id" "rounds=$r" "climb_tokens=$(( $(fm_session_runner_get "$state" "$id" climb_tokens) + fresh ))"
        _fm_climb_stop "$state" "$data" "$meta" "$id" "round $r stopped the climb: $why"
        printf 'round-stopped\n'
        return 0
      fi
    else
      n=0
      out=$(fm_climb_score "$state" "$id" "$wt" "$tip" visible "round-$r") || n=$?
      if [ "$n" = 2 ]; then
        _fm_climb_round_undo "$wt" "$branch" "$best_rev" || true
        _fm_sr_stop "$state" "$data" "$id" "the climb's scorer lock broke in round $r: $(_fm_sr_kv "$out" why)"
        printf 'round-stopped\n'
        return 0
      fi
      score=$(_fm_sr_kv "$out" score)
      line=$(_fm_sr_kv "$out" line)
      failed=$(_fm_sr_kv "$out" failed)
      if [ "$n" = 1 ]; then
        outcome=void why="the scoring was void: $(_fm_sr_kv "$out" why)"
      elif [ -n "$failed" ]; then
        outcome=undone why="the $(printf '%s' "$failed" | sed 's/,/, /g') floor failed"
      elif _fm_climb_better "$score" "$best" "$(_fm_sr_kv "$climb" score_dir)" "$noise"; then
        outcome=kept why="it scored $score, better than $best by more than the noise of $noise"
      else
        outcome=undone why="it scored $score, not better than $best by more than the noise of $noise"
      fi
    fi
  fi
  flat=$(fm_session_runner_get "$state" "$id" flat)
  void=$(fm_session_runner_get "$state" "$id" void)
  stuck=
  case "$outcome" in
    kept)
      flat=0 void=0
      fm_session_runner_set "$state" "$id" "best=$score" "best_rev=$tip" "best_line=$line" ${values:+"best_values=$values"}
      # The kept commit is the copy; what was staged apart from it stays kept.
      git -C "$wt" rev-parse -q --verify "$snap^2" >/dev/null || git -C "$wt" update-ref -d "$ref" >/dev/null 2>&1 || true
      ;;
    void)
      void=$((void + 1)) flat=0
      _fm_climb_round_undo "$wt" "$branch" "$best_rev" || stuck=1
      ;;
    *)
      flat=$((flat + 1)) void=0
      [ "$outcome" = no-change ] || _fm_climb_round_undo "$wt" "$branch" "$best_rev" || stuck=1
      ;;
  esac
  [ -z "$stuck" ] || why="$why; the project copy could not be put back on the best version"
  [ "$tip" != "$best_rev" ] || tip=
  _fm_climb_results "$dir" "$(jq -nc --argjson round "$r" --arg outcome "$outcome" --arg why "$why" --arg rev "$tip" \
    --arg score "$score" --arg line "$line" --arg harness "$harness" --arg model "$model" --arg effort "$effort" \
    --argjson started "$started" --argjson ended "$ended" --argjson exit "$rc" --argjson tokens "$usage" --argjson verdict "${verdict:-null}" '
    {kind: "round", round: $round, outcome: $outcome, why: $why, rev: (if $rev == "" then null else $rev end),
     score: (if $score == "" then null else ($score | tonumber) end), line: (if $line == "" then null else $line end),
     harness: $harness, model: $model, effort: $effort, started: $started, ended: $ended, exit: $exit, tokens: $tokens}
    + (if $verdict == null then {} else {judges: $verdict} end)')"
  n=0
  [ ! -f "$data/$id/sessions.jsonl" ] || n=$(wc -l < "$data/$id/sessions.jsonl")
  n=$((n + 1))
  jq -nc --argjson session "$n" --arg item "round-$r" --arg model "$model" --argjson started "$started" \
    --argjson ended "$ended" --argjson tokens "$usage" --arg tip "$(fm_session_runner_get "$state" "$id" best_rev)" --arg how "$outcome" \
    '{session: $session, phase: "climb", item: $item, model: $model, model_why: null, started: $started, ended: $ended,
      tokens: $tokens, passed: [], reopened: [], passing: [], failing: [], gap_fixes: [], tip: $tip, ended_by: $how}' \
    >> "$data/$id/sessions.jsonl"
  fm_session_runner_set "$state" "$id" "rounds=$r" "flat=$flat" "void=$void" \
    "climb_tokens=$(( $(fm_session_runner_get "$state" "$id" climb_tokens) + fresh ))"
  if [ "$usage" = null ]; then
    why=$(fm_climb_budget "$state" "$id" "$(date +%s)")
    _fm_climb_stop "$state" "$data" "$meta" "$id" "${why:+$why before reaching its target, and }the tokens round $r's builder used cannot be read from its session record, so the climb cannot keep its token cap"
    printf 'round-stopped\n'
    return 0
  fi
  if [ -n "$stuck" ]; then
    _fm_sr_stop "$state" "$data" "$id" "round $r was $outcome, but the project copy $wt could not be put back on the best version $best_rev; the round's work is kept under $ref"
    printf 'round-stopped\n'
    return 0
  fi
  printf 'round-%s\n' "$outcome"
}

# _fm_climb_refusal <config> <data> <meta> <id>: print why the climb cannot
# start and succeed, or print nothing and fail: a spec it cannot read, a
# Models line left to firstmate's rules, a model no headless worker can run,
# or, in a judged climb (bin/fm-climb-judge-lib.sh), no judge of another
# family, a Judges part that gives away the goal or a target, or an example
# missing from the starting commit.
_fm_climb_refusal() {
  local config=$1 data=$2 meta=$3 id=$4 brief spec climb why role model harness part
  brief=$(fm_session_runner_brief "$data" "$id") || { printf 'the task has no instructions file\n'; return 0; }
  spec=$(fm_session_runner_spec "$brief")
  climb=$(fm_session_runner_climb "$brief")
  why=$(_fm_sr_kv "$spec" error)
  [ -n "$why" ] || why=$(fm_session_runner_climb_check "$spec" "$climb" | sed -n 's/^error=//p' | head -n 1)
  [ -z "$why" ] || { printf '%s\n' "$why"; return 0; }
  # No firstmate rule names a scorer, and an empty model would launch on
  # whatever the harness defaults to, so a climb names both of its models.
  if [ "$(_fm_sr_kv "$spec" models)" = rules ]; then
    printf "its Models line leaves the models to firstmate's rules, which a climb cannot run on yet; name both, as Models: build <model> <effort>; scorer <model> <effort>\n"
    return 0
  fi
  for role in scorer build; do
    model=$(_fm_sr_model "$(_fm_sr_kv "$spec" "$role")")
    harness=$(_fm_climb_harness "$config" "$meta" "$model")
    [ -n "$harness" ] || { printf 'no worker harness runs its %s model %s\n' "$role" "$model"; return 0; }
    if ! _fm_climb_worker_command "$config" "$harness" "$model" "$(_fm_sr_effort "$(_fm_sr_kv "$spec" "$role")")" /dev/null "$role" /dev/null; then
      printf 'its %s model %s cannot run headless on %s: %s\n' "$role" "$model" "$harness" "$FM_CLIMB_WHY"
      return 0
    fi
  done
  [ "$(_fm_sr_kv "$spec" climb)" = judged ] || return 1
  why=$(fm_climb_pick_judges "$config" "$(_fm_sr_model "$(_fm_sr_kv "$spec" build)")") || { printf '%s\n' "$why"; return 0; }
  part=$(mktemp "${TMPDIR:-/tmp}/fm-climb-part.XXXXXX") || { printf 'no temporary folder to check its Judges part\n'; return 0; }
  fm_session_runner_climb_part "$brief" judges > "$part"
  why=$(fm_climb_leak_check "$part" "$climb") || why="its Judges part gives away what a judge must not know: $(printf '%s' "$why" | paste -sd ';' - | sed 's/;/; /g')"
  rm -f "$part"
  case "$why" in its*) printf '%s\n' "$why"; return 0 ;; esac
  why=$(fm_climb_examples_check "$(fm_meta_get "$meta" worktree)" "refs/heads/$(fm_meta_get "$meta" branch)" "$climb") \
    || { printf '%s\n' "$why"; return 0; }
  return 1
}

# _fm_climb_stop <state> <data> <meta> <id> <reason>: stop the climb with
# one wake that also says where its best version stays. A judged climb whose
# Screen line is yes, with a kept version and its scorer still locked, also
# leaves that version running for the captain's look (_fm_climb_show).
_fm_climb_stop() {
  local state=$1 data=$2 meta=$3 id=$4 reason=$5 line rev dir show=''
  line=$(fm_session_runner_get "$state" "$id" best_line)
  rev=$(fm_session_runner_get "$state" "$id" best_rev)
  dir=$(fm_session_runner_get "$state" "$id" climb_dir)
  if [ -n "$rev" ] && [ "$rev" != "$(fm_session_runner_get "$state" "$id" start_rev)" ] \
    && [ "$(_fm_sr_kv "$(fm_session_runner_climb "$dir/spec.md")" screen)" = yes ] \
    && [ "$(_fm_sr_kv "$(fm_session_runner_spec "$dir/spec.md")" climb)" = judged ] \
    && fm_climb_lock_ok "$state" "$id" "$dir" >/dev/null; then
    show=$(_fm_climb_show "$state" "$data" "$meta" "$id" stopped "$reason")
  fi
  if [ -n "$rev" ] && [ "$rev" != "$(fm_session_runner_get "$state" "$id" start_rev)" ]; then
    reason="$reason; the best version ($line) stays on $(fm_meta_get "$meta" branch) at $rev, and nothing is opened${show:+; $show}"
  elif [ -n "$rev" ]; then
    reason="$reason; no round was kept, so nothing is opened"
  fi
  [ -z "$(fm_session_runner_get "$state" "$id" best)" ] \
    || reason="$reason; the climb board is $(fm_climb_board_place "$state" "$data" "$id")"
  _fm_sr_stop "$state" "$data" "$id" "$reason"
}

# _fm_climb_target_met <climb> <score>: succeed when <score> meets every
# Target in its own direction.
_fm_climb_target_met() {
  local name num dir
  while read -r name num dir; do
    [ -n "$name" ] || continue
    perl -MMath::BigFloat -e 'my $c = Math::BigFloat->new($ARGV[0])->bcmp($ARGV[1]); exit(defined $c && ($ARGV[2] eq "lower" ? $c <= 0 : $c >= 0) ? 0 : 1)' \
      -- "$2" "$num" "$dir" || return 1
  done < <(_fm_sr_kv_all "$1" target)
  [ -n "$(_fm_sr_kv_all "$1" target)" ]
}

# _fm_climb_met <state> <id> <climb>: succeed when the best version meets
# every Target: its score, or in a judged climb each criterion's value.
_fm_climb_met() {
  if [ -n "$(fm_session_runner_get "$1" "$2" best_values)" ]; then
    fm_climb_judged_met "$3" "$(fm_session_runner_get "$1" "$2" best_values)"
  else
    _fm_climb_target_met "$3" "$(fm_session_runner_get "$1" "$2" best)"
  fi
}

# fm_climb_budget <state> <id> <now>: print the hours or tokens cap the
# climb has reached, if any: its hours since the task started, or the tokens
# (input, output, and cache write) of every worker it started, reached once
# fewer than the reserve (_fm_climb_reserve) are left.
fm_climb_budget() {
  local secs left
  read -r secs left <<< "$(_fm_climb_left "$1" "$2" "$3")"
  if [ "$secs" -le 0 ]; then
    printf 'it reached its limit of %s hours\n' "$(fm_session_runner_get "$1" "$2" limit_hours)"
  elif [ "$left" -le 0 ]; then
    printf 'it used its limit of %s tokens\n' "$(fm_session_runner_get "$1" "$2" limit_tokens)"
  elif [ "$left" -lt "$(_fm_climb_reserve)" ]; then
    printf 'it used its limit of %s tokens, all but %s, too few for two more model calls (climb-call-tokens is %s)\n' \
      "$(fm_session_runner_get "$1" "$2" limit_tokens)" "$left" "$FM_CLIMB_CALL_TOKENS"
  fi
  return 0
}

# fm_climb_caps <state> <id> <now>: print the Limits cap the climb reached,
# if any: its rounds, else fm_climb_budget's hours or tokens.
fm_climb_caps() {
  local v
  v=$(fm_session_runner_get "$1" "$2" limit_rounds)
  [ "$(fm_session_runner_get "$1" "$2" rounds)" -lt "${v:-10}" ] 2>/dev/null \
    || { printf 'it ran its limit of %s rounds\n' "${v:-10}"; return 0; }
  fm_climb_budget "$1" "$2" "$3"
}

# fm_climb_after_round <state> <data> <meta> <id> <now>: the stop rules,
# checked after every round in this order: a broken lock; the hours or
# tokens cap; the target met (the held-back cases are scored next); 3 flat
# rounds in a row; 2 void rounds in a row; the rounds cap. Prints
# target-met, stopped, or climbing.
fm_climb_after_round() {
  local state=$1 data=$2 meta=$3 id=$4 now=$5 dir why
  dir=$(fm_session_runner_get "$state" "$id" climb_dir)
  if ! why=$(fm_climb_lock_ok "$state" "$id" "$dir"); then
    _fm_climb_stop "$state" "$data" "$meta" "$id" "the climb's scorer lock broke: $why"
    printf 'stopped\n'
  elif why=$(fm_climb_budget "$state" "$id" "$now") && [ -n "$why" ]; then
    _fm_climb_stop "$state" "$data" "$meta" "$id" "$why before reaching its target"
    printf 'stopped\n'
  elif _fm_climb_met "$state" "$id" "$(fm_session_runner_climb "$dir/spec.md")"; then
    fm_session_runner_set "$state" "$id" phase=climb-heldback
    printf 'target-met\n'
  elif [ "$(fm_session_runner_get "$state" "$id" flat)" -ge 3 ] 2>/dev/null; then
    _fm_climb_stop "$state" "$data" "$meta" "$id" "3 rounds in a row brought no real gain"
    printf 'stopped\n'
  elif [ "$(fm_session_runner_get "$state" "$id" void)" -ge 2 ] 2>/dev/null; then
    why=$(jq -r 'select(.kind == "round") | .why' "$dir/results" 2>/dev/null | tail -n 1)
    _fm_climb_stop "$state" "$data" "$meta" "$id" "2 void rounds in a row, the last because ${why:-of no recorded reason}"
    printf 'stopped\n'
  elif why=$(fm_climb_caps "$state" "$id" "$now") && [ -n "$why" ]; then
    _fm_climb_stop "$state" "$data" "$meta" "$id" "$why before reaching its target"
    printf 'stopped\n'
  else
    printf 'climbing\n'
  fi
}

# fm_climb_fields <state> <id>: the climb's Report fields, one `- ` line
# each: rounds run, best score, held-back score and its gap, and tokens; a
# judged climb gives its criteria's values in place of a score, says whether
# both judges preferred it on the held-back captures, and adds its judges
# and each round's judge verdicts.
fm_climb_fields() {
  local state=$1 id=$2 dir hb
  dir=$(fm_session_runner_get "$state" "$id" climb_dir)
  hb=$(fm_session_runner_get "$state" "$id" hb_final)
  if [ -n "$(fm_session_runner_get "$state" "$id" judge_1)" ]; then
    fm_climb_judged_fields "$state" "$id" "$dir"
    return 0
  fi
  jq -rs --arg best "$(fm_session_runner_get "$state" "$id" best_line)" --arg rev "$(fm_session_runner_get "$state" "$id" best_rev)" \
    --arg start "$(fm_session_runner_get "$state" "$id" start_score)" --arg hb "$hb" \
    --arg hb_start "$(fm_session_runner_get "$state" "$id" hb_start)" --arg hb_noise "$(fm_session_runner_get "$state" "$id" hb_noise)" '
    def tok(f): [.[] | select(.kind == "scorer" or .kind == "round") | .tokens | select(. != null) | f] | add // 0;
    def n(o): [.[] | select(.kind == "round" and .outcome == o)] | length;
    "- Rounds run: \([.[] | select(.kind == "round")] | length) (\(n("kept")) kept, \(n("undone") + n("no-change")) flat, \(n("void")) void)",
    "- Best score: \($best) at \($rev[0:12]), from \($start) at the start",
    (if $hb == "" then "- Held-back score: not scored (\($hb_start) at the start)"
     else "- Held-back score: \($hb), from \($hb_start) at the start, a gap of \(($hb | tonumber) - ($hb_start | tonumber) | if . < 0 then -. else . end) against a noise of \($hb_noise)" end),
    "- Tokens: input \(tok(.input)), output \(tok(.output)), cache read \(tok(.cache_read)), cache write \(tok(.cache_write)), of the scorer and round workers"
  ' "$dir/results" 2>/dev/null
}

# fm_climb_board_place <state> <data> <id>: where the climb board is: its
# Bridge address once published, else the page on disk.
fm_climb_board_place() {
  local url
  url=$(fm_session_runner_get "$1" "$3" board_url)
  printf '%s\n' "${url:-$2/$3/climb-board.html}"
}

# _fm_climb_board_status <state> <id>: one plain sentence on where the climb
# stands, for the board's summary and its publish note.
_fm_climb_board_status() {
  local state=$1 id=$2 reason n
  reason=$(fm_session_runner_get "$state" "$id" reason)
  n=$(fm_session_runner_get "$state" "$id" rounds)
  case "$(fm_session_runner_get "$state" "$id" outcome)" in
    stopped) printf 'Stopped after %s rounds: %s.\n' "${n:-0}" "${reason%%; the climb board is*}"; return 0 ;;
    finished) printf 'Finished after %s rounds: its pull request is open.\n' "${n:-0}"; return 0 ;;
  esac
  case "$(fm_session_runner_get "$state" "$id" phase)" in
    climb-heldback) printf 'Reached its target after %s rounds; the held-back cases are scored next.\n' "${n:-0}" ;;
    climb-deliver) printf 'Reached its target after %s rounds and improved on the held-back cases; its pull request is being opened.\n' "${n:-0}" ;;
    *) printf 'Climbing: %s rounds run so far, round %s next.\n' "${n:-0}" "$(( ${n:-0} + 1 ))" ;;
  esac
}

# _fm_climb_board_page: the board's HTML from the folder's results on stdin
# (slurped) and the --arg values fm_climb_board passes.
# shellcheck disable=SC2016 # the dollar signs are jq variables.
_FM_CLIMB_BOARD_JQ='
def r1: (. * 10 | round) / 10;
def shown: if . == null then "" else (. * 1000 | round / 1000 | tostring) end;
def esc: tostring | split($dir) | join("the climb'"'"'s private folder") | @html;
def unit: if $score_unit == "" or $score_unit == $score_name then "" else " (\($score_unit))" end;
def word: {kept: "kept", undone: "undone", "no-change": "changed nothing", void: "void"}[.] // .;
($start | tonumber) as $s | ($noise | tonumber) as $nz
| ($targets | fromjson) as $tg
| [.[] | select(.kind == "round")] | sort_by(.round) as $rounds
| ($rounds | length) as $n
| (reduce $rounds[] as $r ([$s]; . + [if $r.outcome == "kept" and $r.score != null then $r.score else .[-1] end])) as $best
| ([$s] + [$rounds[] | .score | select(. != null)] + [$tg[] | .num] + [$best[] | (. + $nz), (. - $nz)]) as $vals
| ($vals | min) as $lo0 | ($vals | max) as $hi0
| (if $hi0 == $lo0 then 1 else ($hi0 - $lo0) * 0.08 end) as $pad
| ($lo0 - $pad) as $lo | ($hi0 + $pad) as $hi
| 640 as $W | 336 as $H | 64 as $L | 24 as $R | 28 as $T | 76 as $B
| (($W - $L - $R) / ([$n, 1] | max)) as $dx
| def x(i): ($L + i * $dx) | r1;
  def y(v): ($T + ($hi - v) / ($hi - $lo) * ($H - $T - $B)) | r1;
  def pts(f): map("\(.[0]),\(.[1] | f | y(.))") | join(" ");
  ($H - 36) as $strip
| (if $n == 0 then [[x(0), $s], [x(1), $s]]
   else [range(0; $n) as $i | [x($i), $best[$i]], [x($i + 1), $best[$i]]] + [[x($n), $best[$n]]] end) as $step
| (if $nz > 0 then "<polygon class=\"band\" points=\"\($step | pts(. + $nz)) \($step | reverse | pts(. - $nz))\"><title>The noise band: a round counts only beyond it</title></polygon>" else "" end) as $band
| ([$lo0, $hi0] + (if $hi0 - $lo0 > 0 then [($lo0 + $hi0) / 2] else [] end) | unique) as $ticks
| ($rounds | map(
    (x(.round)) as $px
    | "\("Round \(.round): \(.outcome | word)\(if .line then ", \(.line)" else "" end)" | esc)" as $tip
    | if .score != null and .outcome == "kept" then "<circle cx=\"\($px)\" cy=\"\(y(.score))\" r=\"5.5\" class=\"mark\"><title>\($tip)</title></circle>"
      elif .score != null then "<circle cx=\"\($px)\" cy=\"\(y(.score))\" r=\"5.5\" class=\"mark hollow\"><title>\($tip)</title></circle>"
      elif .outcome == "void" then "<path d=\"M\($px - 5) \($strip - 5) L\($px + 5) \($strip + 5) M\($px - 5) \($strip + 5) L\($px + 5) \($strip - 5)\" class=\"line\"><title>\($tip)</title></path>"
      else "<rect x=\"\($px - 5)\" y=\"\($strip - 5)\" width=\"10\" height=\"10\" class=\"mark hollow\"><title>\($tip)</title></rect>" end) | join("")) as $marks
| "<!DOCTYPE html>
<html lang=\"en\">
<head>
<meta charset=\"utf-8\">
<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">
<meta name=\"ripplez-kit\" content=\"report\">
<title>\("Climb for \($repo) issue \($issue)" | esc)</title>
<style>
.climb-chart { width: 100%; max-width: 760px; height: auto; color: inherit; }
.climb-chart text { fill: currentColor; font-size: 12px; }
.climb-chart .line { fill: none; stroke: currentColor; stroke-width: 2; }
.climb-chart .axis { fill: none; stroke: currentColor; stroke-width: 1; }
.climb-chart .target { fill: none; stroke: currentColor; stroke-width: 1.5; stroke-dasharray: 7 5; }
.climb-chart .band { fill: currentColor; fill-opacity: 0.14; stroke: none; }
.climb-chart .mark { fill: currentColor; stroke: currentColor; stroke-width: 2; }
.climb-chart .hollow { fill: none; }
</style>
</head>
<body>
<main class=\"rz-page\">
<p class=\"rz-meta\">\("Climb · \($repo) issue \($issue) · task \($task)" | esc)</p>
<h1>\($goal | gsub("\\*\\*"; "") | esc)</h1>
<p class=\"rz-lede\">\($status | esc)</p>
<h2>Score per round</h2>
<p>\("The score is \($score_name)\(unit), and \($score_dir) is better." | esc)\(if ($tg | length) > 0 then " " + ("The target is \($tg | map("\(.num) or \(.dir)") | join(" and "))." | esc) else "" end)</p>
<figure>
<svg class=\"climb-chart\" viewBox=\"0 0 \($W) \($H)\" role=\"img\" aria-labelledby=\"climb-chart-title climb-chart-desc\">
<title id=\"climb-chart-title\">\("\($score_name) per round" | esc)</title>
<desc id=\"climb-chart-desc\">\("The start scored \($s | shown); after \($n) rounds the best is \($best[-1] | shown)\(if ($tg | length) > 0 then "; the target is \($tg | map("\(.num) or \(.dir)") | join(" and "))" else "" end)." | esc)</desc>
\($band)
<polyline class=\"axis\" points=\"\($L),\($T - 8) \($L),\($H - $B) \($W - $R),\($H - $B)\"/>
\($ticks | map("<text x=\"\($L - 8)\" y=\"\(y(.) + 4)\" text-anchor=\"end\">\(shown)</text>") | join(""))
\([range(0; $n + 1)] | map("<text x=\"\(x(.))\" y=\"\($H - $B + 18)\" text-anchor=\"middle\">\(if . == 0 then "start" else tostring end)</text>") | join(""))
<text x=\"\($L)\" y=\"\($T - 14)\">\("\($score_name)\(unit), \($score_dir) is better" | esc)</text>
<text x=\"\($L - 8)\" y=\"\($strip + 4)\" text-anchor=\"end\">not scored</text>
<text x=\"\(($L + $W - $R) / 2)\" y=\"\($H - 4)\" text-anchor=\"middle\">round</text>
\($tg | map("<line class=\"target\" x1=\"\($L)\" x2=\"\($W - $R)\" y1=\"\(y(.num))\" y2=\"\(y(.num))\"><title>\("Target: \(.num) or \(.dir)" | esc)</title></line><text x=\"\($W - $R)\" y=\"\(y(.num) - 6)\" text-anchor=\"end\">\("target \(.num)" | esc)</text>") | join(""))
<polyline class=\"line\" points=\"\($step | pts(.))\"><title>The best score so far</title></polyline>
<rect x=\"\(x(0) - 5)\" y=\"\(y($s) - 5)\" width=\"10\" height=\"10\" class=\"mark\"><title>\("The start: \($s | shown)" | esc)</title></rect>
\($marks)
</svg>
<figcaption>
<ul>
<li>Filled square: the starting version.</li>
<li>Filled circle: a round that was kept.</li>
<li>Hollow circle: a round that was scored and undone, for no real gain or a failed floor.</li>
<li>Hollow square on the bottom row: a round that changed nothing or changed a path it may not, so it was not scored.</li>
<li>Cross on the bottom row: a void round (the builder failed, or the scoring could not be read).</li>
<li>Solid line: the best score so far.</li>
<li>Dashed line: the target.</li>
\(if $nz > 0 then "<li>" + ("Shaded band: the noise (\($nz | shown)) around the best score; a round counts only beyond it." | esc) + "</li>" else "<li>No shaded band: the starting version scored the same twice, so the noise is 0.</li>" end)
</ul>
</figcaption>
</figure>
\(if $look != "" then "<h2>Your look</h2>\n<p>\($look | esc)</p>\n<div data-rz-decision=\"workshop-look\"></div>\n" else "" end)<h2>Report</h2>
<ul>
\($fields | split("\n") | map(select(startswith("- ")) | "<li>\(.[2:] | esc)</li>") | join("\n"))
</ul>
<h2>Rounds</h2>
\(if $n == 0 then "<p>No round has run yet.</p>" else
"<table>
<thead><tr><th>Round</th><th>Result</th><th>Score</th><th>Why</th><th>Minutes</th><th>Tokens</th></tr></thead>
<tbody>
\($rounds | map("<tr data-rz-card><td>\(.round)</td><td>\(.outcome | word | esc)</td><td>\(if .line then "<code>\(.line | esc)</code>" else "not scored" end)</td><td>\(.why // "" | esc)</td><td>\(((.ended - .started) / 60) | r1)</td><td>\(if .tokens then (.tokens.input + .tokens.output + .tokens.cache_write) else "unknown" end)</td></tr>") | join("\n"))
</tbody>
</table>" end)
</main>
</body>
</html>"
'

# _fm_climb_board_slug <dir>: the climb board's address, climb-<repo>-<issue>.
_fm_climb_board_slug() {
  local repo=${1%/*} slug
  slug=$(printf 'climb-%s-%s' "${repo##*/}" "${1##*/}" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | tr -s '-')
  printf '%s\n' "${slug%-}"
}

# fm_climb_board <state> <data> <id>: rewrite the climb board and, when both
# board keys are set (fm_climb_config) and the page changed, publish it. Does
# nothing before the dry run passes, prints nothing, and never fails.
fm_climb_board() {
  local state=$1 data=$2 id=$3 dir climb page sum repo issue slug status out err rc=0 rev url sn su sd look=''
  local your_part=nothing
  local -a how
  dir=$(fm_session_runner_get "$state" "$id" climb_dir)
  [ -n "$(fm_session_runner_get "$state" "$id" best)" ] && [ -f "$dir/spec.md" ] || return 0
  climb=$(fm_session_runner_climb "$dir/spec.md")
  issue=${dir##*/}
  repo=${dir%/*}
  repo=${repo##*/}
  page=$data/$id/climb-board.html
  # The page and the publish note both say the folder only by name.
  status=$(_fm_climb_board_status "$state" "$id")
  status=${status//"$dir"/the climb\'s private folder}
  sn=$(_fm_sr_kv "$climb" score_name) su=$(_fm_sr_kv "$climb" score_unit) sd=$(_fm_sr_kv "$climb" score_dir)
  if [ -z "$(_fm_sr_kv "$climb" score)" ]; then
    # A judged climb charts its first Target's criterion, as the judges score it.
    read -r sn _ sd <<< "$(_fm_sr_kv_all "$climb" target | head -n 1)"
    su="the judges' score out of 10"
  fi
  [ "$(fm_session_runner_get "$state" "$id" look)" != asked ] || [ "$(fm_session_runner_get "$state" "$id" look_shown)" = over ] || look=$(fm_session_runner_get "$state" "$id" look_note)
  # The Bridge accepts the key before the card is asked; the page places it.
  [ -z "$look" ] || your_part=workshop-look
  mkdir -p "$data/$id"
  jq -rs --arg dir "$dir" --arg repo "$repo" --arg issue "$issue" --arg task "$id" --arg status "$status" \
    --arg goal "$(_fm_sr_kv "$climb" goal)" --arg score_name "$sn" --arg score_unit "$su" --arg score_dir "$sd" --arg look "$look" \
    --arg targets "$(_fm_sr_kv_all "$climb" target | jq -Rsc 'split("\n") | map(select(. != "") | split(" ") | {name: .[0], num: (.[1] | tonumber), dir: .[2]})')" \
    --arg start "$(fm_session_runner_get "$state" "$id" start_score)" --arg noise "$(fm_session_runner_get "$state" "$id" noise)" \
    --arg fields "$(fm_climb_fields "$state" "$id")" "$_FM_CLIMB_BOARD_JQ" "$dir/results" > "$page.tmp" 2>/dev/null \
    || { rm -f "$page.tmp"; return 0; }
  mv -f "$page.tmp" "$page" || return 0
  [ -n "${FM_CLIMB_BOARD:-}" ] && [ -n "${FM_CLIMB_BOARD_AS:-}" ] || return 0
  sum=$(_fm_climb_sha "$page") || return 0
  slug=$(_fm_climb_board_slug "$dir")
  # The page places the captain's look card before it is asked.
  if [ "$sum" = "$(fm_session_runner_get "$state" "$id" board_sha)" ]; then
    _fm_climb_look_card "$state" "$data" "$id" "$slug"
    return 0
  fi
  rev=$(fm_session_runner_get "$state" "$id" board_rev)
  if [ -n "$rev" ]; then how=(--expect-revision "$rev"); else how=(--new --repo "$repo"); fi
  # Without a Spec issue, the climb folder ends in the task id instead.
  if [ "$(fm_session_runner_get "$state" "$id" outcome)" = finished ] &&
    _fm_sr_plain < "$dir/spec.md" | grep -iqE '^spec:.*https://github\.com/[^/ ]+/[^/ ]+/issues/[1-9][0-9]*'; then
    how+=(--finishes "$repo#$issue")
  fi
  err=$(mktemp "${TMPDIR:-/tmp}/fm-climb-board.XXXXXX") || return 0
  out=$(fm_run_timed 120 "$FM_CLIMB_BOARD" publish "$slug" "$page" --as "$FM_CLIMB_BOARD_AS" \
    --note "$(printf '%s' "$status" | cut -c 1-300)" --your-part "$your_part" --json "${how[@]}" < /dev/null 2> "$err") || rc=$?
  if [ "$rc" = 0 ] && rev=$(printf '%s' "$out" | jq -er '.revision' 2>/dev/null); then
    url=$(printf '%s' "$out" | jq -r '.url // empty' 2>/dev/null)
    fm_session_runner_set "$state" "$id" "board_rev=$rev" "board_url=$url" "board_sha=$sum" board_error=
    _fm_climb_look_card "$state" "$data" "$id" "$slug"
  else
    out=$(grep . "$err" | tail -n 1 | tr -d '\r' | cut -c 1-200)
    fm_session_runner_set "$state" "$id" "board_error=publishing the climb board as $slug failed (exit status $rc)${out:+: $out}"
  fi
  rm -f "$err"
  return 0
}

# _fm_climb_at_best <state> <meta> <id>: succeed when the project copy is on
# its branch, clean, with the branch at best_rev; else print why and fail.
_fm_climb_at_best() {
  local wt branch rev head tip
  wt=$(fm_meta_get "$2" worktree)
  branch=$(fm_meta_get "$2" branch)
  rev=$(fm_session_runner_get "$1" "$3" best_rev)
  head=$(git -C "$wt" symbolic-ref -q --short HEAD 2>/dev/null) || head=
  tip=$(git -C "$wt" rev-parse --verify -q "refs/heads/$branch^{commit}" 2>/dev/null) || tip=
  [ "$head" = "$branch" ] && [ "$tip" = "$rev" ] && [ -z "$(git -C "$wt" status --porcelain 2>/dev/null)" ] && return 0
  printf 'the project copy %s is not the branch %s, clean, at the best version %s\n' "$wt" "$branch" "$rev"
  return 1
}

# _fm_climb_published <state> <meta> <id>: succeed when the task's branch,
# here and as pushed to its remote, is at deliver_rev, the version the
# held-back cases scored; else print why and fail.
_fm_climb_published() {
  local wt branch rev tip remote pushed
  wt=$(fm_meta_get "$2" worktree)
  branch=$(fm_meta_get "$2" branch)
  rev=$(fm_session_runner_get "$1" "$3" deliver_rev)
  tip=$(git -C "$wt" rev-parse --verify -q "refs/heads/$branch^{commit}" 2>/dev/null) || tip=
  if [ -z "$rev" ] || [ "$tip" != "$rev" ]; then
    printf 'the branch %s is at %s, not at %s, the version the held-back cases scored\n' "$branch" "${tip:-no commit}" "${rev:-unknown}"
    return 1
  fi
  remote=$(git -C "$wt" config "branch.$branch.remote" 2>/dev/null) || remote=origin
  pushed=$(fm_run_timed 60 git -C "$wt" ls-remote "$remote" "refs/heads/$branch" 2>/dev/null | cut -f 1 | head -n 1) || pushed=
  if [ "$pushed" != "$rev" ]; then
    printf 'the branch %s as pushed to %s is at %s, not at %s, the version the held-back cases scored\n' "$branch" "$remote" "${pushed:-nothing it could read}" "$rev"
    return 1
  fi
  _fm_climb_pr_head "$1" "$2" "$3" "$rev"
}

# _fm_climb_pr_head <state> <meta> <id> <rev>: succeed when the pull request
# the task reported (its pr= record, else the URL on its last done line) is
# open, built from the task's branch, and has <rev> as its head, as GitHub
# reads it now; else print why and fail.
_fm_climb_pr_head() {
  local branch url line json head name open
  branch=$(fm_meta_get "$2" branch)
  url=$(fm_meta_get "$2" pr)
  if [ -z "$url" ]; then
    line=$(last_status_line "$1/$3.status" 2>/dev/null) || line=
    url=$(printf '%s\n' "$line" | grep -o 'https://[^ ]*/pull/[0-9][0-9]*' | head -n 1)
  fi
  if [ -z "$url" ]; then
    printf 'no pull request address was recorded, so its head cannot be checked against %s, the version the held-back cases scored\n' "$4"
    return 1
  fi
  json=$(fm_run_timed 60 gh pr view "$url" --json headRefOid,headRefName,state 2>/dev/null) || json=
  head=$(printf '%s' "$json" | jq -r '.headRefOid // empty' 2>/dev/null)
  name=$(printf '%s' "$json" | jq -r '.headRefName // empty' 2>/dev/null)
  open=$(printf '%s' "$json" | jq -r '.state // empty' 2>/dev/null)
  if [ -z "$head" ]; then
    printf 'the head of the pull request %s cannot be read, so it cannot be checked against %s, the version the held-back cases scored\n' "$url" "$4"
    return 1
  elif [ "$name" != "$branch" ] || [ "$open" != OPEN ]; then
    printf 'the pull request %s is %s from the branch %s, not open from %s\n' "$url" "${open:-in an unknown state}" "${name:-unknown}" "$branch"
    return 1
  elif [ "$head" != "$4" ]; then
    printf 'the pull request %s has its head at %s, not at %s, the version the held-back cases scored\n' "$url" "$head" "$4"
    return 1
  fi
}

# fm_climb_rescore <state> <data> <meta> <id> <now>: after a review round's
# fix session, score the branch's new commit as the delivery scored the
# first: every floor passing on the visible and the held-back cases, the
# visible score still meeting every Target, the held-back score still better
# than its start by more than its noise, and the branch clean at that commit
# before and after. It then becomes deliver_rev, and the run finishes once
# the branch, here, as pushed, and as the pull request's head, is there
# (_fm_climb_published). Anything else stops the run saying not to merge.
# Scoring after delivery is outside the hours cap, each bounded by
# climb-score-limit. Prints finished or stopped.
fm_climb_rescore() {
  local state=$1 data=$2 meta=$3 id=$4 now=$5 dir climb wt branch head tip round out rc set score failed why hb=''
  dir=$(fm_session_runner_get "$state" "$id" climb_dir)
  climb=$(fm_session_runner_climb "$dir/spec.md")
  wt=$(fm_meta_get "$meta" worktree)
  branch=$(fm_meta_get "$meta" branch)
  round=$(fm_session_runner_get "$state" "$id" round)
  head=$(git -C "$wt" symbolic-ref -q --short HEAD 2>/dev/null) || head=
  tip=$(git -C "$wt" rev-parse --verify -q "refs/heads/$branch^{commit}" 2>/dev/null) || tip=
  why=
  if [ "$head" != "$branch" ] || [ -z "$tip" ] || [ -n "$(git -C "$wt" status --porcelain 2>/dev/null)" ]; then
    why="the project copy $wt is not the branch $branch, clean"
  elif [ "$tip" != "$(fm_session_runner_get "$state" "$id" deliver_rev)" ] \
    && [ "$(_fm_sr_kv "$(fm_session_runner_spec "$dir/spec.md")" climb)" = judged ]; then
    why=$(FM_CLIMB_DEADLINE=$(( $(date +%s) + FM_CLIMB_SCORE_LIMIT * 4 + FM_CLIMB_JUDGE_SECS * 8 + 60 )) \
      _fm_climb_judged_rescore "$state" "$data" "$meta" "$id" "$tip")
    if [ -z "$why" ] && { [ "$(git -C "$wt" rev-parse --verify -q "refs/heads/$branch^{commit}" 2>/dev/null)" != "$tip" ] \
      || [ -n "$(git -C "$wt" status --porcelain 2>/dev/null)" ]; }; then
      why="the branch $branch moved while they were judged"
    fi
    [ -n "$why" ] || fm_session_runner_set "$state" "$id" "deliver_rev=$tip"
  elif [ "$tip" != "$(fm_session_runner_get "$state" "$id" deliver_rev)" ]; then
    for set in visible held-back; do
      rc=0
      out=$(FM_CLIMB_DEADLINE=$(( $(date +%s) + FM_CLIMB_SCORE_LIMIT + 60 )) fm_climb_score "$state" "$id" "$wt" "$tip" "$set" "review-$round-$set") || rc=$?
      score=$(_fm_sr_kv "$out" score)
      failed=$(_fm_sr_kv "$out" failed)
      if [ "$rc" = 2 ]; then
        why="the climb's scorer lock broke: $(_fm_sr_kv "$out" why)"
      elif [ "$rc" != 0 ]; then
        why="scoring them on the $set cases was void: $(_fm_sr_kv "$out" why)"
      elif [ -n "$failed" ]; then
        why="on the $set cases the $(printf '%s' "$failed" | sed 's/,/, /g') floor failed"
      elif [ "$set" = visible ] && ! _fm_climb_target_met "$climb" "$score"; then
        why="they score $score on the visible cases, which no longer meets the target"
      elif [ "$set" = held-back ] && ! _fm_climb_better "$score" "$(fm_session_runner_get "$state" "$id" hb_start)" \
        "$(_fm_sr_kv "$climb" score_dir)" "$(fm_session_runner_get "$state" "$id" hb_noise)"; then
        why="they score $score on the held-back cases, no longer better than the start by more than the noise"
      fi
      [ -z "$why" ] || break
      [ "$set" != held-back ] || hb=$score
    done
    if [ -z "$why" ]; then
      if [ "$(git -C "$wt" rev-parse --verify -q "refs/heads/$branch^{commit}" 2>/dev/null)" != "$tip" ] \
        || [ -n "$(git -C "$wt" status --porcelain 2>/dev/null)" ]; then
        why="the branch $branch moved while they were scored"
      else
        fm_session_runner_set "$state" "$id" "deliver_rev=$tip" "hb_final=$hb"
      fi
    fi
  fi
  [ -n "$why" ] || ! why=$(_fm_climb_published "$state" "$meta" "$id") || why=
  if [ -n "$why" ]; then
    _fm_sr_stop "$state" "$data" "$id" "review round $round's fixes cannot be delivered: $why; do not merge the pull request until a scored version is its head"
    printf 'stopped\n'
    return 0
  fi
  # A judged screen climb's fixes wait for the captain's look again.
  if [ -n "$(fm_session_runner_get "$state" "$id" look)" ] && [ "$(fm_session_runner_get "$state" "$id" look_how)" = deliver ]; then
    fm_session_runner_set "$state" "$id" "best_rev=$(fm_session_runner_get "$state" "$id" deliver_rev)"
    _fm_climb_show "$state" "$data" "$meta" "$id" deliver >/dev/null
    fm_session_runner_set "$state" "$id" phase=climb-look
    fm_wake_append check "session-runner:$id:climb-look-$round" \
      "check: session-runner $id: review round $round's fixes were judged and still hold; the captain's look is asked again on the climb board's card workshop-look, and the pull request merges only after it (bin/fm-session-runner.sh looked $id)" \
      2>/dev/null || true
    printf 'waiting-look\n'
    return 0
  fi
  fm_session_runner_set "$state" "$id" outcome=finished reason=
  _fm_sr_write_report "$data" "$state" "$id"
  printf 'finished\n'
}

# fm_climb_heldback <state> <data> <meta> <id> <now>: score the best version
# on the held-back cases; better than the start by more than their noise,
# with every floor passing and the branch still at that version, delivers
# it; anything else stops the climb. Prints delivering, relaunch-failed, or
# stopped.
fm_climb_heldback() {
  local state=$1 data=$2 meta=$3 id=$4 now=$5 dir climb rev out rc=0 score failed start noise why
  dir=$(fm_session_runner_get "$state" "$id" climb_dir)
  if [ "$(_fm_sr_kv "$(fm_session_runner_spec "$dir/spec.md")" climb)" = judged ]; then
    fm_climb_judged_heldback "$@"
    return 0
  fi
  climb=$(fm_session_runner_climb "$dir/spec.md")
  rev=$(fm_session_runner_get "$state" "$id" best_rev)
  start=$(fm_session_runner_get "$state" "$id" hb_start)
  noise=$(fm_session_runner_get "$state" "$id" hb_noise)
  if ! why=$(_fm_climb_at_best "$state" "$meta" "$id"); then
    _fm_climb_stop "$state" "$data" "$meta" "$id" "it reached its target, but $why, so the held-back cases cannot vouch for what would be delivered"
    printf 'stopped\n'
    return 0
  fi
  out=$(fm_climb_score "$state" "$id" "$(fm_meta_get "$meta" worktree)" "$rev" held-back heldback) || rc=$?
  if [ "$rc" = 2 ]; then
    _fm_climb_stop "$state" "$data" "$meta" "$id" "the climb's scorer lock broke while scoring the held-back cases: $(_fm_sr_kv "$out" why)"
    printf 'stopped\n'
    return 0
  elif [ "$rc" = 1 ]; then
    _fm_climb_stop "$state" "$data" "$meta" "$id" "it reached its target, but scoring the held-back cases was void: $(_fm_sr_kv "$out" why)"
    printf 'stopped\n'
    return 0
  fi
  score=$(_fm_sr_kv "$out" score)
  failed=$(_fm_sr_kv "$out" failed)
  fm_session_runner_set "$state" "$id" "hb_final=$score"
  if [ -n "$failed" ]; then
    _fm_climb_stop "$state" "$data" "$meta" "$id" "it reached its target, but on the held-back cases the $(printf '%s' "$failed" | sed 's/,/, /g') floor failed"
    printf 'stopped\n'
  elif ! _fm_climb_better "$score" "$start" "$(_fm_sr_kv "$climb" score_dir)" "$noise"; then
    _fm_climb_stop "$state" "$data" "$meta" "$id" "it reached its target, but the held-back cases did not improve: they scored $score against $start at the start, within or beyond the noise of $noise, so the builder fitted the visible cases"
    printf 'stopped\n'
  elif ! why=$(_fm_climb_at_best "$state" "$meta" "$id"); then
    _fm_climb_stop "$state" "$data" "$meta" "$id" "its held-back cases improved, but then $why, so what would be delivered is not what they scored"
    printf 'stopped\n'
  else
    fm_climb_deliver "$state" "$data" "$meta" "$id" "$now"
  fi
}

# fm_climb_deliver <state> <data> <meta> <id> <now>: hand the best version to
# the task's own window, relaunched with a note to open the pull request with
# the Report fields and `Closes #<n>`; its done line or recorded PR finishes
# the run. A climb whose Screen line is yes also tells firstmate the change
# waits for the captain's look. Prints delivering or relaunch-failed.
fm_climb_deliver() {
  local state=$1 data=$2 meta=$3 id=$4 now=$5 dir climb issue note rev screen=''
  dir=$(fm_session_runner_get "$state" "$id" climb_dir)
  climb=$(fm_session_runner_climb "$dir/spec.md")
  issue=$(_fm_sr_plain < "$dir/spec.md" | grep -i -m 1 '^spec:' | grep -o 'https://github\.com/[^/ ]*/[^/ ]*/issues/[0-9]*' | head -n 1)
  issue=${issue:+${issue##*/}}
  [ "$(_fm_sr_kv "$climb" screen)" != yes ] || screen=' The change shows on a screen, so the pull request waits for the captain'"'"'s look before it merges; say so in its body.'
  rev=$(fm_session_runner_get "$state" "$id" best_rev)
  note="The climb reached its target and its held-back cases improved, so its best version, commit $rev, is on this branch. This is session $(( $(fm_session_runner_get "$state" "$id" session) + 1 )), a fresh session on the same branch with the same instructions: do not change the code or add a commit; push the branch as it is, so the pull request's head is exactly commit $rev, open the pull request as the Definition of done says, with ${issue:+\`Closes #$issue\` and }these Report fields in its body, then append the done status line.$screen"$'\n\n'"$(fm_climb_fields "$state" "$id")"
  fm_session_runner_set "$state" "$id" "deliver_rev=$rev"
  case "$(_fm_sr_relaunch "$state" "$data" "$meta" "$id" "$now" "$rev" "$note" climb-deliver deliver)" in
    relaunched) ;;
    *) printf 'relaunch-failed\n'; return 0 ;;
  esac
  if [ -n "$screen" ] && [ "$(_fm_sr_kv "$(fm_session_runner_spec "$dir/spec.md")" climb)" = judged ]; then
    # The screen ending (bin/fm-climb-judge-lib.sh): a preview and a card.
    fm_wake_append check "session-runner:$id:climb-screen" \
      "check: session-runner $id: its judged climb reached its target and is opening its pull request; $(_fm_climb_show "$state" "$data" "$meta" "$id" deliver); it merges only after the captain's look: once he has looked and says yes, run bin/fm-session-runner.sh looked $id" \
      2>/dev/null || true
  elif [ -n "$screen" ]; then
    fm_wake_append check "session-runner:$id:climb-screen" \
      "check: session-runner $id: its climb reached its target and is opening its pull request; the change shows on a screen, so it waits for the captain's look before it merges" \
      2>/dev/null || true
  fi
  printf 'delivering\n'
}

# fm_climb_step <config> <state> <data> <meta> <id> <now>: one step of the
# climb's current phase; prints what it did, and after a round the stop
# rules' target-met or stopped. A climb that cannot start (_fm_climb_refusal,
# fm_climb_start) is stopped with one `check: session-runner` wake. Every
# step after the dry run passes rewrites the climb board (fm_climb_board).
fm_climb_step() {
  _fm_climb_phase_step "$@"
  fm_climb_board "$2" "$3" "$5"
}

# _fm_climb_phase_step: fm_climb_step without the board.
_fm_climb_phase_step() {
  local config=$1 state=$2 data=$3 meta=$4 id=$5 now=$6 why phase dir k
  fm_climb_config "$config"
  if [ "$(fm_session_runner_get "$state" "$id" climb)" != 1 ]; then
    if why=$(_fm_climb_refusal "$config" "$data" "$meta" "$id") || ! why=$(fm_climb_start "$state" "$data" "$meta" "$id" "$now"); then
      fm_session_runner_set "$state" "$id" session=1 open=0
      _fm_sr_stop "$state" "$data" "$id" "the climb cannot start: $why"
      printf 'start-refused\n'
      return 0
    fi
  fi
  [ "$(fm_session_runner_get "$state" "$id" outcome)" = running ] || { printf '%s\n' "$(fm_session_runner_get "$state" "$id" outcome)"; return 0; }
  phase=$(fm_session_runner_get "$state" "$id" phase)
  case "$phase" in
    climb-scorer | climb-dryrun | climb-heldback)
      if why=$(fm_climb_budget "$state" "$id" "$(date +%s)") && [ -n "$why" ]; then
        _fm_climb_stop "$state" "$data" "$meta" "$id" "$why before reaching its target"
        printf 'stopped\n'
        return 0
      fi
      ;;
  esac
  case "$phase" in
    climb-note)
      [ "$(fm_climb_note "$state" "$id")" = note-filed ] || { printf 'note-waiting\n'; return 0; }
      # The note may have come after the time or tokens ran out.
      if why=$(fm_climb_budget "$state" "$id" "$(date +%s)") && [ -n "$why" ]; then
        _fm_climb_stop "$state" "$data" "$meta" "$id" "$why before reaching its target"
        printf 'stopped\n'
        return 0
      fi
      fm_climb_scorer "$config" "$state" "$data" "$meta" "$id"
      ;;
    climb-scorer)
      dir=$(fm_session_runner_get "$state" "$id" climb_dir)
      k=$(fm_session_runner_get "$state" "$id" scorer_runs)
      if [ -f "$dir/dryrun-${k:-0}.why" ]; then
        fm_climb_scorer "$config" "$state" "$data" "$meta" "$id" "$(cat "$dir/dryrun-$k.why"
          [ ! -s "$dir/dryrun-$k.detail" ] || { printf '\nWhat your scorer printed that made those readings void:\n'; cat "$dir/dryrun-$k.detail"; })"
      else
        fm_climb_scorer "$config" "$state" "$data" "$meta" "$id"
      fi
      ;;
    climb-dryrun)
      if [ "$(_fm_sr_kv "$(fm_session_runner_spec "$(fm_session_runner_get "$state" "$id" climb_dir)/spec.md")" climb)" = judged ]; then
        fm_climb_judged_dryrun "$state" "$data" "$meta" "$id"
      else
        fm_climb_dryrun "$state" "$data" "$meta" "$id"
      fi
      ;;
    climb-round)
      if why=$(fm_climb_caps "$state" "$id" "$(date +%s)") && [ -n "$why" ]; then
        _fm_climb_stop "$state" "$data" "$meta" "$id" "$why before reaching its target"
        printf 'stopped\n'
        return 0
      fi
      why=$(fm_climb_round "$config" "$state" "$data" "$meta" "$id")
      printf '%s\n' "$why"
      [ "$why" != round-stopped ] || return 0
      why=$(fm_climb_after_round "$state" "$data" "$meta" "$id" "$(date +%s)")
      [ "$why" = climbing ] || printf '%s\n' "$why"
      ;;
    climb-heldback) fm_climb_heldback "$state" "$data" "$meta" "$id" "$now" ;;
    climb-rescore) fm_climb_rescore "$state" "$data" "$meta" "$id" "$now" ;;
    *) printf '%s\n' "$phase" ;;
  esac
}

# fm_climb_locked_step <config> <state> <data> <id> <now>: fm_climb_step
# under the task's climb lock; prints climb-busy when another step holds it.
fm_climb_locked_step() {
  local config=$1 state=$2 data=$3 id=$4 now=$5 lock=$2/$4.climb.lock
  fm_lock_try_acquire "$lock" || { printf 'climb-busy\n'; return 0; }
  fm_climb_step "$config" "$state" "$data" "$state/$id.meta" "$id" "$now"
  fm_lock_release "$lock" >/dev/null 2>&1 || true
}

# fm_climb_task <config> <state> <data> <meta> <id> <now>: a pass's handling
# of a climb task (fm_session_runner_task hands climbs here). The climb takes
# its copies only once the task's first turn has ended; a delivering climb
# finishes on the window's done line or recorded PR; otherwise one step runs,
# detached (bin/fm-session-runner.sh climb <id>) so the pass never waits, or
# in the foreground with FM_CLIMB_INLINE=1. Prints what it did.
fm_climb_task() {
  local config=$1 state=$2 data=$3 meta=$4 id=$5 now=$6 outcome why
  fm_session_runner_config "$config" || { printf 'off\n'; return 0; }
  # A preview the Workshop does not show yet, or whose look is over.
  fm_climb_look_pass "$config" "$state" "$data" "$id"
  outcome=$(fm_session_runner_get "$state" "$id" outcome)
  case "$outcome" in finished | stopped) printf '%s\n' "$outcome"; return 0 ;; esac
  # A climb that goes on after a stop clears the fleet ledger wait the stop opened.
  _fm_sr_ledger_resumed "$state" "$id"
  # A decision, blocker, wait, or unread steer of the task's window pauses it.
  fm_session_runner_held "$state" "$id" && { printf 'held\n'; return 0; }
  if [ "$(fm_session_runner_get "$state" "$id" climb)" != 1 ]; then
    why=$(_fm_sr_idle "$state" "$meta" "$id" "$(_fm_sr_gen_epoch "$(fm_meta_get "$meta" spawn_gen)")" "$now") \
      || { printf '%s\n' "$why"; return 0; }
  elif [ "$(fm_session_runner_get "$state" "$id" phase)" = climb-deliver ]; then
    _fm_sr_done "$state" "$meta" "$id" || { printf 'delivering\n'; return 0; }
    [ "$(fm_session_runner_get "$state" "$id" open)" != 1 ] \
      || fm_session_runner_close "$state" "$data" "$meta" "$id" "$now" pr >/dev/null
    if ! why=$(_fm_climb_published "$state" "$meta" "$id"); then
      _fm_sr_stop "$state" "$data" "$id" "its pull request was reported, but $why; do not merge it until it carries that version"
      fm_climb_config "$config"
      fm_climb_board "$state" "$data" "$id"
      printf 'stopped\n'
      return 0
    fi
    # A judged screen climb finishes, so it can merge, only after the look.
    if [ "$(fm_session_runner_get "$state" "$id" look)" = asked ]; then
      fm_session_runner_set "$state" "$id" phase=climb-look
      fm_climb_config "$config"
      fm_climb_board "$state" "$data" "$id"
      printf 'waiting-look\n'
      return 0
    fi
    fm_session_runner_set "$state" "$id" outcome=finished reason=
    _fm_sr_write_report "$data" "$state" "$id"
    fm_climb_config "$config"
    fm_climb_board "$state" "$data" "$id"
    printf 'finished\n'
    return 0
  elif [ "$(fm_session_runner_get "$state" "$id" phase)" = climb-look ]; then
    fm_climb_config "$config"
    if [ "$(fm_session_runner_get "$state" "$id" look)" != given ]; then
      # A card that could not be asked is asked again.
      fm_climb_board "$state" "$data" "$id"
      printf 'waiting-look\n'
      return 0
    fi
    if ! why=$(_fm_climb_published "$state" "$meta" "$id"); then
      _fm_sr_stop "$state" "$data" "$id" "the captain looked, but $why; do not merge the pull request until it carries that version"
      fm_climb_board "$state" "$data" "$id"
      printf 'stopped\n'
      return 0
    fi
    _fm_climb_preview_stop "$state" "$id"
    fm_session_runner_set "$state" "$id" outcome=finished reason=
    _fm_sr_write_report "$data" "$state" "$id"
    fm_climb_config "$config"
    fm_climb_board "$state" "$data" "$id"
    printf 'finished\n'
    return 0
  fi
  if [ "${FM_CLIMB_INLINE:-0}" = 1 ]; then
    fm_climb_locked_step "$config" "$state" "$data" "$id" "$now"
    return 0
  fi
  FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$state FM_CONFIG_OVERRIDE=$config FM_DATA_OVERRIDE=$data \
    nohup "${FM_SESSION_RUNNER_ENTRY:-$FM_SR_BIN/fm-session-runner.sh}" climb "$id" </dev/null >/dev/null 2>&1 &
  printf 'climb-started\n'
}
