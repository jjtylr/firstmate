#!/usr/bin/env bash
# fm-review-level.sh - the ending of a spec at the heavy review level.
#
# A spec's review level is light, standard or heavy (bin/fm-moves.sh level owns
# the setting; docs/configuration.md "Review levels" says what each asks for).
# Heavy asks for two things before the spec's last merge, and this script owns
# both proofs and the gate bin/fm-pr-merge.sh runs on them.
#
# Usage:
#   fm-review-level.sh rehearsal <owner/repo#N> passed|failed --commit <sha> --evidence <file>
#       Record how the spec's rehearsal on X went, at the commit it ran on. The
#       evidence file is copied beside the record. A later rehearsal replaces it.
#   fm-review-level.sh any-heavy
#       Exits 0 when a spec here is at the heavy level (bin/fm-moves.sh
#       heavy-open) and still open, or when that cannot be told because
#       state/moves.json is unreadable; exits 1 when none is.
#   fm-review-level.sh gate <task-id> <pr-url> <text-file> [<owner/repo>]
#       <text-file> holds the pull request's title, description, commit
#       messages and linked issues, and the text the merge itself supplies; <owner/repo> is its GitHub repository, for a bare #N. Exits 0
#       when it closes no heavy spec, or closes one whose proofs are both
#       recorded; otherwise exits 1 and names every proof that is missing.
#
# HOW LONG HEAVY APPLIES. While GitHub does not say the spec's issue is closed,
# read each time: a merge whose text named the spec may have landed on another
# branch, and a closed issue can be opened again. One that cannot be read counts
# as open.
#
# WHICH PULL REQUEST CLOSES A SPEC. One whose text has a closing word GitHub
# honours (close, fix or resolve, in any form) before the spec. A spec that
# lives in another repository than the pull request may never be named there, so
# the spec the task's record names counts as closed too, unless the text says
# `Part of`, `Refs` or `References` that spec, which marks a merge that is not the last.
#
# THE REHEARSAL. It is asked for when the spec names one: a `Rehearsal:` line
# decides when there is one (`Rehearsal: none` names none), else any mention of
# a rehearsal in the spec does. The spec is read from GitHub at the merge.
#
# THE CAPTAIN'S YES is bin/fm-captain-hold.sh merge-yes: a Bridge card he
# answered himself. Nothing a worker writes counts.
#
# The record is data/rehearsals/<owner>/<repo>/<N>.json, {"v":1,"spec",
# "result","commit","at","evidence"}, with the evidence at the same name .txt.
# It counts only when it names this spec, says passed, and has its evidence.
#
# Exit status: 0 done; 1 refused or failed (reason on stderr); 2 usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
export FM_HOME

# shellcheck source=bin/fm-timeout-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-timeout-lib.sh"

usage() { awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; }
die() { printf 'fm-review-level: %s\n' "$*" >&2; exit 1; }
valid_spec() { [[ $1 =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+\#[0-9]+$ ]] && ! [[ $1 =~ (^|/)\.\.?(/|#) ]]; }
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
record_path() { printf '%s/rehearsals/%s.json' "$DATA" "$(lower "$1" | tr '#' '/')"; }

cmd_rehearsal() {
  local spec=${1:-} result=${2:-} commit='' evidence='' file
  [ "$#" -ge 2 ] || { usage >&2; exit 2; }
  shift 2
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --commit) commit=${2:-}; shift ;;
      --evidence) evidence=${2:-}; shift ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  valid_spec "$spec" || die "rehearsal names a spec owner/repo#N, got: $spec"
  case "$result" in passed | failed) ;; *) die "a rehearsal passed or failed, got: $result" ;; esac
  [[ $commit =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] || die "--commit takes the full commit the rehearsal ran on"
  [ -s "$evidence" ] || die "--evidence takes a file holding what the rehearsal printed"
  file=$(record_path "$spec")
  # The old record goes first, so one cut short leaves none, never a pass
  # beside another run's evidence.
  if ! { mkdir -p "$(dirname "$file")" && rm -f "$file" \
    && cp "$evidence" "${file%.json}.txt.tmp.$$" && mv -f "${file%.json}.txt.tmp.$$" "${file%.json}.txt" \
    && jq -n --arg spec "$spec" --arg result "$result" --arg commit "$commit" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --arg evidence "$(basename "${file%.json}.txt")" \
      '{v: 1, spec: $spec, result: $result, commit: $commit, at: $at, evidence: $evidence}' > "$file.tmp.$$" \
    && mv -f "$file.tmp.$$" "$file"; }; then
    die "could not record the rehearsal of $spec"
  fi
  printf 'recorded: the rehearsal of %s %s at %s\n' "$spec" "$result" "$commit"
}

is_closed() {  # <spec>
  [ "$(GH_HOST=github.com fm_run_timed 15 gh api "repos/${1%%#*}/issues/${1##*#}" --jq .state 2>/dev/null)" = closed ]
}

cmd_any_heavy() {
  local specs spec
  [ -e "$STATE/moves.json" ] || return 1
  specs=$("$SCRIPT_DIR/fm-moves.sh" heavy-open 2>/dev/null) || return 0
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    is_closed "$spec" || return 0
  done <<< "$specs"
  return 1
}

# The specs this text closes (or, with `part`, says it is only part of), one
# lower-case owner/repo#N per line.
named_specs() {  # <text-file> <owner/repo> <close|part>
  perl -0777 -ne '
    BEGIN { ($repo, $how) = splice(@ARGV, 0, 2) }
    my $word = $how eq "close" ? qr/(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)/i : qr/(?:part\s+of|refs?|references)/i;
    my $ref = qr{(?:https://github\.com/([\w.-]+/[\w.-]+)/issues/(\d+)|([\w.-]+/[\w.-]+)?\#(\d+))};
    s/`//g;
    while (/(?<![\w-])$word:?\s+$ref/g) {
      my ($r, $n) = defined $2 ? ($1, $2) : ($3 // $repo, $4);
      print lc("$r#$n"), "\n" if length $r;
    }' "$2" "$3" "$1" | sort -u
}

# Whether the spec's text names a rehearsal: prints yes or no.
names_rehearsal() {  # <spec-body-file>
  local line
  line=$(sed 's/[*`]//g' "$1" | grep -iE -m 1 '^[[:space:]>-]*rehearsal:') || line=
  if [ -n "$line" ]; then
    line=$(lower "${line#*:}")
    if [[ $line =~ ^[[:space:]]*none([^a-z]|$) ]]; then printf no; else printf yes; fi
  elif grep -qi 'rehears' "$1"; then
    printf yes
  else
    printf no
  fi
}

# What the heavy spec still lacks, one line each; nothing when it lacks nothing.
missing_proofs() {  # <spec>
  local spec=$1 body file why
  file=$(record_path "$spec")
  body=$(mktemp "${TMPDIR:-/tmp}/fm-review-level.XXXXXX") || { printf 'its text could not be staged\n'; return 0; }
  if ! GH_HOST=github.com fm_run_timed 30 gh api "repos/${spec%%#*}/issues/${spec##*#}" --jq '.body // ""' > "$body" 2>/dev/null || [ ! -s "$body" ]; then
    printf 'the spec could not be read from GitHub, so whether it names a rehearsal is not known\n'
  elif [ "$(names_rehearsal "$body")" = yes ]; then
    if [ ! -f "$file" ]; then
      printf 'the rehearsal on X the spec names has no recorded result (bin/fm-review-level.sh rehearsal)\n'
    elif ! why=$(jq -er --arg s "$spec" 'select(.v == 1 and (.spec | ascii_downcase) == ($s | ascii_downcase)) | .result | strings' "$file" 2>/dev/null); then
      printf 'the record of its rehearsal could not be read as one of this spec (%s)\n' "$file"
    elif [ "$why" != passed ]; then
      printf 'its rehearsal on X %s\n' "$why"
    elif [ ! -s "${file%.json}.txt" ]; then
      printf 'the evidence of its rehearsal is gone or empty (%s)\n' "${file%.json}.txt"
    fi
  fi
  rm -f "$body"
  why=$("$SCRIPT_DIR/fm-captain-hold.sh" merge-yes "$spec" 2>&1 >/dev/null) \
    || printf "the captain's yes to this merge: %s\n" "$(printf '%s' "$why" | tail -n 1 | sed 's/^fm-captain-hold: //; s/^error: //')"
}

cmd_gate() {
  local id=${1:-} url=${2:-} text=${3:-} repo=${4:-} closes own heavy spec missing how refused=0
  [ "$#" -ge 3 ] && [ "$#" -le 4 ] && [ -f "$text" ] || { usage >&2; exit 2; }
  closes=$(named_specs "$text" "$repo" close) || die "refusing to merge $url: its text could not be read for the specs it closes"
  own=$(sed -n 's/^spec=//p' "$STATE/$id.meta" 2>/dev/null | head -n 1 \
    | sed 's|^https://github\.com/\([^/]*/[^/]*\)/issues/\([0-9]*\).*$|\1#\2|')
  own=$(lower "$own")
  how=
  if valid_spec "$own" && [ "${own%%#*}" != "$(lower "$repo")" ] \
    && ! printf '%s\n' "$closes" | grep -qxF -- "$own" \
    && ! named_specs "$text" "$repo" part | grep -qxF -- "$own"; then
    how=$own
    closes=$(printf '%s\n%s\n' "$closes" "$own" | grep . | sort -u)
  fi
  [ -n "$closes" ] || return 0
  if ! heavy=$("$SCRIPT_DIR/fm-moves.sh" heavy-open); then
    printf 'error: refusing to merge %s: it closes %s, whose review level could not be read (reason above)\n' "$url" "$(printf '%s' "$closes" | paste -sd, -)" >&2
    return 1
  fi
  while IFS= read -r spec; do
    printf '%s\n' "$heavy" | grep -qxF -- "$spec" || continue
    ! is_closed "$spec" || continue
    missing=$(missing_proofs "$spec")
    if [ -n "$missing" ]; then
      printf 'error: refusing to merge %s: it closes %s, which is at the heavy review level, and this is missing:\n' "$url" "$spec" >&2
      printf '%s\n' "$missing" | sed 's/^/  - /' >&2
      [ "$spec" != "$how" ] || printf 'it is matched by the spec recorded on task %s; a pull request that is not the last says "Part of %s"\n' "$id" "$spec" >&2
      refused=1
    fi
  done <<< "$closes"
  return "$refused"
}

command -v jq >/dev/null 2>&1 || die "jq is required"
case "${1:-}" in
  rehearsal) shift; cmd_rehearsal "$@" ;;
  any-heavy) shift; cmd_any_heavy ;;
  gate) shift; cmd_gate "$@" ;;
  -h | --help) usage ;;
  *) usage >&2; exit 2 ;;
esac
