#!/usr/bin/env bash
# Behavior tests for config/inherit-keep: the primary names an inherited config
# item one secondmate keeps for itself, and a refresh leaves that home's copy
# alone on the local and remote routes while still converging every other home.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

export FM_INHERITABLE_CONFIG="crew-harness supervision-host-off"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-config-inherit-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-config-inherit-keep)

# A primary with no supervision-host-off and a crew-harness value, and two
# secondmate homes that each carry their own supervision-host-off.
new_world() {  # <name> -> prints base dir
  local base="$TMP_ROOT/$1" home
  mkdir -p "$base/primary/config" "$base/primary/data" "$base/primary/state"
  printf 'codex\n' > "$base/primary/config/crew-harness"
  for home in kept other; do
    mkdir -p "$base/$home/config" "$base/$home/data"
    printf 'claude\n' > "$base/$home/config/crew-harness"
    : > "$base/$home/config/supervision-host-off"
  done
  printf '%s\n' "$base"
}

test_local_route_keeps_named_item_only_for_named_home() {
  local base report rc
  base=$(new_world local)
  printf '# homes that keep their own setting\n\nkept supervision-host-off\n' > "$base/primary/config/inherit-keep"
  report="$base/report"
  rc=0
  FM_CONFIG_INHERIT_REPORT="$report" \
    propagate_secondmate_inheritance "$base/primary" "$base/kept" "" "" kept >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "local propagation into the keeping home failed ($rc)"
  propagate_secondmate_inheritance "$base/primary" "$base/other" "" "" other >/dev/null 2>&1 \
    || fail "local propagation into the other home failed"
  assert_present "$base/kept/config/supervision-host-off" "local refresh removed the kept item from the keeping home"
  assert_absent "$base/other/config/supervision-host-off" "local refresh did not remove the item from the other home"
  cmp -s "$base/primary/config/crew-harness" "$base/kept/config/crew-harness" \
    || fail "an item the home does not keep stopped converging"
  assert_grep 'supervision-host-off	unchanged	kept by this home' "$report" "kept item was not reported as kept"
  pass "local route keeps the named item in the named home and still removes it elsewhere"
}

test_local_route_reports_invalid_lines_and_changes_nothing() {
  local base err rc
  base=$(new_world local-invalid)
  printf 'kept supervision-host-of\nkept\nkept firstmate-role\nkept crew-harness extra\n' > "$base/primary/config/inherit-keep"
  err="$base/err"
  rc=0
  propagate_secondmate_inheritance "$base/primary" "$base/other" "" "" other >/dev/null 2>"$err" || rc=$?
  [ "$rc" -ne 0 ] || fail "an invalid keep file was accepted"
  assert_grep 'line 1 names supervision-host-of, which is not an inherited config item' "$err" "unknown item was not named"
  assert_grep "line 2 is not '<secondmate-id> <item>'" "$err" "malformed line was not reported"
  assert_grep 'line 3: firstmate-role cannot be kept' "$err" "firstmate-role was not refused"
  assert_grep "line 4 is not '<secondmate-id> <item>'" "$err" "line with extra field was not reported"
  assert_present "$base/other/config/supervision-host-off" "an invalid keep file still let the refresh remove an item"
  [ "$(cat "$base/other/config/crew-harness")" = claude ] || fail "an invalid keep file still let the refresh copy an item"
  pass "local route names every invalid keep line, refuses firstmate-role, and changes no config item"
}

# Remote route: two remote secondmates behind a fake SSH boundary that runs the
# real receiver inside each synthetic remote home.
make_fake_ssh() {  # <dir>
  cat > "$1/fake-ssh" <<'SH'
#!/usr/bin/env bash
set -eu
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
[ "$2" = fm-remote-entrypoint.sh ] || exit 91
shift 2
[ "$1" = 1 ] || exit 92
decode() { perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$1"; }
root=$(decode "$2")
receiver=$(decode "$3")
args=()
while IFS= read -r -d '' arg; do args+=("$arg"); done < <(decode "$4")
[ "${args[0]}" = fm-remote-inherit.sh ] || exit 93
exec env FM_HOME="$receiver" bash "$root/bin/${args[0]}" "${args[@]:1}"
SH
  chmod +x "$1/fake-ssh"
}

remote_world() {  # <name> -> prints base dir
  local base
  base=$(new_world "$1")
  make_fake_ssh "$base"
  cat > "$base/primary/data/secondmates.md" <<EOF
- kept - Keeping home (host: kept-host; root: $ROOT; home: $base/kept; scope: fixtures; projects: none; added 2026-12-22)
- other - Other home (host: other-host; root: $ROOT; home: $base/other; scope: fixtures; projects: none; added 2026-12-22)
EOF
  printf '%s\n' "$base"
}

remote_push() {  # <base> <id> <generation>
  FM_HOME="$1/primary" FM_ROOT_OVERRIDE="$ROOT" FM_SSH_BIN="$1/fake-ssh" \
    bash "$ROOT/bin/fm-remote-inherit-push.sh" "$2" "$3"
}

test_remote_route_keeps_named_item_only_for_named_home() {
  local base out
  base=$(remote_world remote)
  printf 'kept supervision-host-off\n' > "$base/primary/config/inherit-keep"
  out=$(remote_push "$base" kept 1 2>&1) || fail "remote push to the keeping home failed: $out"
  assert_contains "$out" "unchanged: config/supervision-host-off (kept by this home)" "remote push did not report the kept item"
  remote_push "$base" other 1 > "$base/other.out" 2>&1 || fail "remote push to the other home failed: $(cat "$base/other.out")"
  assert_present "$base/kept/config/supervision-host-off" "remote refresh removed the kept item from the keeping home"
  assert_absent "$base/other/config/supervision-host-off" "remote refresh did not remove the item from the other home"
  cmp -s "$base/primary/config/crew-harness" "$base/kept/config/crew-harness" \
    || fail "an item the remote home does not keep stopped converging"
  pass "remote route keeps the named item in the named home and still removes it elsewhere"
}

test_remote_route_refuses_invalid_keep_file_before_sending() {
  local base out rc
  base=$(remote_world remote-invalid)
  printf 'other firstmate-role\n' > "$base/primary/config/inherit-keep"
  rc=0
  out=$(remote_push "$base" other 1 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "remote push accepted an invalid keep file"
  assert_contains "$out" "firstmate-role cannot be kept" "remote push did not name the refused line"
  assert_present "$base/other/config/supervision-host-off" "remote push changed the home despite an invalid keep file"
  [ "$(cat "$base/other/config/crew-harness")" = claude ] || fail "remote push copied an item despite an invalid keep file"
  pass "remote route refuses an invalid keep file before sending anything"
}

fm_test_run \
  test_local_route_keeps_named_item_only_for_named_home \
  test_local_route_reports_invalid_lines_and_changes_nothing \
  test_remote_route_keeps_named_item_only_for_named_home \
  test_remote_route_refuses_invalid_keep_file_before_sending
