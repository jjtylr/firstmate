#!/usr/bin/env bash
# tests/fm-review-request-replay.test.sh - the spec's failure table
# replayed through the real bin/fm-send.sh delivery, the
# real claim and the real bin/fm-spawn.sh start (fake terminal, fake forge);
# each row prints its elapsed seconds, reviewer starts and final phase. Then
# the report, the delivery switch and a rollback to the version before
# (FM_REVIEW_REQUEST_PREV_ROOT, default: the merge base with origin/main).
set -u

# shellcheck source=tests/review-request-fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/review-request-fixtures.sh"

unset TASKS_AXI_BACKEND || :
command -v tasks-axi >/dev/null 2>&1 || { printf '1..0 # skip tasks-axi is not installed\n'; exit 0; }
command -v jq >/dev/null 2>&1 || { printf '1..0 # skip jq is not installed\n'; exit 0; }

H1=$(rr_sha head-one)
H2=$(rr_sha head-two)
URL7=https://github.com/acme/widgets/pull/7
SLEEPERS="$RR_TMP/.sleepers"
trap '[ ! -f "$SLEEPERS" ] || while read -r p; do kill "$p" 2>/dev/null || true; done < "$SLEEPERS"; fm_test_cleanup' EXIT

# rr_replay_world <name> [deliver]: rr_world, with the reviewing mate's home
# able to start reviewers through the real bin/fm-spawn.sh.
rr_replay_world() {
  local pid identity sb
  rr_world "$@"
  mkdir -p "$REV/config" "$REV/data" "$REV/projects"
  printf 'codex\n' > "$REV/config/crew-harness"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$REV/data/backlog.md"
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\n' > "$REV/.tasks.toml"
  fm_git_init_commit "$W/project"
  fm_git_add_origin "$W/project" "$W/project.origin.git"
  # A live watcher in the reviewing home, as a running mate has.
  sleep 600 >/dev/null 2>&1 &
  pid=$!
  printf '%s\n' "$pid" >> "$SLEEPERS"
  identity=$(FM_STATE_OVERRIDE="$REV/state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$RR_CODE/bin/fm-wake-lib.sh" "$pid")
  mkdir -p "$REV/state/.watch.lock"
  printf '%s\n' "$pid" > "$REV/state/.watch.lock/pid"
  printf '%s\n' "$REV" > "$REV/state/.watch.lock/fm-home"
  printf '%s\n' "$RR_CODE/bin/fm-watch.sh" > "$REV/state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$REV/state/.watch.lock/pid-identity"
  touch "$REV/state/.last-watcher-beat"
  sb="$W/spawnbin"
  mkdir -p "$sb"
  cat > "$sb/tmux" <<'SH'
#!/usr/bin/env bash
w="$FM_FAKE_SPAWN_DIR/windows"
case "$*" in *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;; esac
case "${1:-}" in
  display-message) printf 'firstmate\n' ;;
  list-windows) [ ! -s "$w" ] || cat "$w" ;;
  new-window)
    name= prev=
    for a in "$@"; do [ "$prev" = -n ] && name=$a; prev=$a; done
    printf '%s\n' "$name" >> "$w" ;;
esac
exit 0
SH
  printf '#!/usr/bin/env bash\nexit 0\n' > "$sb/treehouse"
  # shellcheck disable=SC2016 # expanded by the script it writes
  printf '#!/usr/bin/env bash\n[ "${1:-}" = _NPROCESSORS_ONLN ] && { echo 64; exit 0; }\nexit 1\n' > "$sb/getconf"
  chmod +x "$sb"/*
  fm_fake_exit0 "$sb" gh-axi no-mistakes
}

# rr_spawn <job> [key] [review-of]: the reviewing mate starts reviewer <job>
# through the real bin/fm-spawn.sh. Prints its output; its status is spawn's.
rr_spawn() {
  local job=$1 key=${2:-} of=${3:-} wt="$W/wt-$1"
  # A keyed brief names its request's pull request too, as the request asks.
  [ -z "$key" ] || [ -n "$of" ] || [ ! -f "$(rr_record "$key")" ] || of=$(rr_field_of "$key" pr_url)
  mkdir -p "$REV/data/$job"
  {
    printf '# Task\n\n## Captain%ss intent\n\nReview a pull request.\n\n## Firstmate spec\n\n' "'"
    [ -z "$key" ] || printf 'Review request: %s\n' "$key"
    [ -z "$of" ] || printf 'Review of: %s\n' "$of"
    printf '\nReview it and post the mark.\n'
  } > "$REV/data/$job/brief.md"
  tasks-axi show "$job" --file "$REV/data/backlog.md" >/dev/null 2>&1 \
    || tasks-axi add "$job" "review $job" --kind scout --file "$REV/data/backlog.md" >/dev/null
  [ -d "$wt" ] || git -C "$W/project" worktree add --quiet -b "wt-$job" "$wt"
  rr_env FM_HOME="$REV" PATH="$W/spawnbin:$W/fakebin:$PATH" FM_ROOT_OVERRIDE='' FM_STATE_OVERRIDE='' \
    FM_DATA_OVERRIDE='' FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' FM_SPAWN_NO_GUARD=1 \
    TMUX="fake,1,0" FM_BACKEND=tmux FM_FAKE_SPAWN_DIR="$W" FM_FAKE_PANE_PATH="$wt" \
    bash "$RR_CODE/bin/fm-spawn.sh" "$job" "$W/project" --scout 2>&1
}

rr_spawned() {  # <job> <key> [review-of] <label>: the start must launch
  local out rc=0
  out=$(rr_spawn "$1" "$2" "${3:-}") || rc=$?
  [ "$rc" = 0 ] && [ -f "$REV/state/$1.meta" ] || fail "$4: the start of $1 was refused ($rc): $(printf '%s' "$out" | tail -n 3)"
}

rr_refused() {  # <job> <key> [review-of] <label>: the start must not launch
  local out rc=0
  out=$(rr_spawn "$1" "$2" "${3:-}") || rc=$?
  [ "$rc" != 0 ] || fail "$4: the start of $1 should have been refused"
  [ ! -f "$REV/state/$1.meta" ] || fail "$4: a refused start published a task record"
  printf '%s\n' "$out"
}

# Request records in main, whatever their state.
rr_request_count() {
  local f n=0
  for f in "$MAIN/state/review-requests"/*; do
    case "${f##*/}" in *.*|*[!0-9a-f]*) ;; *) [ -f "$f" ] && n=$((n + 1)) ;; esac
  done
  printf '%s\n' "$n"
}

# Reviewer starts of <key>: receipts that recorded an endpoint, whatever the job.
rr_starts() {
  local f n=0
  for f in "$REV/state/review-launches"/*; do
    [ -f "$f" ] && grep -qx "key=$1" "$f" && grep -q '^endpoint=.' "$f" && n=$((n + 1))
  done
  printf '%s\n' "$n"
}

# rr_row <n> <start epoch> <key>: print the row's figures.
rr_row() {
  printf '# replay row %s: elapsed %ss, reviewer starts %s, final phase %s%s\n' "$1" "$(( $(date +%s) - $2 ))" \
    "$(rr_starts "$3")" "$(rr_field_of "$3" phase)" "$( [ -z "$(rr_field_of "$3" end_reason)" ] || printf ' (%s)' "$(rr_field_of "$3" end_reason)")"
}

# Row 1: lost wake, or the request buried under a working update.
test_replay_row_1() {
  local key t0
  t0=$(date +%s)
  rr_replay_world replay-1
  rr_task t1 7 "$H1" "working [at=1700000100]: tidying the notes while the review waits"
  key=$(rr_test_key 7 "$H1")
  rr_scan
  assert_equals 1 "$(rr_inbox_count rev "Review request: $key")" "replay 1: the real send put one request in the inbox"
  rr_rev claim "$key" j1 >/dev/null || fail "replay 1: the claim was refused"
  rr_spawned j1 "$key" "" "replay 1"
  rr_scan
  assert_equals reviewer-started "$(rr_field_of "$key" phase)" "replay 1: the started reviewer is seen"
  assert_equals 1 "$(rr_starts "$key")" "replay 1: one reviewer start"
  rr_row 1 "$t0" "$key"
  pass "replay row 1: with no wake, the request is sent, claimed and started once"
}

# Row 2: lost receipt, concurrent sends, restart after enqueue - one pickup.
test_replay_row_2() {
  local key t0 pid
  t0=$(date +%s)
  rr_replay_world replay-2
  rr_task t1 7 "$H1"
  key=$(rr_test_key 7 "$H1")
  printf '#!/usr/bin/env bash\nbash %q "$@" >/dev/null 2>&1\nexit 1\n' "$RR_CODE/bin/fm-send.sh" > "$W/send-lost.sh"
  chmod +x "$W/send-lost.sh"
  rr_scan FM_REVIEW_REQUEST_SEND="$W/send-lost.sh"
  rr_scan & pid=$!
  rr_scan
  wait "$pid"
  assert_equals 1 "$(rr_inbox_count rev "Review request: $key")" "replay 2: a lost receipt and two scans give one inbox record"
  rr_rev claim "$key" j1 >/dev/null || fail "replay 2: the claim was refused"
  rr_rev claim "$key" j2 >/dev/null 2>&1 && fail "replay 2: a second claim must be refused"
  rr_spawn j1 "$key" > "$W/j1.out" 2>&1 & pid=$!
  rr_spawn j2 "$key" > "$W/j2.out" 2>&1 || true
  wait "$pid" || true
  # The spawn's own task-set lock may turn the claimant away while the other
  # start runs; its retry then starts it.
  [ -f "$REV/state/j1.meta" ] || ! grep -q 'locked by another spawn' "$W/j1.out" || rr_spawned j1 "$key" "" "replay 2: the retry"
  [ -f "$REV/state/j1.meta" ] || fail "replay 2: the claimed reviewer did not start: $(tail -n 3 "$W/j1.out")"
  [ ! -f "$REV/state/j2.meta" ] || fail "replay 2: a second reviewer started"
  assert_equals 1 "$(rr_starts "$key")" "replay 2: one reviewer start"
  rr_row 2 "$t0" "$key"
  pass "replay row 2: a lost receipt, concurrent scans and concurrent starts give one pickup and one reviewer"
}

# Row 3: a manual review already reached the reviewing mate through another inbox.
test_replay_row_3() {
  local key t0 out
  t0=$(date +%s)
  rr_replay_world replay-3
  rr_task t1 7 "$H1"
  key=$(rr_test_key 7 "$H1")
  rr_scan
  rr_spawned m1 "" "$URL7" "replay 3"
  assert_equals 1 "$(sed -n 's/^adopted=//p' "$REV/state/review-claims/$key/claim")" "replay 3: the manual start was adopted"
  out=$(rr_refused m2 "" "$URL7" "replay 3")
  assert_contains "$out" "a reviewer for $URL7 is running (m1)" "replay 3: the second manual start names the reviewer that holds the head"
  rr_scan
  assert_equals reviewer-started "$(rr_field_of "$key" phase)" "replay 3: the adopted reviewer is the request's"
  assert_equals 1 "$(rr_starts "$key")" "replay 3: one reviewer start"
  rr_row 3 "$t0" "$key"
  pass "replay row 3: a manual start is adopted as the one reviewer and a second is refused"
}

# Row 4: restart between claim, launch and receipt.
test_replay_row_4() {
  local key t0 out
  t0=$(date +%s)
  rr_replay_world replay-4
  rr_task t1 7 "$H1"
  key=$(rr_test_key 7 "$H1")
  rr_scan
  rr_rev claim "$key" j1 >/dev/null || fail "replay 4: the claim was refused"
  # A start of j1 that was admitted and died before recording its endpoint.
  rr_admit j1 "$(rr_dead_pid)" --key "$key" >/dev/null || fail "replay 4: the first admission was refused"
  rr_scan
  sleep 2
  rr_scan FM_REVIEW_REQUEST_PROGRESS_STALL_LIMIT=1
  assert_equals 1 "$(rr_inbox_count rev "whether a reviewer runs is unknown")" "replay 4: the reviewing mate is told once"
  [ -f "$REV/state/review-claims/$key/claim" ] || fail "replay 4: nothing is released on a timeout"
  out=$(rr_refused m1 "" "$URL7" "replay 4")
  assert_contains "$out" "unknown" "replay 4: another start is refused while the first is unknown"
  out=$(rr_refused j1 "$key" "" "replay 4")
  assert_contains "$out" "unknown" "replay 4: not even the claiming job starts on a timeout alone"
  rr_rev repair "$key" --release --endpoint-gone >/dev/null || fail "replay 4: the reviewing mate settles it"
  rr_rev claim "$key" j1 >/dev/null || fail "replay 4: the claim after the settle was refused"
  rr_spawned j1 "$key" "" "replay 4: the same reviewer started again once settled"
  rr_scan
  assert_equals reviewer-started "$(rr_field_of "$key" phase)" "replay 4: the actual reviewer is reconciled"
  assert_equals 1 "$(rr_starts "$key")" "replay 4: one reviewer start"
  rr_row 4 "$t0" "$key"
  pass "replay row 4: a start lost after its receipt holds every job until the reviewing mate settles it"
}

# Row 5: no pickup or stale progress - one escalation per stall, capacity apart.
test_replay_row_5() {
  local k1 k2 t0
  t0=$(date +%s)
  rr_replay_world replay-5
  rr_task t1 7 "$H1"
  k1=$(rr_test_key 7 "$H1")
  rr_scan
  sleep 2
  rr_task t2 8 "$H2"
  k2=$(rr_test_key 8 "$H2")
  rr_scan FM_REVIEW_REQUEST_TEST_PICKUP=2
  [ -n "$(rr_field_of "$k1" rewake_at)" ] || fail "replay 5: one window with no pickup re-wakes the request"
  sleep 2
  rr_scan FM_REVIEW_REQUEST_TEST_PICKUP=2
  rr_scan FM_REVIEW_REQUEST_TEST_PICKUP=2
  assert_equals 1 "$(rr_inbox_count rev "$k1 (occurrence 1) for $URL7 at head $H1 has stalled: requested")" "replay 5: no pickup escalates once after the re-wake"
  assert_equals 1 "$(rr_inbox_count rev "Review request: $k2")" "replay 5: an unrelated request is delivered in the same pass"
  rr_rev claim "$k2" j2 >/dev/null || fail "replay 5: the claim was refused"
  mkdir -p "$MAIN/state/review-turns/waits"
  printf 'home=%s\ntask=j2\nreview_of=https://github.com/acme/widgets/pull/8\ndeferred_at=%s\n' "$REV" "$(date +%s)" > "$MAIN/state/review-turns/waits/rev--j2"
  rr_scan FM_REVIEW_REQUEST_TEST_PICKUP=2
  assert_equals waiting-capacity "$(rr_field_of "$k2" phase)" "replay 5: a capacity wait is its own phase"
  assert_equals 1 "$(rr_inbox_count req "$k2 (occurrence 1) for https://github.com/acme/widgets/pull/8 at head $H2: waiting-capacity")" "replay 5: the capacity wait is reported once"
  rr_row 5 "$t0" "$k1"
  pass "replay row 5: a stall escalates once, an unrelated request still moves, a capacity wait is reported apart"
}

# Row 6: the owner replaces the commit after the claim.
test_replay_row_6() {
  local key new t0
  t0=$(date +%s)
  rr_replay_world replay-6
  rr_task t1 7 "$H1"
  key=$(rr_test_key 7 "$H1")
  rr_scan
  rr_rev claim "$key" j1 >/dev/null || fail "replay 6: the claim was refused"
  fm_write_meta "$REQ/state/t1.meta" "kind=ship" "branch=fm/t1" "pr=$URL7" "pr_head=$H2"
  rr_pr 7 "$H2" fm/t1
  rr_statuses "$H2"
  rr_refused j1 "$key" "" "replay 6" >/dev/null
  rr_scan
  new=$(rr_test_key 7 "$H2")
  assert_equals superseded "$(rr_field_of "$key" end_reason)" "replay 6: the old head's request ends"
  assert_equals 1 "$(rr_inbox_count rev "Review request: $new")" "replay 6: the new head is one new request"
  assert_equals 1 "$(rr_inbox_count rev "$key (occurrence 1) for $URL7 at head $H1: requested")" "replay 6: the old head is not redelivered"
  assert_equals 0 "$(rr_starts "$key")" "replay 6: nothing started on the old head"
  rr_row 6 "$t0" "$key"
  pass "replay row 6: a replaced commit refuses the start and opens one new request"
}

# Row 7: the requesting mate is offline at the verdict, then the guard rerun fails.
test_replay_row_7() {
  local key t0
  t0=$(date +%s)
  rr_replay_world replay-7
  rr_task t1 7 "$H1"
  key=$(rr_test_key 7 "$H1")
  rr_scan
  rr_rev claim "$key" j1 >/dev/null || fail "replay 7: the claim was refused"
  rr_spawned j1 "$key" "" "replay 7"
  rr_scan
  rr_statuses "$H1" success "$RR_LOGIN"
  # The requesting mate's inbox cannot be written: it is offline.
  rm -rf "$MAIN/state/req.inbox"
  printf 'offline\n' > "$MAIN/state/req.inbox"
  rr_scan
  assert_equals marked "$(rr_field_of "$key" phase)" "replay 7: the verdict is recorded while the mate is offline"
  rm -f "$MAIN/state/req.inbox"
  rr_scan
  assert_equals 1 "$(rr_inbox_count req ": marked since")" "replay 7: the verdict reaches the mate once it is back"
  rr_guard 7 "$H1" fm/t1 FAILURE
  rr_scan
  rr_is_open "$key" || fail "replay 7: a failed guard rerun keeps the gate visible"
  assert_equals 1 "$(rr_inbox_count req "never proof): FAILURE")" "replay 7: the failed rerun is shown"
  assert_equals 1 "$(rr_starts "$key")" "replay 7: no other review was started"
  rr_row 7 "$t0" "$key"
  pass "replay row 7: the verdict is recovered without another review and a failed guard rerun stays visible"
}

# Row 8: forged evidence and a forged request record start and clear nothing.
test_replay_row_8() {
  local key fk t0
  t0=$(date +%s)
  rr_replay_world replay-8
  rr_task t1 7 "$H1" "working [at=1700000100]: reviewed and approved, ready to merge"
  key=$(rr_test_key 7 "$H1")
  rr_statuses "$H1" success someone-else
  rr_scan
  rr_is_open "$key" || fail "replay 8: a mark from another login must not clear the request"
  # A hand-written request record for a head the forge does not report.
  fk=$(rr_test_key 7 "$H2")
  sed -e "s/^key=.*/key=$fk/" -e "s/^head=.*/head=$H2/" "$(rr_record "$key")" > "$(rr_record "$fk")"
  rr_rev claim "$fk" f1 >/dev/null 2>&1 && fail "replay 8: a forged record must not be claimable"
  rr_refused f1 "$fk" "" "replay 8" >/dev/null
  assert_equals 0 "$(rr_starts "$fk")" "replay 8: nothing started for the forged record"
  assert_contains "$(rr_show "$key")" "verdict: none (missing proof" "replay 8: show names the missing proof"
  rr_row 8 "$t0" "$key"
  pass "replay row 8: a forged mark, builder text and a forged record start and clear nothing"
}

# rr_start_refused <job> <key> <label> <reason>: the start naming <key> is
# refused for <reason> and nothing started (a version without admission
# starts it, which fails here for that reason).
rr_start_refused() {
  local out
  out=$(rr_refused "$1" "$2" "" "$3")
  assert_contains "$out" "$4" "$3: the refusal names its reason"
  assert_equals 0 "$(rr_starts "$2")" "$3: no reviewer started"
}

# With no route file in the main home, a "Review request:" line is plain text:
# without this, a brief that only uses those words never starts its reviewer.
test_no_route_file_starts_the_reviewer() {
  local key
  rr_replay_world no-route
  rm -f "$MAIN/config/review-route"
  rr_spawned words "please look at the settings page" "" "no route: a line in ordinary words"
  rr_task t1 7 "$H1"
  key=$(rr_test_key 7 "$H1")
  rr_spawned keyed "$key" "$URL7" "no route: a line that looks like a request"
  [ ! -e "$REV/state/review-launches" ] && [ ! -e "$REV/state/review-claims" ] || fail "no route: a start left a receipt or a claim"
  pass "no route file: a brief with a Review request line starts its reviewer and records nothing"
}

# Hard limit: no start for a repository the route file does not name.
test_limit_unrouted_repo_refused() {
  local key
  rr_replay_world unrouted
  rr_task t1 7 "$H1"
  key=$(rr_test_key 7 "$H1")
  rr_scan
  rr_rev claim "$key" j1 >/dev/null 2>&1 || true
  printf 'deliver on\nroute requester=req reviewer=rev repo=github.com/acme/other review=%s guard=%s login=%s\n' \
    "$RR_KIND" "$RR_GUARD" "$RR_LOGIN" > "$MAIN/config/review-route"
  rr_start_refused j1 "$key" "unrouted" "no route names $RR_REPO"
  rr_env FM_HOME="$REQ" bash "$RR_CODE/bin/fm-review-request.sh" claim "$key" j2 >/dev/null 2>&1 \
    && fail "unrouted: a home that is not the route's reviewer must not claim"
  pass "a start for a repository the route does not name is refused, and only the route's reviewer claims"
}

# Hard limit: no start for a commit that is not the pull request's current head.
test_limit_not_current_head_refused() {
  local key
  rr_replay_world not-current
  rr_task t1 7 "$H1"
  key=$(rr_test_key 7 "$H1")
  rr_scan
  rr_rev claim "$key" j1 >/dev/null 2>&1 || true
  rr_pr 7 "$H2" fm/t1
  rr_start_refused j1 "$key" "not current" "refused"
  pass "a start for a commit that is not the current head is refused"
}

# The report: the newest ten delivered requests, their time from found to the
# first reviewer start, the unclaimed ones and the duplicate starts.
test_report_figures() {
  local n key out f
  rr_world report
  for n in 1 2 3 4 5 6 7 8 9 10 11; do rr_task "t$n" "$((40 + n))" "$(rr_sha "r$n")"; done
  # Discovery resumes from its cursor, so a few passes find all eleven.
  for n in 1 2 3 4 5 6; do
    [ "$(rr_inbox_count rev "Review request: ")" -ge 11 ] || rr_scan FM_REVIEW_REQUEST_SCAN_BUDGET=25
  done
  assert_equals 11 "$(rr_inbox_count rev "Review request: ")" "report: all eleven requests were delivered"
  for n in 1 2 3 4 5 6 7 8 9 10 11; do
    key=$(rr_test_key "$((40 + n))" "$(rr_sha "r$n")")
    # Found at a fixed minute each, newest last.
    sed -i.bak "s/^created_at=.*/created_at=2026-12-01T00:$(printf '%02d' "$n"):00Z/" "$(rr_record "$key")"
    rm -f "$(rr_record "$key").bak"
    [ "$n" = 5 ] && continue
    rr_rev claim "$key" "j$n" >/dev/null || fail "report: the claim of $key was refused"
    f=$(rr_admit "j$n" "$(rr_dead_pid)" --key "$key") || fail "report: the start of j$n was refused"
    rr_rev launched "$f" "tmux:fm-j$n" >/dev/null
    # Started 30 seconds after it was found (request 11: 600 seconds).
    sed -i.bak -e "s/^launched_at=.*/launched_at=2026-12-01T00:$(printf '%02d' "$n"):30Z/" \
      -e 's/^launched_at=2026-12-01T00:11:30Z/launched_at=2026-12-01T00:21:00Z/' "$f"
    rm -f "$f.bak"
  done
  # The duplicates a second reviewer can make: another job on request 9's
  # head, and the same job started again on request 8 by a later opening.
  key=$(rr_test_key 49 "$(rr_sha r9)")
  printf 'schema=fm-review-request.v1\nkey=%s\noccurrence=1\njob=x9\nhead=%s\npid=1\npid_start=\nadmitted_at=2026-12-01T00:09:45Z\nendpoint=tmux:fm-x9\n' \
    "$key" "$(rr_sha r9)" > "$REV/state/review-launches/x9.1.1"
  key=$(rr_test_key 48 "$(rr_sha r8)")
  printf 'schema=fm-review-request.v1\nkey=%s\noccurrence=2\njob=j8\nhead=%s\npid=1\npid_start=\nadmitted_at=2026-12-01T00:08:50Z\nendpoint=tmux:fm-j8\n' \
    "$key" "$(rr_sha r8)" > "$REV/state/review-launches/j8.2.1"
  out=$(rr_env bash "$RR_CODE/bin/fm-review-request.sh" report 2>&1) || fail "report: the report failed: $out"
  printf '%s\n' "$out" | sed 's/^/# /'
  assert_contains "$out" "requests: 10, unclaimed: 1, duplicate starts: 2, unknown starts: 0, longest ready to start: 600s" "report: the totals over the newest ten"
  assert_not_contains "$out" "$(rr_test_key 41 "$(rr_sha r1)")" "report: the oldest request is outside the newest ten"
  assert_contains "$out" "$(rr_test_key 45 "$(rr_sha r5)") https://github.com/acme/widgets/pull/45 $(rr_sha r5): claimed no, reviewer starts 0, unknown starts 0, ready to start not started" "report: the unclaimed request"
  assert_contains "$out" "claimed yes, reviewer starts 1, unknown starts 0, ready to start 30s" "report: a start's time from found"
  assert_contains "$out" "$(rr_test_key 48 "$(rr_sha r8)") https://github.com/acme/widgets/pull/48 $(rr_sha r8): claimed yes, reviewer starts 2" "report: the same job started twice counts twice"
  # It only reads, and fails when a mate's record cannot be read.
  f=$(find "$MAIN/state/review-requests" "$REV/state" -type f | sort | xargs shasum | shasum)
  chmod 000 "$REV/state/review-launches/x9.1.1"
  rr_env bash "$RR_CODE/bin/fm-review-request.sh" report >/dev/null 2>&1 && fail "report: an unreadable mate record must fail the report"
  chmod 644 "$REV/state/review-launches/x9.1.1"
  assert_equals "$f" "$(find "$MAIN/state/review-requests" "$REV/state" -type f | sort | xargs shasum | shasum)" "report: the report changes no record"
  pass "report: ready-to-start time, unclaimed requests and duplicate starts over the newest ten"
}

# Turning automatic delivery off keeps every request, and on sends each
# still-ready undelivered request once.
test_disable_keeps_requests() {
  local k1 k2 k3 before
  rr_world switch
  rr_task t1 7 "$H1"
  k1=$(rr_test_key 7 "$H1")
  rr_scan
  assert_equals 1 "$(rr_inbox_count rev "Review request: $k1")" "switch: delivered while on"
  { printf 'deliver off\n'; rr_route_line; } > "$MAIN/config/review-route"
  rr_task t2 8 "$H2"
  k2=$(rr_test_key 8 "$H2")
  rr_task t3 9 "$(rr_sha head-three)"
  k3=$(rr_test_key 9 "$(rr_sha head-three)")
  rr_scan
  rr_scan
  before=$(rr_request_count)
  assert_equals 3 "$before" "switch: off still finds and keeps every request"
  assert_equals 0 "$(rr_inbox_count rev "Review request: $k2")" "switch: off sends nothing"
  rr_pr 9 "$(rr_sha head-three)" fm/t3 CLOSED
  rr_scan
  rr_is_open "$k3" && fail "switch: off still ends a request that is no longer ready"
  # Removing the line is off too.
  rr_route_line > "$MAIN/config/review-route"
  rr_scan
  { printf 'deliver on\n'; rr_route_line; } > "$MAIN/config/review-route"
  rr_scan
  rr_scan
  assert_equals 3 "$(rr_request_count)" "switch: every request is still on record"
  assert_equals 1 "$(rr_inbox_count rev "Review request: $k2")" "switch: on sends the kept, still-ready request once"
  assert_equals 1 "$(rr_inbox_count rev "Review request: $k1")" "switch: on does not resend a delivered request"
  assert_equals 0 "$(rr_inbox_count rev "Review request: $k3")" "switch: an ended request is not sent"
  pass "delivery off keeps every request and sends nothing; back on sends each waiting request once"
}

# The version before reads a home holding every record this version writes.
test_rollback_reads_records() {
  local prev key f before after out
  prev=${FM_REVIEW_REQUEST_PREV_ROOT:-}
  if [ -z "$prev" ]; then
    prev="$RR_TMP/prev"
    mkdir -p "$prev"
    git -C "$ROOT" archive "$(git -C "$ROOT" merge-base HEAD origin/main 2>/dev/null)" 2>/dev/null | tar -x -C "$prev" 2>/dev/null \
      || fail "rollback: no copy of the version before (set FM_REVIEW_REQUEST_PREV_ROOT)"
  fi
  [ -x "$prev/bin/fm-wake-drain.sh" ] || fail "rollback: $prev is not a firstmate copy"
  [ ! -e "$prev/bin/fm-review-request.sh" ] || fail "rollback: $prev already has this version's command"
  rr_replay_world rollback
  rr_task t1 7 "$H1"
  key=$(rr_test_key 7 "$H1")
  rr_scan
  rr_rev claim "$key" j1 >/dev/null || fail "rollback: claim refused"
  rr_spawned j1 "$key" "" "rollback"
  rr_scan
  printf '1\n' > "$W/forge/repos_acme_widgets_branches_main.rc"
  rr_scan
  rm -f "$W/forge/repos_acme_widgets_branches_main.rc"
  for f in review-requests/"$key" review-requests/"$key".log review-requests/"$key".notices review-requests/.visits review-requests/gaps .wake-queue; do
    [ -e "$MAIN/state/$f" ] || fail "rollback: the fixture lacks $f"
  done
  before=$(find "$MAIN/state/review-requests" "$REV/state/review-claims" "$REV/state/review-launches" -type f | sort | xargs shasum | shasum)
  # The previous wake drain reads the review-request wakes.
  out=$(FM_STATE_OVERRIDE="$MAIN/state" bash "$prev/bin/fm-wake-drain.sh" 2>&1) || fail "rollback: the previous wake drain failed: $out"
  assert_contains "$out" "check: review-request:" "rollback: the previous wake drain shows the review-request wake"
  # The previous inbox reader reads every request and notice.
  for f in "$MAIN/state/rev.inbox"/*.msg "$MAIN/state/req.inbox"/*.msg; do
    [ -f "$f" ] || continue
    # shellcheck disable=SC2016 # expanded by the inner shell
    out=$(bash -c '. "$1/bin/fm-task-inbox-lib.sh"; fm_task_inbox_body "$2"' _ "$prev" "$f") || fail "rollback: the previous reader failed on $f"
    assert_contains "$out" "[rr " "rollback: the previous reader gives the message body"
  done
  # The previous crew-state reader reads both mates and the reviewer.
  for f in rev req; do
    rr_env FM_CREW_STATE_NO_FORGE=1 bash "$prev/bin/fm-crew-state.sh" "$f" >/dev/null 2>&1 \
      || fail "rollback: the previous crew-state reader failed on $f"
  done
  rr_env FM_HOME="$REV" FM_CREW_STATE_NO_FORGE=1 bash "$prev/bin/fm-crew-state.sh" j1 >/dev/null 2>&1 \
    || fail "rollback: the previous crew-state reader failed on the reviewer"
  after=$(find "$MAIN/state/review-requests" "$REV/state/review-claims" "$REV/state/review-launches" -type f | sort | xargs shasum | shasum)
  assert_equals "$before" "$after" "rollback: the version before loses and changes no record"
  # And this version picks the request up again where it was.
  rr_scan
  rr_is_open "$key" || fail "rollback: the request is still open after the roll forward"
  pass "rollback: the version before reads every record this version writes and loses none"
}

# Seam "Pull request head", through the real spawn: the head read last, after
# the claim and the receipt, refuses a start when it moved, and an admitted
# start carries that head into its brief.
test_replay_seam_head() {
  local key variant out
  key=$(rr_test_key 7 "$H1")
  for variant in moved missing raises blocks; do
    rr_replay_world "replay-head-$variant"
    rr_task t1 7 "$H1"
    rr_scan
    rr_rev claim "$key" j1 >/dev/null || fail "replay head ($variant): setup claim refused"
    rr_head_after_readiness "$variant"
    out=$(FM_REVIEW_REQUEST_FINAL_HEAD_LIMIT=1 rr_refused j1 "$key" "" "replay head ($variant)")
    assert_contains "$out" "read just before launch" "replay head ($variant): the last read refused it"
    assert_equals 0 "$(rr_starts "$key")" "replay head ($variant): no reviewer started"
  done
  rr_replay_world replay-head-ok
  rr_task t1 7 "$H1"
  rr_scan
  rr_rev claim "$key" j1 >/dev/null || fail "replay head: setup claim refused"
  rr_spawned j1 "$key" "" "replay head"
  grep -q "^Review head: $H1, read at .* just before launch. Review that commit only.$" "$REV/data/j1/launch-brief.md" \
    || fail "replay head: the launch brief names the head read last"
  pass "replay head: the head read last refuses a moved head and pins an admitted reviewer to its commit"
}

# Seam "Guard and required checks", through the real spawn.
test_replay_seam_guard() {
  local key
  key=$(rr_test_key 7 "$H1")
  rr_replay_world replay-guard
  rr_task t1 7 "$H1"
  rr_scan
  rr_rev claim "$key" j1 >/dev/null || fail "replay guard: setup claim refused"
  printf '1\n' > "$W/forge/repos_acme_widgets_branches_main.rc"
  rr_statuses "$H1" success "$RR_LOGIN"
  rr_refused j1 "$key" "" "replay guard" >/dev/null
  rr_scan
  rr_is_open "$key" || fail "replay guard: an unknown need keeps the request open even with a mark"
  assert_equals 1 "$(rr_wake_count "req/t1: required-checks read failed")" "replay guard: the gap is written once"
  assert_equals 0 "$(rr_inbox_count req ": marked since")" "replay guard: no verdict while the need is unknown"
  assert_equals 0 "$(rr_starts "$key")" "replay guard: nothing started"
  pass "replay guard: an unreadable need starts and clears nothing, and is recorded once"
}

# An unclaimed keyed start is refused by the real spawn.
test_replay_unclaimed_keyed_refused() {
  local key out
  key=$(rr_test_key 7 "$H1")
  rr_replay_world replay-unclaimed
  rr_task t1 7 "$H1"
  rr_scan
  out=$(rr_refused j1 "$key" "" "unclaimed")
  assert_contains "$out" "is not claimed" "unclaimed: the refusal says to claim first"
  assert_equals 0 "$(rr_starts "$key")" "unclaimed: nothing started"
  pass "an unclaimed keyed start is refused before any endpoint"
}

# The view one mate's inbox record gives, read with the existing reader.
rr_mate_view() {  # <mate> <text>
  local f body last=''
  for f in "$MAIN/state/$1.inbox"/*.msg "$MAIN/state/$1.inbox/handled"/*.msg; do
    [ -f "$f" ] || continue
    # shellcheck disable=SC2016 # expanded by the inner shell
    body=$(bash -c '. "$1/bin/fm-task-inbox-lib.sh"; fm_task_inbox_body "$2"' _ "$RR_CODE" "$f") || continue
    case "$body" in *"$2"*) last=$body ;; esac
  done
  [ -n "$last" ] || return 1
  printf '%s\n' "$last" | sed 's/^.*\[rr [0-9a-f]*\] //'
}

# The shared view, through the real spawn: for each of the six phases both
# mates' inboxes carry the same head, owner, both timestamps and next action,
# taken from the record at that phase.
test_replay_shared_view() {
  local key phase a b want
  key=$(rr_test_key 7 "$H1")
  rr_replay_world replay-shared
  rr_task t1 7 "$H1"
  check_phase() {  # <phase>
    want="$key (occurrence 1) for $URL7 at head $H1: $1 since $(rr_field_of "$key" phase_at), found $(rr_field_of "$key" created_at); next action owed by $(rr_field_of "$key" owner): $(rr_field_of "$key" next)."
    assert_equals "$1" "$(rr_field_of "$key" phase)" "shared: the record is at $1"
    a=$(rr_mate_view rev ": $1 since") || fail "shared: the reviewing mate has no $1 view"
    b=$(rr_mate_view req ": $1 since") || fail "shared: the requesting mate has no $1 view"
    assert_contains "$a" "$want" "shared: the reviewing mate's $1 view"
    assert_contains "$b" "$want" "shared: the requesting mate's $1 view"
  }
  rr_scan
  check_phase requested
  rr_rev claim "$key" j1 >/dev/null || fail "shared: claim refused"
  rr_scan
  check_phase picked-up
  mkdir -p "$MAIN/state/review-turns/waits"
  printf 'home=%s\ntask=j1\nreview_of=%s\ndeferred_at=%s\n' "$REV" "$URL7" "$(date +%s)" > "$MAIN/state/review-turns/waits/rev--j1"
  rr_scan
  check_phase waiting-capacity
  rr_spawned j1 "$key" "" "shared"
  rr_scan
  check_phase reviewer-started
  rr_statuses "$H1" failure "$RR_LOGIN"
  rr_scan
  check_phase changes-needed
  assert_contains "$b" "Result: https://example.invalid/result/$RR_LOGIN" "shared: changes needed reaches the requesting mate with the result link"
  rr_statuses "$H1" success "$RR_LOGIN" failure "$RR_LOGIN"
  rr_scan
  check_phase marked
  assert_contains "$b" "Result: https://example.invalid/result/$RR_LOGIN" "shared: the verdict reaches the requesting mate with the result link"
  assert_contains "$b" "next action owed by req:" "shared: after the verdict the requesting mate owes the next action and merges"
  pass "shared view: all six phases reach both mates with the same head, owner, timestamps and next action"
}

if [ "$#" -gt 0 ]; then
  fm_test_run "$@"
else
  fm_test_run \
    test_replay_row_1 test_replay_row_2 test_replay_row_3 test_replay_row_4 \
    test_replay_row_5 test_replay_row_6 test_replay_row_7 test_replay_row_8 \
    test_no_route_file_starts_the_reviewer test_limit_unrouted_repo_refused test_limit_not_current_head_refused \
    test_report_figures test_disable_keeps_requests test_rollback_reads_records \
    test_replay_seam_head test_replay_seam_guard test_replay_unclaimed_keyed_refused test_replay_shared_view
fi
