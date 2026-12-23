#!/usr/bin/env bash
# Shared fixtures for the review-request suites (tests/fm-review-request.test.sh
# and tests/fm-review-request-replay.test.sh): disposable main, requesting-mate
# and reviewing-mate homes with synthetic tasks, a fake forge served from files,
# a stubbed terminal so the real bin/fm-send.sh can deliver into a mate's
# inbox, and a reviewing-mate home ready for the real bin/fm-spawn.sh.
# The sourcing suite sources tests/fixtures.sh first and sets TMP_ROOT.
# shellcheck disable=SC2034 # constants are read by the sourcing suites
RR="$ROOT/bin/fm-review-request.sh"

HEAD_A=1111111111111111111111111111111111111111
HEAD_B=2222222222222222222222222222222222222222
PR7=https://github.com/acme/app/pull/7

make_fakebin() {  # <case-dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/gh" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "$FAKE_FORGE/gh.log"
last=
for a in "$@"; do case "$a" in -*) ;; *) last=$a ;; esac; done
case "${1:-} ${2:-}" in
  "pr view")
    n=${3##*/}
    # A slow forge for one pull request: hang until the caller's bound stops it.
    [ ! -e "$FAKE_FORGE/slow-$n" ] || perl -e 'select(undef, undef, undef, 60)'
    [ ! -e "$FAKE_FORGE/fail-pr" ] && [ ! -e "$FAKE_FORGE/fail-pr-$n" ] && [ -f "$FAKE_FORGE/pr-$n.json" ] || exit 1
    cat "$FAKE_FORGE/pr-$n.json"; exit 0 ;;
esac
[ "${1:-}" = api ] || exit 1
case "$last" in
  repos/*/rules/branches/*) [ ! -e "$FAKE_FORGE/fail-branch" ] || exit 1; cat "$FAKE_FORGE/rules.json" 2>/dev/null || echo '[]' ;;
  repos/*/branches/*)
    [ ! -e "$FAKE_FORGE/slow-branch" ] || perl -e 'select(undef, undef, undef, 60)'
    [ ! -e "$FAKE_FORGE/fail-branch" ] || exit 1; cat "$FAKE_FORGE/branch.json" ;;
  repos/*/commits/*/statuses)
    [ ! -e "$FAKE_FORGE/slow-statuses" ] || perl -e 'select(undef, undef, undef, 60)'
    [ ! -e "$FAKE_FORGE/fail-statuses" ] || exit 1
    sha=${last#repos/*/commits/}; sha=${sha%/statuses}
    cat "$FAKE_FORGE/statuses-$sha.json" 2>/dev/null || echo '[]' ;;
  repos/*/commits/*/check-runs) echo '{"check_runs":[]}' ;;
  *) exit 1 ;;
esac
SH
  # A terminal stub that lets fm-send ring the reviewing mate's doorbell. A
  # job's endpoint is live while its window is listed in $FAKE_FORGE/windows
  # (one "<window-id>|<index>|<name>" row per window; see live_job).
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  display-message)
    for a in "$@"; do case "$a" in *cursor_y*) printf '1\n'; exit 0 ;; esac; done
    printf 'fakepane\n' ;;
  capture-pane) printf '╭────╮\n│    │\n╰────╯\n' ;;
  list-windows)
    case "$*" in
      *'#{window_id}|'*) cat "${FAKE_FORGE:-/nonexistent}/windows" 2>/dev/null ;;
      *'#{window_id}'*) cut -d'|' -f1 "${FAKE_FORGE:-/nonexistent}/windows" 2>/dev/null ;;
      *) printf '%s\n' fm-rv fm-ui; cut -d'|' -f3 "${FAKE_FORGE:-/nonexistent}/windows" 2>/dev/null ;;
    esac ;;
  list-panes) cut -d'|' -f1 "${FAKE_FORGE:-/nonexistent}/panes" 2>/dev/null ;;
esac
exit 0
SH
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fb/sleep"
  chmod +x "$fb/gh" "$fb/tmux" "$fb/sleep"
  printf '%s\n' "$fb"
}

# Every synthetic task works on this branch, and every fake pull request is on it.
BRANCH=fm/review-me

# pr_json <state> <draft> <head> [build-status build-conclusion [guard-status guard-conclusion]]
pr_json() {
  printf '{"state":"%s","isDraft":%s,"headRefOid":"%s","headRefName":"%s","baseRefName":"main","statusCheckRollup":[' "$1" "$2" "$3" "${PR_BRANCH:-$BRANCH}"
  printf '{"__typename":"CheckRun","name":"build","status":"%s","conclusion":%s,"startedAt":"2026-01-01T00:00:00Z"},' \
    "${4:-COMPLETED}" "${5:-\"SUCCESS\"}"
  printf '{"__typename":"CheckRun","name":"review-guard","status":"%s","conclusion":%s,"startedAt":"2026-01-01T00:00:00Z"}]}\n' \
    "${6:-IN_PROGRESS}" "${7:-null}"
}

# make_case <name>: echoes the case dir holding main/, ui/, rv/ and forge/.
make_case() {
  local c="$TMP_ROOT/$1"
  mkdir -p "$c/main/state" "$c/main/data" "$c/main/config" "$c/ui/state" "$c/rv/state" "$c/forge"
  make_fakebin "$c" > /dev/null
  {
    printf -- '- ui - interface mate (home: %s; scope: interface work; projects: app; added 2026-12-01)\n' "$c/ui"
    printf -- '- rv - review mate (home: %s; scope: phone reviews; projects: app; added 2026-12-01)\n' "$c/rv"
  } > "$c/main/data/secondmates.md"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$c/main" > "$c/rv/.fm-secondmate-parent"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$c/main" > "$c/ui/.fm-secondmate-parent"
  fm_write_secondmate_meta "$c/main/state/rv.meta" "$c/rv" "sess:fm-rv"
  fm_write_secondmate_meta "$c/main/state/ui.meta" "$c/ui" "sess:fm-ui"
  {
    printf 'deliver on\n'
    printf 'route requester=ui reviewer=rv repo=github.com/acme/app review=acme/review guard=review-guard login=review-bot\n'
  } > "$c/main/config/review-route"
  # The real gate shape: the guard is required; the review mark is a separate
  # status the guard reads, never itself required.
  printf '{"protected":true,"protection":{"required_status_checks":{"contexts":["build","review-guard"],"checks":[]}}}\n' \
    > "$c/forge/branch.json"
  pr_json OPEN false "$HEAD_A" > "$c/forge/pr-7.json"
  ready_task "$c" t1 "$PR7" "$HEAD_A"
  printf '%s\n' "$c"
}

ready_task() {  # <case> <task> <url> <head>
  fm_write_meta "$1/ui/state/$2.meta" "window=sess:fm-$2" "kind=ship" "mode=direct-PR" "branch=$BRANCH" "pr=$3" "pr_head=$4"
  printf 'working [at=900]: building\ndone [at=1000]: PR %s\n' "$3" > "$1/ui/state/$2.status"
}

# scan <case> [env...]: one scan pass in main, as the watcher's check sweep runs it.
scan() {
  local c=$1
  shift
  env PATH="$c/fakebin:$PATH" FAKE_FORGE="$c/forge" FM_HOME="$c/main" FM_ROOT_OVERRIDE="$c/main" \
    FM_SEND_SETTLE=0 "$@" bash "$RR" scan
}

show() {  # <case> [args...]
  local c=$1
  shift
  env PATH="$c/fakebin:$PATH" FAKE_FORGE="$c/forge" FM_HOME="$c/main" bash "$RR" show "$@"
}

records() { find "$1/main/state/review-requests" -maxdepth 1 -type f -name '[0-9a-f]*' ! -name '*.log' 2>/dev/null | sort; }
inbox_count() { find "$1/main/state/rv.inbox" "$1/main/state/rv.inbox/handled" -maxdepth 1 -name '*.msg' 2>/dev/null | wc -l | tr -d ' '; }
field() { sed -n "s/^$2=//p" "$1" | tail -1; }

# A send that fails before anything reaches the inbox (a stop before the send).
failing_send() {  # <case>
  printf '#!/usr/bin/env bash\nprintf "%%s" "$*" | shasum -a 256 >> "%s/sends.log"\nexit 1\n' "$1" > "$1/fail-send"
  chmod +x "$1/fail-send"
  printf '%s\n' "$1/fail-send"
}

# A send whose receipt is lost: the real send lands, then the caller sees a failure.
lost_receipt_send() {  # <case>
  printf '#!/usr/bin/env bash\n"%s" "$@" >/dev/null 2>&1\nexit 1\n' "$ROOT/bin/fm-send.sh" > "$1/lost-send"
  chmod +x "$1/lost-send"
  printf '%s\n' "$1/lost-send"
}


claim() {  # <case> <args...>: claim in the reviewing mate's home
  local c=$1
  shift
  env PATH="$c/fakebin:$PATH" FAKE_FORGE="$c/forge" FM_HOME="$c/rv" bash "$RR" claim "$@"
}

key_of() { basename "$(records "$1" | head -1)"; }

# Every inbox body main sent to <mate>, one record after another.
bodies() {  # <case> <mate>
  local f
  for f in $(find "$1/main/state/$2.inbox" -name '*.msg' 2>/dev/null | sort); do
    bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$f"
    printf '\n====\n'
  done
}

# The one notice body for <phase> that main sent to <mate>.
notice() {  # <case> <mate> <phase>
  local f body
  for f in $(find "$1/main/state/$2.inbox" -name '*.msg' 2>/dev/null | sort); do
    body=$(bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$f")
    case "${body#*Review request }" in
      [0-9a-f]*": $3"$'\n'*) printf '%s\n' "$body"; return 0 ;;
    esac
  done
}

# A job in the reviewing mate's home with a record and a live endpoint but no
# launch receipt: a reviewer started before admission covered it.
reviewer_job() {  # <case> <job> <brief-text>
  fm_write_meta "$1/rv/state/$2.meta" "window=sess:fm-$2" "kind=ship" "review_of=$PR7"
  mkdir -p "$1/rv/data/$2"
  printf '%s\n' "$3" > "$1/rv/data/$2/launch-brief.md"
  live_job "$1" "$2"
}

# Make a reviewing-mate job's recorded endpoint live, or dead.
live_job() {  # <case> <job>
  local w id
  w=$(sed -n 's/^window=//p' "$1/rv/state/$2.meta" | tail -1)
  case "$w" in
    %*) printf '%s|0|fm-%s\n' "$w" "$2" >> "$1/forge/panes" ;;
    *:@*) id=${w#*:}; printf '%s|0|fm-%s\n' "$id" "$2" >> "$1/forge/windows" ;;
    *:*) printf '@%s|0|%s\n' "$(printf '%s' "$2" | cksum | cut -d' ' -f1)" "${w#*:}" >> "$1/forge/windows" ;;
    @*) printf '%s|0|fm-%s\n' "$w" "$2" >> "$1/forge/windows" ;;
  esac
}
dead_job() {  # <case> <job>
  local w
  w=$(sed -n 's/^window=//p' "$1/rv/state/$2.meta" | tail -1)
  w=${w#*:}
  for f in "$1/forge/windows" "$1/forge/panes"; do
    [ -f "$f" ] || continue
    grep -vF -e "$w|" -e "|$w" -e "fm-$2" "$f" > "$f.new" || true
    mv -f "$f.new" "$f"
  done
}

# A launch receipt as the admission writes it, for a spawn with pid <pid>.
receipt() {  # <case> <job> <head> <key> <pid> [<admitted-at>]
  mkdir -p "$1/rv/state/review-launches"
  printf 'job=%s\npr_url=%s\nhead=%s\nkey=%s\nadmitted_at=%s\npid=%s\n' "$2" "$PR7" "$3" "$4" "${6:-$(date +%s)}" "$5" \
    > "$1/rv/state/review-launches/$2.${6:-$(date +%s)}.$5"
}

# A task held on the requesting mate's backlog, as bin/fm-holds-refresh.sh publishes it.
hold_task() {  # <case> <task>
  printf '{"written_at":"2026-12-01T00:00:00Z","holds":[{"item":"%s","spec":null,"hold_kind":"captain","hold_reason":"owner decides"}]}\n' \
    "$2" > "$1/ui/state/holds.json"
}

mark() {  # <case> <head> <state> [login]
  printf '[{"context":"acme/review","state":"%s","creator":{"login":"%s"},"created_at":"2026-01-02T00:00:00Z","target_url":"https://example.invalid/review/run-1"}]\n' \
    "$3" "${4:-review-bot}" > "$1/forge/statuses-$2.json"
}

repair() {  # <case> <args...>: repair in the reviewing mate's home
  local c=$1
  shift
  env PATH="$c/fakebin:$PATH" FAKE_FORGE="$c/forge" FM_HOME="$c/rv" bash "$RR" repair "$@"
}

# The reviewing mate's home made ready for the real bin/fm-spawn.sh.
spawn_world() {  # <case>
  local c=$1
  mkdir -p "$c/rv/data" "$c/rv/projects" "$c/rv/config"
  printf 'codex\n' > "$c/rv/config/crew-harness"
  printf -- '- project [direct-PR] - fixture (added 2026-01-01)\n' > "$c/rv/data/projects.md"
  touch "$c/rv/state/.last-watcher-beat"
  git init --quiet -b main "$c/project"
  printf 'base\n' > "$c/project/README.md"
  git -C "$c/project" add README.md
  git -C "$c/project" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm initial
  git clone --quiet --bare "$c/project" "$c/origin.git"
  git -C "$c/project" remote add origin "file://$c/origin.git"
  git -C "$c/project" fetch --quiet origin
  git -C "$c/project" worktree add --quiet --detach "$c/pool" "$(git -C "$c/project" rev-parse HEAD)"
  make_spawn_fakebin "$c/spawnfake" > /dev/null
  # The spawn's terminal stub knows only its own window; the admission's
  # endpoint reads also see the windows this case made live.
  mkdir -p "$c/spawnwrap"
  # shellcheck disable=SC2016 # the wrapper's own arguments, expanded when it runs
  printf '#!/usr/bin/env bash\ncase "$*" in\n  list-windows*"#{window_id}|"*) cat "${FAKE_FORGE:-/nonexistent}/windows" 2>/dev/null ;;\n  list-windows*"#{window_name}"*) cut -d"|" -f3 "${FAKE_FORGE:-/nonexistent}/windows" 2>/dev/null ;;\nesac\nexec "%s" "$@"\n' \
    "$c/spawnfake/fakebin/tmux" > "$c/spawnwrap/tmux"
  chmod +x "$c/spawnwrap/tmux"
}

# The spawn compares a project's history with its code root's, so it runs from
# a copy of the code root that has a history of its own.
code_copy() {
  local dir="$TMP_ROOT/coderoot"
  if [ ! -d "$dir/bin" ]; then
    mkdir -p "$dir"
    cp -R "$ROOT/bin" "$dir/bin"
    [ ! -d "$ROOT/.agents" ] || cp -R "$ROOT/.agents" "$dir/.agents"
    fm_git_init_commit "$dir" > /dev/null
  fi
  printf '%s\n' "$dir"
}

spawn_review() {  # <case> <job> <brief-lines>: run the real spawn in the reviewing mate's home
  local c=$1 id=$2
  mkdir -p "$c/rv/data/$id"
  cat > "$c/rv/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Review the pull request.
$3

## Firstmate spec
Run the review.

# Definition of done
Delivery contract: mode=direct-PR
Ship branch: fm/$id
EOF
  mkdir -p "$c/rv/user-home"
  FAKE_FORGE="$c/forge" FM_ROOT_OVERRIDE='' FM_HOME="$c/rv" HOME="$c/rv/user-home" CLAUDE_CONFIG_DIR='' \
    FM_STATE_OVERRIDE="$c/rv/state" FM_DATA_OVERRIDE="$c/rv/data" FM_PROJECTS_OVERRIDE="$c/rv/projects" \
    FM_CONFIG_OVERRIDE="$c/rv/config" FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$c/pool" TMUX="${TMUX:-fake,1,0}" \
    PATH="$c/spawnwrap:$c/spawnfake/fakebin:$c/fakebin:$PATH" \
    "$(code_copy)/bin/fm-spawn.sh" "$id" "$c/project" --mode direct-PR --yolo off 2>&1 || return
  # The started reviewer's endpoint is live for main's reads.
  [ ! -f "$c/rv/state/$id.meta" ] || live_job "$c" "$id"
}

# Reviewer starts the launch receipts record for <head> in the reviewing home.
receipts_for() { find "$1/rv/state/review-launches" -maxdepth 1 -type f ! -name '.*' -exec grep -l "^head=$2\$" {} + 2>/dev/null | wc -l | tr -d ' '; }
# bin/fm-spawn.sh makes /tmp/fm-<id> for each job; the suite removes them.
spawn_cleanup() {  # <job>...
  local id
  for id in "$@"; do FM_TEST_CLEANUP_DIRS+=("/tmp/fm-$id"); done
}
