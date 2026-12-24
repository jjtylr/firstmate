#!/usr/bin/env bash
# Behavioral coverage for bin/fm-capacity.sh: lane counting from task metadata,
# the optional config/lane-capacity target and keyed limits, host-constraint
# verdicts from faked probes, beat pressure files (fresh, late, stale, missing,
# malformed, foreign, several), the --json document, --publish (opt-in, atomic,
# throttled, boots, invalid config), --admit exit codes, captain presence and
# quota runway from fakes, graceful degradation, and a real-host smoke.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-capacity)
CAPACITY="$ROOT/bin/fm-capacity.sh"

# make_home <name> <ship-count> <secondmate-count>: a home with that many
# ship metas and secondmate metas.
make_home() {
  local home="$TMP_ROOT/$1" i
  mkdir -p "$home/state" "$home/config"
  i=0
  while [ "$i" -lt "$2" ]; do
    fm_write_meta "$home/state/ship-$i.meta" "kind=ship" "mode=no-mistakes"
    i=$((i + 1))
  done
  i=0
  while [ "$i" -lt "$3" ]; do
    fm_write_secondmate_meta "$home/state/sm-$i.meta" "$home"
    i=$((i + 1))
  done
  printf '%s\n' "$home"
}

# make_probes <dir> <load1> <mem-free-pct> <cores> <avail-kb>: fake Darwin
# probes. An empty value makes that probe fail.
make_probes() {
  local fakebin
  fakebin=$(fm_fakebin "$1")
  printf '#!/usr/bin/env bash\necho Darwin\n' > "$fakebin/uname"
  cat > "$fakebin/sysctl" <<SH
#!/usr/bin/env bash
case "\$2" in
  vm.loadavg) [ -n "$2" ] && echo "{ $2 1.00 1.00 }" ;;
  kern.memorystatus_level) [ -n "$3" ] && echo "$3" ;;
  hw.logicalcpu) [ -n "$4" ] && echo "$4" ;;
  hw.memsize) [ -f "$fakebin/memsize" ] && cat "$fakebin/memsize" ;;
  kern.boottime) [ -f "$fakebin/boottime" ] && echo "{ sec = \$(cat "$fakebin/boottime"), usec = 0 } Thu Oct  8 21:11:00 2026" ;;
esac
SH
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/getconf"
  cat > "$fakebin/df" <<SH
#!/usr/bin/env bash
[ -n "$5" ] || exit 1
echo "Filesystem 1024-blocks Used Available Capacity Mounted"
echo "/dev/fake 999999999 1 $5 1% /"
SH
  chmod +x "$fakebin"/*
  printf '%s\n' "$fakebin"
}

run_capacity() {  # <home> <fakebin>
  PATH="$2:$BASE_PATH" FM_HOME="$1" "$CAPACITY" 2>&1
}

test_no_target_prints_counts_only() {
  local home fakebin out rc
  home=$(make_home no-target 3 1)
  fakebin=$(make_probes "$TMP_ROOT/p-no-target" 0.50 60 8 20971520)
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "absent target"
  assert_contains "$(printf '%s\n' "$out" | head -1)" \
    'capacity: free_lanes=unknown reason=no-target lanes=3 target=none secondmates=1 load1=0.50 cores=8 mem_free_pct=60 disk_free_mb=20480' \
    "absent target must report counts without inventing one"
  pass "absent config/lane-capacity reports counts and no target"
}

test_no_target_never_prints_constrained_line() {
  local home fakebin out rc
  home=$(make_home no-target-constrained 1 0)
  fakebin=$(make_probes "$TMP_ROOT/p-no-target-constrained" 9.50 9 8 1048576)
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "absent target on a constrained host"
  assert_contains "$out" 'free_lanes=unknown reason=no-target '     "constrained host without a target must still report no-target"
  assert_not_contains "$out" 'Constrained:'     "the hold-dispatch line is opt-in on config/lane-capacity"
  printf '6\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'Constrained: cpu,memory,disk'     "the hold-dispatch line appears once config/lane-capacity exists"
  pass "the Constrained line is printed only when config/lane-capacity exists"
}

test_target_yields_open_lanes_and_full() {
  local home fakebin out
  home=$(make_home target 2 1)
  fakebin=$(make_probes "$TMP_ROOT/p-target" 0.50 60 8 20971520)
  printf '5\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'capacity: free_lanes=3 reason=ok lanes=2 target=5 secondmates=1 ' \
    "secondmates must not consume lanes"
  printf '2\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'free_lanes=0 reason=full lanes=2 target=2' "target reached must be full"
  printf '1\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'free_lanes=0 reason=full lanes=2 target=1' "over target must not go negative"
  pass "a target yields open lanes, full, and never a negative count"
}

test_host_constraints_close_lanes() {
  local home fakebin out
  home=$(make_home constrained 1 0)
  printf '6\n' > "$home/config/lane-capacity"
  fakebin=$(make_probes "$TMP_ROOT/p-cpu" 8.00 60 8 20971520)
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'free_lanes=0 reason=cpu ' "load at core count must constrain"
  fakebin=$(make_probes "$TMP_ROOT/p-all" 9.50 9 8 1048576)
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'free_lanes=0 reason=cpu,memory,disk ' "every constraint must be named"
  assert_contains "$out" 'Constrained: cpu,memory,disk' "human summary must name constraints"
  fakebin=$(make_probes "$TMP_ROOT/p-edge" 7.99 10 8 5242880)
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'free_lanes=5 reason=ok ' "values just inside thresholds must not constrain"
  pass "cpu, memory, and disk pressure close every lane and are named"
}

test_unavailable_probes_degrade() {
  local home fakebin out rc
  home=$(make_home degrade 1 0)
  printf '4\n' > "$home/config/lane-capacity"
  fakebin=$(make_probes "$TMP_ROOT/p-none" "" "" "" "")
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "unavailable probes"
  assert_contains "$out" 'capacity: free_lanes=3 reason=ok lanes=1 target=4 secondmates=0 load1=unknown cores=unknown mem_free_pct=unknown disk_free_mb=unknown' \
    "unavailable probes must print unknown and not constrain"
  pass "unavailable probes print unknown and do not constrain"
}

test_invalid_target_is_reported() {
  local home fakebin out rc
  home=$(make_home invalid 1 0)
  fakebin=$(make_probes "$TMP_ROOT/p-invalid" 0.50 60 8 20971520)
  printf 'lots\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 1 "$rc" "invalid target"
  assert_contains "$out" 'free_lanes=unknown reason=invalid-target lanes=1 target=invalid' \
    "invalid target must not be guessed"
  assert_contains "$out" 'fm-capacity: config/lane-capacity: line 1: the first line must be the lane cap, one non-negative integer' \
    "invalid target must name the problem"
  local bad
  for bad in '3\n4\n' '1 2\n' '99999999999999999999\n'; do
    printf '%b' "$bad" >"$home/config/lane-capacity"
    out=$(run_capacity "$home" "$fakebin"); rc=$?
    expect_code 1 "$rc" "invalid target $bad"
    assert_contains "$out" 'reason=invalid-target' "target '$bad' must be rejected"
  done
  printf '  3 \n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  assert_contains "$out" 'target=3' "surrounding whitespace is tolerated"
  pass "a malformed target is reported, not guessed"
}

test_real_host_smoke() {
  local home out rc
  home=$(make_home real 0 0)
  out=$(FM_HOME="$home" "$CAPACITY" 2>&1); rc=$?
  expect_code 0 "$rc" "real host"
  case "$(printf '%s\n' "$out" | head -1)" in
    'capacity: free_lanes=unknown reason=no-target lanes=0 target=none secondmates=0 load1='*' cores='*' mem_free_pct='*' disk_free_mb='*) : ;;
    *) fail "real host line malformed: $out" ;;
  esac
  pass "real host probes produce a well-formed report"
}

# write_beat <file> <level> <avail-gb> <total-gb> <runq> <l1> <on-battery> [why]
# [disk-free-gb]: a lookout.beat 1.0 document with one disk row.
write_beat() {
  local why=${8:-} disk=${9:-500}
  local why_json='[]'
  [ -z "$why" ] || why_json="[\"$why\"]"
  cat > "$1" <<JSON
{"schema":"lookout.beat","schema_version":"1.0","host":"beat-host","os":"wsl","interval_s":15,
 "machine":{"id":"beat-host","status":"$2","load":{"l1":$6,"runq_per_core":$5},
  "mem":{"avail_gb":$3,"total_gb":$4,"swap_rate_pps_1m":0.5,"psi_some10":1.25},
  "disks":[{"label":"disk","free_gb":$disk}],"uptime_s":5000,"on_battery":$7,
  "pressure":{"level":"$2","why":$why_json},"beat":{"errors":[]}}}
JSON
}

# run_capacity_jq <home> <fakebin> [args]: like run_capacity, with jq reachable.
run_capacity_jq() {
  local home=$1 fakebin=$2
  shift 2
  PATH="$fakebin:$PATH" FM_HOME="$home" "$CAPACITY" "$@" 2>&1
}

# capacity_doc <home> <fakebin>: the --json document alone, stderr dropped.
capacity_doc() {
  PATH="$2:$PATH" FM_HOME="$1" "$CAPACITY" --json 2>/dev/null
}

test_config_keys_parse_and_refuse_guessing() {
  local home fakebin out rc
  home=$(make_home keys 1 0)
  fakebin=$(make_probes "$TMP_ROOT/p-keys" 0.50 60 8 20971520)
  cat > "$home/config/lane-capacity" <<CFG
# lanes this home runs at once
4   # the cap
min-avail-gb 2.5
min-disk-gb 3
pressure-file $home/beat-a.json
pressure-file $home/beat-b.json
reserve-flag $home/reserved.flag host reserved by the captain
captain-idle 300
max-load1 20
CFG
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "valid keyed config"
  assert_contains "$out" 'capacity: free_lanes=3 reason=ok lanes=1 target=4 ' "keyed config must keep the cap on its first line"
  printf '4\nmin-avail-gb 2\nenforce\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 1 "$rc" "unknown key"
  assert_contains "$out" "fm-capacity: config/lane-capacity: line 3: unknown key 'enforce'" "unknown key must be named with its line"
  assert_contains "$out" 'free_lanes=unknown reason=invalid-target lanes=1 target=invalid' "unknown key must invalidate the cap"
  printf '4\nmax-load1 20\nmax-load1 30\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 1 "$rc" "repeated key"
  assert_contains "$out" 'line 3: max-load1 appears more than once' "a repeated single key must be refused"
  printf '4\nmin-disk-gb lots\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 1 "$rc" "malformed value"
  assert_contains "$out" 'line 2: min-disk-gb needs a non-negative number' "a malformed value must be refused"
  printf 'min-avail-gb 2\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 1 "$rc" "missing cap"
  assert_contains "$out" 'line 1: the first line must be the lane cap' "a file without the cap first must be refused"
  printf '4\npressure-file relative/beat.json\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 1 "$rc" "relative pressure file"
  assert_contains "$out" 'line 2: pressure-file takes one absolute path' "a relative pressure file must be refused"
  pass "keyed config lines parse, and unknown, repeated, or malformed lines are refused"
}

test_fresh_beat_replaces_probes() {
  local home fakebin out doc
  home=$(make_home beat 1 0)
  # Probes say constrained on load; a fresh ok beat replaces them.
  fakebin=$(make_probes "$TMP_ROOT/p-beat" 9.00 60 8 20971520)
  write_beat "$home/beat.json" ok 13.5 25.2 0.29 24.7 false
  printf '4\npressure-file %s\n' "$home/beat.json" > "$home/config/lane-capacity"
  out=$(run_capacity_jq "$home" "$fakebin")
  assert_contains "$out" 'capacity: free_lanes=3 reason=ok lanes=1 target=4 secondmates=0 load1=9.00 cores=8 ' \
    "a fresh ok beat must replace the raw load probe"
  assert_contains "$out" 'Pressure: ok from beat.' "the summary must name the beat basis"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'beat|ok|13.5|25.2|0.29|0.5|1.25|24.7|false|disk:500|beat-host' \
    "$(printf '%s\n' "$doc" | jq -r '.pressure | [.basis,.level,.avail_gb,.total_gb,.runq_per_core,.swap_rate_pps_1m,.mem_stall_pct,.load1,.on_battery,(.disks[0] | "\(.label):\(.free_gb)")] | join("|")')|$(printf '%s\n' "$doc" | jq -r .machine)" \
    "the document must carry the beat's own numbers and host"
  write_beat "$home/beat.json" warn 13.5 25.2 0.29 2.0 false "swapping 410 pages/s"
  out=$(run_capacity_jq "$home" "$fakebin")
  assert_contains "$out" 'free_lanes=0 reason=pressure ' "a warn beat must close lanes"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'false|pressure warn|pressure_why=1' \
    "$(printf '%s\n' "$doc" | jq -r '"\(.verdict.admit)|\(.verdict.reasons | join(","))|\(.pressure.why | join(","))"')" \
    "the verdict must refuse with the beat's level and only count its reasons"
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" "$CAPACITY" --json 2>&1 >/dev/null)
  assert_contains "$out" 'fm-capacity: reason: pressure warn: swapping 410 pages/s' "the beat's own reason must stay on stderr"
  pass "a fresh beat replaces probes, and its warn level closes lanes with its reason"
}

test_late_stale_missing_and_malformed_beats() {
  local home fakebin out doc now
  home=$(make_home stale 1 0)
  fakebin=$(make_probes "$TMP_ROOT/p-stale" 0.50 60 8 20971520)
  now=$(date +%s)
  printf '4\npressure-file %s\n' "$home/beat.json" > "$home/config/lane-capacity"
  write_beat "$home/beat.json" ok 13.5 25.2 0.29 2.0 false
  fm_touch_epoch "$((now - 45))" "$home/beat.json"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'beat|true' "$(printf '%s\n' "$doc" | jq -r '"\(.pressure.basis)|\(.pressure.why | any(test("^beat-host: beat 4[5-9] s old$")))"')" \
    "a late beat must still count, with its age in why"
  fm_touch_epoch "$((now - 600))" "$home/beat.json"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'probe|ok|true' "$(printf '%s\n' "$doc" | jq -r '"\(.pressure.basis)|\(.pressure.level)|\(.pressure.why | any(test("^beat-host: beat 60[0-9] s old$")))"')" \
    "a stale beat must fall back to probes with its age in why"
  out=$(run_capacity_jq "$home" "$fakebin")
  assert_contains "$out" 'capacity: free_lanes=3 reason=ok ' "a stale beat must not close lanes"
  rm -f "$home/beat.json"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'probe|pressure-file 1: beat absent' "$(printf '%s\n' "$doc" | jq -r '"\(.pressure.basis)|\(.pressure.why | join(","))"')" \
    "a missing beat must fall back to probes"
  printf '{not json' > "$home/beat.json"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'probe|pressure-file 1: beat unreadable' "$(printf '%s\n' "$doc" | jq -r '"\(.pressure.basis)|\(.pressure.why | join(","))"')" \
    "a malformed beat must fall back to probes"
  printf '{"schema":"lookout.beat","schema_version":"2.0","machine":{}}' > "$home/beat.json"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'probe|pressure-file 1: not a lookout.beat 1.x document' "$(printf '%s\n' "$doc" | jq -r '"\(.pressure.basis)|\(.pressure.why | join(","))"')" \
    "a foreign document must fall back to probes"
  fakebin=$(make_probes "$TMP_ROOT/p-stale-none" "" "" "" "")
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'none|unknown|true' "$(printf '%s\n' "$doc" | jq -r '"\(.pressure.basis)|\(.pressure.level)|\(.verdict.admit)"')" \
    "no beat and no probe must leave pressure unknown without refusing"
  pass "late beats count, and stale, missing, malformed, or foreign beats fall back to probes"
}

test_several_pressure_files() {
  local home fakebin doc
  home=$(make_home several 0 0)
  fakebin=$(make_probes "$TMP_ROOT/p-several" 0.50 60 8 20971520)
  write_beat "$home/vm.json" ok 13.5 25.2 0.29 2.0 false "" 700
  write_beat "$home/win.json" critical 2.0 64 1.5 9.0 false "memory 6% available" 40
  printf '4\nmin-disk-gb 60\npressure-file %s\npressure-file %s\n' "$home/vm.json" "$home/win.json" > "$home/config/lane-capacity"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'critical|13.5|2|beat-host: pressure_why=1' \
    "$(printf '%s\n' "$doc" | jq -r '.pressure | "\(.level)|\(.avail_gb)|\(.disks | length)|\(.why | join(","))"')" \
    "the worst fresh level must win while the first fresh file supplies memory"
  assert_equals 'disk: beat-host disk 40 GB free, under 60 GB,pressure critical' \
    "$(printf '%s\n' "$doc" | jq -r '.verdict.reasons | join(",")')" "every fresh disk row must count against min-disk-gb"
  pass "several pressure files: worst level wins, first supplies memory, every disk counts"
}

test_beat_with_missing_fields() {
  local home fakebin out doc
  home=$(make_home sparse 1 0)
  fakebin=$(make_probes "$TMP_ROOT/p-sparse" 24.00 60 32 20971520)
  cat > "$home/beat.json" <<'JSON'
{"schema":"lookout.beat","schema_version":"1.0","host":"mac-host",
 "machine":{"load":{"runq_per_core":0.2},"mem":{"total_gb":16,"swap_rate_pps_1m":0},
  "on_battery":false,"pressure":{"level":"ok","why":[]},
  "beat":{"errors":["sensor /dev/x unreadable","psi absent"]}}}
JSON
  printf '4
min-avail-gb 2
min-disk-gb 60
max-load1 20
pressure-file %s
' "$home/beat.json" > "$home/config/lane-capacity"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'beat|ok|null|16|null|null|false|beat_errors=2|mac-host' \
    "$(printf '%s\n' "$doc" | jq -r '.pressure | [.basis,.level,.avail_gb,.total_gb,.mem_stall_pct,.load1,.on_battery,(.why | join(","))] | map(tostring) | join("|")')|$(printf '%s\n' "$doc" | jq -r .machine)" \
    "missing beat fields must stay empty, not shift later fields"
  assert_equals 'disk: home 20.0 GB free, under 60 GB,load: 24.00 over its max-load1 20' \
    "$(printf '%s\n' "$doc" | jq -r '.verdict.reasons | join(",")')" \
    "limits must fall back to probes where the beat is silent"
  printf '%s\n' "$doc" > "$TMP_ROOT/sparse-doc.json"
  assert_no_grep /dev/x "$TMP_ROOT/sparse-doc.json" "beat error text must never be published"
  out=$(run_capacity_jq "$home" "$fakebin")
  assert_contains "$out" 'capacity: free_lanes=0 reason=disk,load ' "probe fallbacks must close lanes"
  pass "a beat with missing fields keeps its fields aligned and limits fall back to probes"
}

test_cap_only_memory_rule_unchanged() {
  local home fakebin out
  home=$(make_home cap-only 1 0)
  fakebin=$(make_probes "$TMP_ROOT/p-cap-only" 0.50 11 8 20971520)
  printf '%s\n' 8589934592 > "$fakebin/memsize"
  printf '4\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'capacity: free_lanes=3 reason=ok ' "a cap-only config must keep the under-10-percent memory rule"
  printf '4\nmin-avail-gb 0\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'capacity: free_lanes=0 reason=memory ' "min-avail-gb must apply the lane footprint"
  pass "the lane footprint memory rule applies only with min-avail-gb"
}

test_limits_and_admit() {
  local home fakebin out rc
  home=$(make_home limits 1 0)
  fakebin=$(make_probes "$TMP_ROOT/p-limits" 0.50 60 8 20971520)
  out=$(run_capacity_jq "$home" "$fakebin" --admit); rc=$?
  expect_code 0 "$rc" "admit without config"
  assert_equals '' "$out" "admit without config must change nothing"
  write_beat "$home/beat.json" ok 5.5 25.2 0.29 24.7 true "" 50
  cat > "$home/config/lane-capacity" <<CFG
4
min-avail-gb 5
min-disk-gb 60
max-load1 20
pressure-file $home/beat.json
reserve-flag $home/reserved.flag host reserved by the captain
CFG
  : > "$home/reserved.flag"
  out=$(run_capacity_jq "$home" "$fakebin")
  assert_contains "$out" 'capacity: free_lanes=0 reason=memory,disk,load,reserve,battery ' "every limit must be named in order"
  out=$(run_capacity_jq "$home" "$fakebin" --admit); rc=$?
  expect_code 75 "$rc" "admit under limits"
  assert_contains "$out" 'deferred: lane capacity of this home' "a deferral must print one deferred line"
  assert_contains "$out" 'memory: no room for a 1 GB lane: 5.5 GB available, 5 GB kept; disk: disk 50 GB free, under 60 GB; load: 24.7 over its max-load1 20; captain reserve: host reserved by the captain; on battery' \
    "the deferral must give every reason in words"
  write_beat "$home/beat.json" ok 13.5 25.2 0.29 2.0 false "" 500
  rm -f "$home/reserved.flag"
  out=$(run_capacity_jq "$home" "$fakebin" --admit); rc=$?
  expect_code 0 "$rc" "admit when clear"
  printf '1\n' > "$home/config/lane-capacity"
  out=$(run_capacity_jq "$home" "$fakebin" --admit); rc=$?
  expect_code 75 "$rc" "admit when full"
  assert_contains "$out" 'full: 1 of 1 lanes' "a full home must say so"
  printf '1\nbogus 1\n' > "$home/config/lane-capacity"
  out=$(run_capacity_jq "$home" "$fakebin" --admit); rc=$?
  expect_code 1 "$rc" "admit with invalid config"
  pass "limits close lanes with named reasons, and --admit exits 0, 75, or 1"
}

# The fixed-cap path, pinned as explicit expected output: a cap with room under
# its floors, a full cap whose floors are all breached, and the --admit exits.
test_fixed_cap_scenarios() {
  local home fakebin out rc
  home=$(make_home fixed-scenarios 3 0)
  fakebin=$(make_probes "$TMP_ROOT/p-fixed-scenarios" 6.50 41 18 209715200)
  printf '%s\n' 51539607552 > "$fakebin/memsize"
  printf '14\nmin-avail-gb 4\nmin-disk-gb 20\nmax-load1 24\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "a cap with room"
  assert_equals 'capacity: free_lanes=11 reason=ok lanes=3 target=14 secondmates=0 load1=6.50 cores=18 mem_free_pct=41 disk_free_mb=204800' \
    "$(printf '%s\n' "$out" | head -1)" "a cap of 14 with room under its floors must open 11 lanes"
  assert_contains "$out" 'Lanes: 3 running of 14 target, 11 open.' "the summary must count the open lanes"
  assert_not_contains "$out" 'Constrained:' "a cap with room must print no hold line"
  assert_equals '[true,11,[],{"min_avail_gb":4,"min_disk_gb":20,"max_load1":24},{"target":14,"status":"ok"}]' \
    "$(capacity_doc "$home" "$fakebin" | jq -c '[.verdict.admit, .verdict.free_lanes, .verdict.reasons, .limits, .cap]')" \
    "the document must carry the admitting verdict and the limits"
  out=$(run_capacity_jq "$home" "$fakebin" --admit); rc=$?
  expect_code 0 "$rc" "--admit with room"
  assert_equals '' "$out" "--admit with room must print nothing"
  printf '2\nmin-avail-gb 30\nmin-disk-gb 250\nmax-load1 6\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "a full cap over its floors"
  assert_equals 'capacity: free_lanes=0 reason=memory,disk,load lanes=3 target=2 secondmates=0 load1=6.50 cores=18 mem_free_pct=41 disk_free_mb=204800' \
    "$(printf '%s\n' "$out" | head -1)" "a full cap of 2 with every floor breached must name the floors"
  assert_contains "$out" 'Constrained: memory,disk,load - hold new dispatch until it clears.' "the hold line must name every breached floor"
  out=$(run_capacity_jq "$home" "$fakebin" --admit); rc=$?
  expect_code 75 "$rc" "--admit over the floors"
  assert_contains "$out" 'deferred: lane capacity of this home' "the deferral must print one deferred line"
  assert_contains "$out" 'memory: no room for a 1 GB lane: 19.68 GB available, 30 GB kept; disk: home 200.0 GB free, under 250 GB; load: 6.50 over its max-load1 6' \
    "the deferral must give every floor in words"
  pass "fixed caps print pinned report, document, and --admit output with room and over their floors"
}

test_publish_document() {
  local home fakebin rc doc mode i
  home=$(make_home publish 2 1)
  fakebin=$(make_probes "$TMP_ROOT/p-publish" 0.50 60 8 20971520)
  printf '%s\n' 34359738368 > "$fakebin/memsize"
  printf '%s\n' 1791484127 > "$fakebin/boottime"
  fm_write_meta "$home/state/ship-1.meta" "kind=ship" "mode=no-mistakes" "pr=https://github.com/o/r/pull/9"
  printf 'lanes-a\n' > "$home/.fm-secondmate-home"
  mkdir -p "$home/projects/alpha" "$home/projects/beta"
  touch "$home/state/.last-watcher-beat"
  run_capacity_jq "$home" "$fakebin" --publish >/dev/null; rc=$?
  expect_code 0 "$rc" "publish without config"
  assert_absent "$home/state/lane-capacity.json" "no config must publish nothing"
  printf '6\nmin-avail-gb 4\n' > "$home/config/lane-capacity"
  FM_LANE_CAPACITY_PUBLISH_INTERVAL=0 run_capacity_jq "$home" "$fakebin" --publish >/dev/null; rc=$?
  expect_code 0 "$rc" "publish"
  doc=$(cat "$home/state/lane-capacity.json")
  assert_equals 'fm-lane-capacity.v1|lanes-a|2|1|ship-0,ship-1|6|ok|alpha,beta|probe|19.2|32|0.06|4|null|null' \
    "$(printf '%s\n' "$doc" | jq -r '[.schema,.home,.lanes.count,.lanes.pr_ready,(.lanes.ids | join(",")),.cap.target,.cap.status,(.projects | join(",")),.pressure.basis,.pressure.avail_gb,.pressure.total_gb,.pressure.runq_per_core,.limits.min_avail_gb,.limits.max_load1,.quota] | map(tostring) | join("|")')" \
    "the published document must carry lanes, cap, projects, and probe pressure"
  assert_equals 'true|4|not-configured|not-configured|1791484127|[1791484127]|true' \
    "$(printf '%s\n' "$doc" | jq -r '[.verdict.admit,.verdict.free_lanes,.reserve.flag,.captain,.boot_id,(.boots | tojson),(.watcher_beat_age_s < 60)] | map(tostring) | join("|")')" \
    "the published document must carry the verdict, boots, and watcher age"
  mode=$(stat -c %a "$home/state/lane-capacity.json" 2>/dev/null || /usr/bin/stat -f %Lp "$home/state/lane-capacity.json")
  assert_equals 600 "$mode" "the published document must be private"
  # A young document is not republished; a new boot is appended, ten kept.
  printf '%s\n' 1791500000 > "$fakebin/boottime"
  run_capacity_jq "$home" "$fakebin" --publish >/dev/null
  assert_equals '[1791484127]' "$(jq -c .boots "$home/state/lane-capacity.json")" "a young document must not be republished"
  i=1
  while [ "$i" -le 11 ]; do
    printf '%s\n' "$((1791500000 + i))" > "$fakebin/boottime"
    FM_LANE_CAPACITY_PUBLISH_INTERVAL=0 run_capacity_jq "$home" "$fakebin" --publish >/dev/null
    i=$((i + 1))
  done
  FM_LANE_CAPACITY_PUBLISH_INTERVAL=0 run_capacity_jq "$home" "$fakebin" --publish >/dev/null
  assert_equals '10|1791500002|1791500011' "$(jq -r '"\(.boots | length)|\(.boots[0])|\(.boots[-1])"' "$home/state/lane-capacity.json")" \
    "boots must append only on a new boot and keep the last ten"
  printf '6\nlanes 3\n' > "$home/config/lane-capacity"
  FM_LANE_CAPACITY_PUBLISH_INTERVAL=0 run_capacity_jq "$home" "$fakebin" --publish >/dev/null; rc=$?
  expect_code 0 "$rc" "publish with invalid config"
  assert_equals 'invalid|null|false' "$(jq -r '"\(.cap.status)|\(.cap.target)|\(.verdict.admit)"' "$home/state/lane-capacity.json")" \
    "an invalid config must be published as invalid"
  printf '6\n/var/run/fm-reserved.flag host\n' > "$home/config/lane-capacity"
  FM_LANE_CAPACITY_PUBLISH_INTERVAL=0 run_capacity_jq "$home" "$fakebin" --publish >/dev/null
  assert_equals 'config/lane-capacity: line 2: unknown key' "$(jq -r '.verdict.reasons | join(",")' "$home/state/lane-capacity.json")" \
    "an invalid config line must be published by its line and a fixed reason"
  assert_no_grep fm-reserved "$home/state/lane-capacity.json" "a config line's raw text must never be published"
  pass "publish is opt-in, private, throttled, records boots, and publishes an invalid config as invalid"
}

test_captain_and_quota() {
  local home fakebin doc
  home=$(make_home captain 0 0)
  fakebin=$(make_probes "$TMP_ROOT/p-captain" 0.50 60 8 20971520)
  cat > "$fakebin/ioreg" <<SH
#!/usr/bin/env bash
echo "    | |   \\"HIDIdleTime\\" = \$(cat "$fakebin/idle-ns")"
SH
  cat > "$fakebin/quota-axi" <<'SH'
#!/usr/bin/env bash
echo '{"providers":[{"provider":"claude","quotaSemantics":{"effectiveAvailability":[{"scope":"model:x","runway":{"status":"exhausted_now"}},{"scope":"all_models","runway":{"status":"projected_exhaustion"}}]}}]}'
SH
  chmod +x "$fakebin/ioreg" "$fakebin/quota-axi"
  printf '3\ncaptain-idle 300\nquota-provider claude\n' > "$home/config/lane-capacity"
  printf '%s\n' 12000000000 > "$fakebin/idle-ns"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'present|{"provider":"claude","runway":"projected_exhaustion"}' \
    "$(printf '%s\n' "$doc" | jq -c -r '"\(.captain)|\(.quota | tojson)"')" "recent input must read present, quota its all-models runway"
  printf '%s\n' 900000000000 > "$fakebin/idle-ns"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals idle "$(printf '%s\n' "$doc" | jq -r .captain)" "old input must read idle"
  printf 'version: 2\nwords: |\n  gone\n' > "$home/state/.afk-contract"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals away "$(printf '%s\n' "$doc" | jq -r .captain)" "an away record must read away"
  printf '%s\n' "$doc" > "$TMP_ROOT/captain-doc.json"
  assert_no_grep 900000 "$TMP_ROOT/captain-doc.json" "raw idle time must never be published"
  assert_no_grep HIDIdleTime "$TMP_ROOT/captain-doc.json" "raw idle input must never be published"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/quota-axi"
  rm -f "$home/state/.afk-contract"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/ioreg"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'unknown|unknown' "$(printf '%s\n' "$doc" | jq -r '"\(.captain)|\(.quota.runway)"')" \
    "unreadable presence and quota must read unknown"
  pass "captain presence and quota runway publish derived words only, unknown when unreadable"
}

# start_watcher <home>: run the real watcher for that home in the background;
# the suite's cleanup stops it through the arm script.
start_watcher() {
  fm_test_track_watcher_state "$1/state"
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_CONFIG_OVERRIDE="$1/config" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$ROOT/bin/fm-watch.sh" >/dev/null 2>&1 &
}

stop_watcher() {  # <home>
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" "$ROOT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
}

test_watcher_publishes_only_when_opted_in() {
  local on off i
  on=$(make_home watch-on 1 0)
  off=$(make_home watch-off 1 0)
  printf '3\n' > "$on/config/lane-capacity"
  start_watcher "$on"
  start_watcher "$off"
  i=0
  while [ "$i" -lt 150 ] && { [ ! -s "$on/state/lane-capacity.json" ] || [ ! -e "$off/state/.last-watcher-beat" ]; }; do
    sleep 0.1
    i=$((i + 1))
  done
  sleep 2
  stop_watcher "$on"
  stop_watcher "$off"
  assert_present "$off/state/.last-watcher-beat" "the unconfigured watcher must have polled"
  assert_absent "$off/state/lane-capacity.json" "an unconfigured home must publish nothing"
  # The verdict depends on this real host's probes, so only its presence is asserted.
  assert_equals 'fm-lane-capacity.v1|3|true' \
    "$(jq -r '"\(.schema)|\(.cap.target)|\(.verdict.admit | type == "boolean")"' "$on/state/lane-capacity.json" 2>/dev/null)" \
    "the opted-in watcher must publish this home's facts"
  pass "the watcher publishes lane facts only for an opted-in home"
}

# The idle-processor start limit: min-cpu-idle reads a recent sample from
# state, so the spawn gate never waits a sample length, and with no sample it
# defers as unknown and says so while a background sampler takes one.
test_cpu_idle_start_limit() {
  local home fakebin out rc i started
  home=$(make_home cpu-idle 1 0)
  # Load 30 on 8 cores would hold a start back under the load-against-cores rule.
  fakebin=$(make_probes "$TMP_ROOT/p-cpu-idle" 30.00 60 8 20971520)
  make_top "$fakebin" 85.0
  cat > "$home/config/lane-capacity" <<CFG
6
min-cpu-idle 25
min-mem-free 20
max-load1 48
admit-spawns
CFG
  started=$(date +%s)
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FM_CPU_IDLE_SAMPLE_SECS=1 "$CAPACITY" --spawn-gate 2>&1); rc=$?
  expect_code 75 "$rc" "a spawn with no room sample yet"
  assert_contains "$out" 'unknown: room sample missing, so this start waits while a fresh sample is taken' \
    "the deferral must say the sample is missing"
  [ $(( $(date +%s) - started )) -lt 20 ] || fail "the spawn gate waited for a sample"
  i=0
  while [ "$i" -lt 100 ] && [ ! -s "$home/state/.cpu-idle" ]; do sleep 0.1; i=$((i + 1)); done
  out=$(cat "$home/state/.cpu-idle" 2>/dev/null)
  assert_contains "$out" 'idle=85.0 secs=1 at=' "the background sampler must keep its reading"
  assert_contains "$out" ' mem_free=60 mem_measure=memorystatus load1=30.00 cores=8 v=2' \
    "the sample must carry the same minute's memory, load and cores"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --spawn-gate 2>&1); rc=$?
  expect_code 0 "$rc" "an idle host admits although load is over the core count: $out"
  write_sample "$home" 'idle=12.5 secs=60' 'mem_free=60 mem_measure=memorystatus load1=30'
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --spawn-gate 2>&1); rc=$?
  expect_code 75 "$rc" "a busy reading"
  assert_contains "$out" 'cpu-idle: 12.5% of processors idle over 60s, under min-cpu-idle 25' "the deferral must give the reading"
  printf 'idle=90 secs=60 at=%s mem_free=60 mem_measure=memorystatus load1=30 v=2\n' "$(( $(date +%s) - 600 ))" > "$home/state/.cpu-idle"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FM_CPU_IDLE_SAMPLE_SECS=1 "$CAPACITY" --spawn-gate 2>&1); rc=$?
  expect_code 75 "$rc" "an old reading"
  assert_contains "$out" 'unknown: room sample stale 600s (limit 180s)' "an old reading must not count"
  i=0
  while [ "$i" -lt 100 ] && ! grep -q 'idle=85.0' "$home/state/.cpu-idle" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
  write_sample "$home" 'idle=85.0 secs=60' 'mem_free=15 mem_measure=memorystatus load1=30'
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --spawn-gate 2>&1); rc=$?
  expect_code 75 "$rc" "too little free memory"
  assert_contains "$out" 'memory: 15% free, under min-mem-free 20' "the memory floor must be named"
  write_sample "$home" 'idle=85.0 secs=60' 'mem_free=60 mem_measure=memorystatus load1=30'
  assert_equals '{"min_avail_gb":null,"min_disk_gb":null,"max_load1":48,"min_cpu_idle":25,"cpu_idle":85,"min_mem_free":20}' \
    "$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --json 2>/dev/null | jq -c '.limits')" \
    "the document must carry the new limits and the reading"
  printf '6\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'free_lanes=0 reason=cpu ' "without min-cpu-idle the load-against-cores rule is unchanged"
  printf 'auto\nmin-cpu-idle 25\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 1 "$rc" "min-cpu-idle in auto mode"
  assert_contains "$out" 'min-cpu-idle needs a lane cap number on the first line' "auto mode must refuse the key"
  printf '6\nmin-cpu-idle 120\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 1 "$rc" "an out-of-range percentage"
  pass "min-cpu-idle reads a kept sample, defers as unknown without one, and replaces the load-against-cores rule"
}

# make_top <fakebin> <idle>: a stand-in top printing that idle share; it counts
# its runs in <fakebin>/top.runs and sleeps <fakebin>/top.sleep seconds first,
# saving its own pid and its sleep's in <fakebin>/top.pids (stop_tops).
make_top() {
  cat > "$1/top" <<SH
#!/usr/bin/env bash
echo run >> "$1/top.runs"
echo "\$\$" >> "$1/top.pids"
if [ -f "$1/top.sleep" ]; then sleep "\$(cat "$1/top.sleep")" & echo "\$!" >> "$1/top.pids"; wait "\$!"; fi
v=\$(cat "$1/idle")
# top -l 2 prints the share since boot first, then the window's.
printf 'CPU usage: 1.0%% user, 1.0%% sys, 98.0%% idle\n'
printf 'CPU usage: 10.0%% user, 5.0%% sys, %s%% idle\n' "\$v"
SH
  chmod +x "$1/top"
  printf '%s\n' "$2" > "$1/idle"
}

# Stop the stand-in tops a case started, by the pids they saved.
stop_tops() {  # <fakebin>
  local p
  while IFS= read -r p; do [ -z "$p" ] || kill "$p" 2>/dev/null || true; done < "$1/top.pids" 2>/dev/null
  rm -f "$1/top.pids"
}

# write_sample <home> <head fields> <tail fields>: a sample taken now.
write_sample() {
  printf '%s at=%s %s v=2\n' "$2" "$(date +%s)" "$3" > "$1/state/.cpu-idle"
}

room_config() {  # <home>
  printf '40\nmin-cpu-idle 25\nmin-mem-free 20\nmax-load1 48\nadmit-spawns\n' > "$1/config/lane-capacity"
}

# make_machine <name>: a root home with three local second mates, each with its
# own processor-idle reading as homes kept them before one sample per machine.
make_machine() {
  local m="$TMP_ROOT/$1" root mate n=0
  root=$(make_home "$1/root" 1 0)
  room_config "$root"
  mkdir -p "$root/data"
  : > "$root/data/secondmates.md"
  for mate in a b c; do
    mate=$(make_home "$1/mate-$mate" 1 0)
    room_config "$mate"
    printf '%s\n' schema=fm-secondmate-parent.v1 route=local "parent_home=$root" > "$mate/.fm-secondmate-parent"
    printf -- '- mate-%s - a local mate (home: %s; scope: work %s; projects: p%s; added 2026-09-01)\n' "$n" "$mate" "$n" "$n" \
      >> "$root/data/secondmates.md"
    n=$((n + 1))
  done
  printf 'idle=31.12 secs=60 at=%s\n' "$(( $(date +%s) - 20 ))" > "$root/state/.cpu-idle"
  printf 'idle=44.70 secs=60 at=%s\n' "$(( $(date +%s) - 50 ))" > "$m/mate-a/state/.cpu-idle"
  printf 'idle=24.82 secs=60 at=%s\n' "$(( $(date +%s) - 10 ))" > "$m/mate-b/state/.cpu-idle"
  printf 'idle=43.33 secs=60 at=%s\n' "$(( $(date +%s) - 900 ))" > "$m/mate-c/state/.cpu-idle"
  printf '%s\n' "$m"
}

# Four homes on one machine read one sample: the replay of four old readings
# (31.12, 44.70, 24.82, and a stale 43.33) agrees once one sample exists, and
# four concurrent samplers take one reading.
test_room_sample_is_shared_by_local_homes() {
  local m fakebin h out rc views=
  m=$(make_machine machine)
  fakebin=$(make_probes "$TMP_ROOT/p-machine" 30.00 60 8 20971520)
  make_top "$fakebin" 30.0
  printf '2\n' > "$fakebin/top.sleep"
  # The old per-home readings disagreed: the mate reading 24.82 would refuse.
  for h in root mate-a mate-b mate-c; do
    PATH="$fakebin:$BASE_PATH" FM_HOME="$m/$h" FM_CPU_IDLE_SAMPLE_SECS=1 "$CAPACITY" --sample-cpu &
  done
  wait
  assert_equals 1 "$(grep -c run "$fakebin/top.runs" 2>/dev/null)" "four homes sampling at once must take one reading"
  assert_contains "$(cat "$m/root/state/.cpu-idle")" 'idle=30.0 secs=1 at=' "the one sample must land in the root home"
  for h in mate-a mate-b mate-c; do
    assert_contains "$(cat "$m/$h/state/.cpu-idle")" 'secs=60' "a second mate's own old reading must be left alone ($h)"
  done
  for h in root mate-a mate-b mate-c; do
    out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$m/$h" "$CAPACITY" --json 2>/dev/null | jq -c '[.room.cpu_idle_pct, .room.decision, .room.sample_at, .room.lanes.machine]')
    views="$views$out
"
    rc=0; PATH="$fakebin:$BASE_PATH" FM_HOME="$m/$h" "$CAPACITY" --spawn-gate >/dev/null 2>&1 || rc=$?
    expect_code 0 "$rc" "home $h on the shared sample"
  done
  assert_equals 1 "$(printf '%s' "$views" | sort -u | grep -c .)" "all four homes must report the same room: $views"
  assert_contains "$views" '[30,"room",' "the shared reading must be the root's sample"
  assert_contains "$views" ',4]' "the machine lane count must cover all four homes"
  # The same fresh sample under the limit refuses in every home alike.
  write_sample "$m/root" 'idle=24.82 secs=60' 'mem_free=60 mem_measure=memorystatus load1=30 cores=8'
  for h in root mate-a mate-b mate-c; do
    out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$m/$h" "$CAPACITY" --spawn-gate 2>&1); rc=$?
    expect_code 75 "$rc" "home $h on a busy shared sample"
    assert_contains "$out" 'cpu-idle: 24.82% of processors idle over 60s, under min-cpu-idle 25' "home $h must name the shared reading"
  done
  pass "four local homes read one sample per machine, agree on it, and four samplers take one reading"
}

# Either side of each limit: 25% idle, 20% free memory, load 48.
test_room_limits_either_side() {
  local home fakebin rc out
  home=$(make_home room-edges 1 0)
  room_config "$home"
  fakebin=$(make_probes "$TMP_ROOT/p-room-edges" 99.00 1 8 20971520)
  check() {  # <expected exit> <idle> <mem> <load> <reason>
    write_sample "$home" "idle=$2 secs=60" "mem_free=$3 mem_measure=memorystatus load1=$4"
    rc=0; out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --spawn-gate 2>&1) || rc=$?
    expect_code "$1" "$rc" "idle $2, memory $3, load $4: $out"
    [ -z "$5" ] || assert_contains "$out" "$5" "idle $2, memory $3, load $4"
  }
  # The live probes (load 99, 1% memory over the 10% floor) are not the room
  # readings: memory is still an independent check, so give it room here.
  fakebin=$(make_probes "$TMP_ROOT/p-room-edges2" 99.00 50 8 20971520)
  check 75 24.9 50 10 'cpu-idle: 24.9% of processors idle over 60s, under min-cpu-idle 25'
  check 0 25.0 50 10 ''
  check 75 50 19.9 10 'memory: 19.9% free, under min-mem-free 20'
  check 0 50 20 10 ''
  check 0 50 50 47.9 ''
  check 75 50 50 48 'load: 48 over its max-load1 48'
  pass "each room limit refuses just under (or at, for load) and admits just inside"
}

# Unknown is not full: a missing, stale, future, malformed, or out-of-range
# reading defers as unknown with its reason and starts one sampler.
# Review round 1, finding 4: only a processor window that finished gives a
# sample. top's first reading is the share since boot, so a run cut off, failed
# or short of its second reading leaves no sample, and the start stays unknown.
test_room_sample_needs_a_finished_window() {
  local home fakebin rc out
  home=$(make_home room-window 1 0)
  room_config "$home"
  fakebin=$(make_probes "$TMP_ROOT/p-room-window" 1.00 50 8 20971520)
  window() {  # <body of the stand-in top after its first reading>
    printf '#!/usr/bin/env bash\necho "$$" >> "%s/top.pids"\nprintf "CPU usage: 1.0%%%% user, 1.0%%%% sys, 98.0%%%% idle\\n"\n%s\n' "$fakebin" "$1" > "$fakebin/top"
    chmod +x "$fakebin/top"
    rm -f "$home/state/.cpu-idle"
    PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FM_CPU_IDLE_SAMPLE_SECS=1 FM_CPU_IDLE_SAMPLE_GRACE=1 "$CAPACITY" --sample-cpu
  }
  window 'sleep 30; printf "CPU usage: 10.0%% user, 5.0%% sys, 60.0%% idle\\n"'
  assert_absent "$home/state/.cpu-idle" "a window cut off after its first reading leaves no sample"
  rc=0; out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --spawn-gate 2>&1) || rc=$?
  expect_code 75 "$rc" "and the start stays unknown"
  assert_contains "$out" 'unknown: room sample missing' "with the reason"
  window 'exit 0'
  assert_absent "$home/state/.cpu-idle" "a run that ends after one reading leaves no sample"
  window 'printf "CPU usage: 10.0%% user, 5.0%% sys, 60.0%% idle\\n"; exit 1'
  assert_absent "$home/state/.cpu-idle" "a run that fails leaves no sample"
  window 'printf "CPU usage: 10.0%% user, 5.0%% sys, 60.0%% idle\\n"'
  assert_contains "$(cat "$home/state/.cpu-idle" 2>/dev/null)" 'idle=60.0 secs=1 ' "a finished window keeps its second reading, not the first"
  stop_tops "$fakebin"
  pass "a processor window that is cut off, fails or lacks its second reading gives no sample"
}

# Review round 1, finding 14: a fixed cap without min-cpu-idle publishes no
# room member, so its document is what the version before printed.
test_fixed_cap_document_has_no_room() {
  local home fakebin
  home=$(make_home fixed-no-room 1 0)
  printf '14\nmin-avail-gb 4\nmax-load1 24\n' > "$home/config/lane-capacity"
  fakebin=$(make_probes "$TMP_ROOT/p-fixed-no-room" 1.00 50 8 20971520)
  assert_equals false "$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --json 2>/dev/null | jq 'has("room")')" \
    "a fixed cap without min-cpu-idle has no room member"
  room_config "$home"
  assert_equals true "$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --json 2>/dev/null | jq 'has("room")')" \
    "with min-cpu-idle it has one"
  pass "the room member appears only with min-cpu-idle"
}

test_room_unknown_readings() {
  local home fakebin rc out now
  home=$(make_home room-unknown 1 0)
  room_config "$home"
  fakebin=$(make_probes "$TMP_ROOT/p-room-unknown" 1.00 50 8 20971520)
  make_top "$fakebin" 80.0
  printf '30\n' > "$fakebin/top.sleep"
  now=$(date +%s)
  unknown() {  # <line> <reason>
    printf '%s\n' "$1" > "$home/state/.cpu-idle"
    rc=0; out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --spawn-gate 2>&1) || rc=$?
    expect_code 75 "$rc" "an unknown reading ($1)"
    assert_contains "$out" "$2" "the unknown reason for: $1"
  }
  unknown "idle=50 secs=60 at=$((now - 400)) mem_free=50 load1=1 v=2" 'unknown: room sample stale'
  unknown "idle=50 secs=60 at=$((now + 3600)) mem_free=50 load1=1 v=2" 'unknown: room sample invalid'
  unknown "idle=50 secs=60 at=soon mem_free=50 load1=1 v=2" 'unknown: room sample invalid'
  unknown "idle=150 secs=60 at=$now mem_free=50 load1=1 v=2" 'unknown: processor idle invalid'
  unknown "secs=60 at=$now mem_free=50 load1=1 v=2" 'unknown: processor idle missing'
  # Memory and load that used to admit when unreadable now hold the start.
  unknown "idle=50 secs=60 at=$now load1=1 v=2" 'unknown: memory free missing'
  unknown "idle=50 secs=60 at=$now mem_free=x load1=1 v=2" 'unknown: memory free invalid'
  unknown "idle=50 secs=60 at=$now mem_free=50 v=2" 'unknown: load missing'
  unknown "idle=50 secs=60 at=$now mem_free=50 load1=-3 v=2" 'unknown: load invalid'
  # Review round 1, finding 11: any future time, a missing or garbled window,
  # and memory without its measure are invalid, however good the numbers look.
  unknown "idle=50 secs=60 at=$(( $(date +%s) + 10 )) mem_free=50 mem_measure=memorystatus load1=1 v=2" 'unknown: room sample invalid'
  unknown "idle=50 at=$now mem_free=50 mem_measure=memorystatus load1=1 v=2" 'unknown: sample window invalid'
  unknown "idle=50 secs=x at=$now mem_free=50 mem_measure=memorystatus load1=1 v=2" 'unknown: sample window invalid'
  unknown "idle=50 secs=0 at=$now mem_free=50 mem_measure=memorystatus load1=1 v=2" 'unknown: sample window invalid'
  unknown "idle=50 secs=60 at=$now mem_free=50 load1=1 v=2" 'unknown: memory free invalid'
  unknown "idle=50 secs=60 at=$now mem_free=50 mem_measure=guess load1=1 v=2" 'unknown: memory free invalid'
  # An old sample line (before this version) has no memory or load.
  unknown "idle=50 secs=60 at=$now" 'unknown: memory free missing'
  assert_not_contains "$out" 'full' "an unknown reading must not be called full"
  assert_equals 1 "$(grep -c run "$fakebin/top.runs" 2>/dev/null)" "a run of unknown verdicts must start one sampler"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --json 2>/dev/null | jq -c '[.room.decision, .room.reasons, .verdict.admit]')
  assert_equals '["unknown",["unknown: memory free missing","unknown: load missing"],false]' "$out" "the document must say unknown and why"
  rm -f "$home/state/.cpu-idle"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --json 2>/dev/null | jq -c '[.room.decision, .room.reasons]')
  assert_equals '["unknown",["unknown: room sample missing"]]' "$out" "a missing sample must be unknown"
  stop_tops "$fakebin"
  pass "missing, stale, future, malformed, and out-of-range readings defer as unknown, never as full, with one sampler"
}

# When the shared sample says there is room, every other agreed limit and
# independent check still holds a start: the live memory and disk floors, a
# captain reserve, the home's lane cap, and a fresh pressure beat's level,
# battery, memory, disk, and load. The room object still says room, so the
# refusal is never read as the Mac being full.
test_room_keeps_every_other_check() {
  local home fakebin rc out
  home=$(make_home room-checks 1 0)
  fakebin=$(make_probes "$TMP_ROOT/p-room-checks" 1.00 60 8 99999999)
  cfg() {  # [extra lines...]
    printf '4\nmin-cpu-idle 25\nmin-mem-free 20\nmax-load1 48\nadmit-spawns\nmin-avail-gb 5\nmin-disk-gb 60\n' > "$home/config/lane-capacity"
    printf 'reserve-flag %s host reserved by the captain\n' "$home/reserved.flag" >> "$home/config/lane-capacity"
    [ "$#" -eq 0 ] || printf '%s\n' "$@" >> "$home/config/lane-capacity"
  }
  gate() {  # <expected exit> <reason or empty> <why>
    write_sample "$home" 'idle=50 secs=60' 'mem_free=50 mem_measure=memorystatus load1=10 cores=8'
    rc=0; out=$(PATH="$fakebin:$PATH" FM_HOME="$home" "$CAPACITY" --spawn-gate 2>&1) || rc=$?
    expect_code "$1" "$rc" "$3: $out"
    [ -z "$2" ] || assert_contains "$out" "$2" "$3"
    assert_equals room "$(PATH="$fakebin:$PATH" FM_HOME="$home" "$CAPACITY" --json 2>/dev/null | jq -r '.room.decision')" \
      "$3: the room decision stays room"
  }
  cfg
  gate 0 '' "the sample with room and nothing else holding"
  fakebin=$(make_probes "$TMP_ROOT/p-room-checks-mem" 1.00 5 8 99999999)
  gate 75 'memory: 5% free' "the live memory floor"
  fakebin=$(make_probes "$TMP_ROOT/p-room-checks-disk" 1.00 60 8 1024)
  gate 75 'disk: 1 MB free' "the live disk floor"
  fakebin=$(make_probes "$TMP_ROOT/p-room-checks-ok" 1.00 60 8 99999999)
  : > "$home/reserved.flag"
  gate 75 'captain reserve: host reserved by the captain' "a captain reserve"
  rm -f "$home/reserved.flag"
  printf '1\nmin-cpu-idle 25\nmin-mem-free 20\nmax-load1 48\nadmit-spawns\n' > "$home/config/lane-capacity"
  gate 75 'full: 1 of 1 lanes' "the home's lane cap"
  cfg "pressure-file $home/beat.json"
  write_beat "$home/beat.json" ok 13.5 25.2 0.29 2.0 false "" 500
  gate 0 '' "a calm fresh beat"
  write_beat "$home/beat.json" warn 13.5 25.2 0.29 2.0 false "swap" 500
  gate 75 'pressure warn' "the beat's pressure level"
  write_beat "$home/beat.json" ok 13.5 25.2 0.29 2.0 true "" 500
  gate 75 'on battery' "the beat's battery"
  write_beat "$home/beat.json" ok 5.5 25.2 0.29 2.0 false "" 500
  gate 75 'memory: no room for a 1 GB lane: 5.5 GB available, 5 GB kept' "the beat's available memory"
  write_beat "$home/beat.json" ok 13.5 25.2 0.29 2.0 false "" 50
  gate 75 'disk: disk 50 GB free, under 60 GB' "the beat's disk"
  write_beat "$home/beat.json" ok 13.5 25.2 0.29 52.0 false "" 500
  gate 75 'load: 52.0 from the pressure beat, over its max-load1 48' "the beat's load"
  pass "a shared sample with room never lifts the other agreed limits or independent checks"
}

# One sampler per measure: the sample, the verdict and the publish read no
# monitor or network service, one sample runs one processor window, and the
# sample line holds only this sampler's own three measures.
test_room_reads_no_monitor() {
  local home fakebin tool out
  home=$(make_home room-no-monitor 1 0)
  room_config "$home"
  fakebin=$(make_probes "$TMP_ROOT/p-room-no-monitor" 1.00 50 8 20971520)
  make_top "$fakebin" 70.0
  for tool in curl wget nc ssh gh python3 node; do
    printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/net.log"\nexit 1\n' "$tool" "$fakebin" > "$fakebin/$tool"
    chmod +x "$fakebin/$tool"
  done
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_CPU_IDLE_SAMPLE_SECS=1 "$CAPACITY" --sample-cpu
  out=$(cat "$home/state/.cpu-idle")
  assert_equals 'idle secs at mem_free mem_measure load1 cores v' "$(printf '%s\n' "$out" | tr ' ' '\n' | cut -d= -f1 | paste -sd ' ' -)" \
    "the sample holds this sampler's processor, memory and load readings only"
  assert_equals 1 "$(grep -c run "$fakebin/top.runs")" "one sample runs one processor window"
  PATH="$fakebin:$PATH" FM_HOME="$home" "$CAPACITY" --spawn-gate >/dev/null 2>&1 || fail "the fresh sample with room must admit"
  PATH="$fakebin:$PATH" FM_HOME="$home" "$CAPACITY" --json >/dev/null 2>&1
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_LANE_CAPACITY_PUBLISH_INTERVAL=0 "$CAPACITY" --publish >/dev/null 2>&1
  run_capacity "$home" "$fakebin" >/dev/null
  assert_absent "$fakebin/net.log" "no monitor, network service or other sampler is read: $(cat "$fakebin/net.log" 2>/dev/null)"
  assert_equals 1 "$(grep -c run "$fakebin/top.runs")" "a verdict on a fresh sample takes no reading of its own"
  pass "room reads no monitor or network service and takes one processor window per sample"
}

# Quick-check gap G5: the machine monitor publishes one record per Mac per
# minute; its reader prints the record's fields under these names (values
# here are neutral). Every one of them is named in the room object, under the
# reading it is closest to or as not a reading of room, and none is the same
# measure as a start reading, so none is reused. A field the monitor added
# would leave this list unaccounted for and fail here.
MONITOR_RECORD='{"cores": 16.0, "memory_gb": 64.0, "in_use_1m_cores": 9.5, "in_use_5m_cores": 8.1,
  "peak_60m_cores": 14.2, "free_gb_5m": 20.4, "pressure_5m": "normal", "swapping_5m": false,
  "reserve_in_use": {"cores": 1.0, "gb": 4.0}, "top": [{"project": "one", "cores": 2.0, "gb": 3.0, "note": null}],
  "unread": []}'

test_room_monitor_record_matches_no_reading() {
  local home fakebin doc out
  home=$(make_home room-monitor 1 0)
  room_config "$home"
  fakebin=$(make_probes "$TMP_ROOT/p-room-monitor" 1.00 50 8 20971520)
  write_sample "$home" 'idle=50 secs=60' 'mem_free=50 mem_measure=memorystatus load1=10 cores=8'
  doc=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --json 2>/dev/null | jq -c '.room.monitor')
  out=$(jq -cn --argjson rec "$MONITOR_RECORD" --argjson m "$doc" '
    ($rec | keys) as $published
    | ([$m.differences[] | .monitor // {} | .fields // [] | .[]] + [$m.other_fields[] | .field]) as $named
    | {unnamed: ($published - $named), unknown: ($named - $published), twice: ($named | group_by(.) | map(select(length > 1)) | map(.[0]))}')
  assert_equals '{"unnamed":[],"unknown":[],"twice":[]}' "$out" "every field the monitor publishes is named once in the room object"
  assert_equals '[false,[]]' "$(printf '%s' "$doc" | jq -c '[.read, .reused]')" "no monitor reading is read or reused"
  assert_equals '[]' "$(printf '%s' "$doc" | jq -c '[.differences[] | select(.monitor != null and .monitor.unit == .start.unit) | .reading]')" \
    "no monitor field measures what a start reading measures"
  assert_equals 'load' "$(printf '%s' "$doc" | jq -r '[.differences[] | select(.monitor == null) | .reading] | join(" ")')" \
    "only load has no monitor field at all"
  pass "every field of the monitor's record is accounted for, and none is a start reading's measure"
}

# The room facts: the document's room object and the report's Room line carry
# every reading, limit, lane count, the decision, its reason, and the next check.
utc_of() { date -u -r "$1" +%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%H:%M:%SZ; }

test_room_document_and_report() {
  local home fakebin out now t0 t1 i
  home=$(make_home room-doc 2 0)
  room_config "$home"
  fakebin=$(make_probes "$TMP_ROOT/p-room-doc" 1.00 50 8 20971520)
  now=$(date +%s)
  printf 'idle=21.5 secs=60 at=%s mem_free=44 mem_measure=memorystatus load1=12.5 cores=8 v=2\n' "$((now - 30))" > "$home/state/.cpu-idle"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --json 2>/dev/null | jq -c --argjson at "$((now - 30))" '.room
    | [.sample_at == $at, .window_s, (.age_s >= 30 and .age_s < 40), .cpu_idle_pct, .mem_free_pct, .mem_measure, .load1, .cores,
       .thresholds, .lanes.home, .lanes.cap, .lanes.machine, .decision, .reasons, (.next_check_at - $at), .source]')
  # The next sample is due at the latest two windows plus the watcher's 30 s
  # publish gap and 5 s of slack after this one.
  assert_equals '[true,60,true,21.5,44,"memorystatus",12.5,8,{"min_cpu_idle":25,"min_mem_free":20,"max_load1":48},2,40,2,"full",["cpu-idle: 21.5% of processors idle over 60s, under min-cpu-idle 25"],155,"root-sample"]' \
    "$out" "the room object must carry every fact"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" "Room: sample taken $(utc_of $((now - 30))), 60s window, 3" "the report must show the sample's time, window and age"
  assert_contains "$out" '21.5% processors idle (min-cpu-idle 25), 44% memory free by memorystatus (min-mem-free 20), load 12.5 (max-load1 48); lanes 2 here of 40, 2 on this machine; full: cpu-idle: 21.5% of processors idle over 60s, under min-cpu-idle 25; next check ' \
    "the report's Room line must give the readings, limits, lanes, decision and reason"
  assert_contains "$out" "; next check $(utc_of $((now + 125)))." "the report must show when the next sample is due"
  # A sample with room is due on the same rule.
  printf 'idle=61.5 secs=60 at=%s mem_free=44 mem_measure=memorystatus load1=12.5 cores=8 v=2\n' "$((now - 10))" > "$home/state/.cpu-idle"
  assert_equals "room|$((now + 145))" \
    "$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --json 2>/dev/null | jq -r '"\(.room.decision)|\(.room.next_check_at)"')" \
    "a sample with room gives the same due time"
  # While a reading is unknown a sampler starts at once, so one window from now.
  printf 'idle=61.5 secs=60 at=%s v=2\n' "$((now - 10))" > "$home/state/.cpu-idle"
  make_top "$fakebin" 50.0
  t0=$(date +%s)
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FM_CPU_IDLE_SAMPLE_SECS=999 "$CAPACITY" --json 2>/dev/null | jq -r '"\(.room.decision)|\(.room.next_check_at)"')
  t1=$(date +%s)
  case "$out" in unknown\|*) ;; *) fail "an unknown reading: $out" ;; esac
  [ "${out#*|}" -ge $((t0 + 1004)) ] && [ "${out#*|}" -le $((t1 + 1004)) ] \
    || fail "while unknown the next check is one window and 5 s from now: $out (now $t0-$t1)"
  # The monitor's minute record is not read or reused, and the record says
  # why for each reading: its source, unit and window against the monitor's.
  i=0
  while [ "$i" -lt 100 ] && ! grep -q 'secs=999' "$home/state/.cpu-idle" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
  printf 'idle=61.5 secs=60 at=%s mem_free=44 mem_measure=memorystatus load1=12.5 cores=8 v=2\n' "$(date +%s)" > "$home/state/.cpu-idle"
  assert_equals '{"read":false,"reused":[],"differences":[{"reading":"processor","start":{"source":"top -l 2","unit":"percent of processor time idle","window":"one 60 s window ending at sample_at"},"monitor":{"fields":["cores","in_use_1m_cores","in_use_5m_cores","peak_60m_cores"],"unit":"cores in use, of the cores","window":"1 and 5 minute averages and a 60 minute peak, on the record'"'"'s minute"}},{"reading":"memory","start":{"source":"kern.memorystatus_level","unit":"percent free","window":"one reading at sample_at"},"monitor":{"fields":["memory_gb","free_gb_5m","pressure_5m","swapping_5m"],"unit":"free GB of the memory GB, a pressure level and a swapping flag","window":"5 minutes, on the record'"'"'s minute"}},{"reading":"load","start":{"source":"vm.loadavg","unit":"1-minute load average","window":"one reading at sample_at"},"monitor":null}],"other_fields":[{"field":"reserve_in_use","why":"cores and GB the captain'"'"'s reserve uses, a placement figure, not a reading of room"},{"field":"top","why":"the busiest projects, a breakdown, not a reading of room"},{"field":"unread","why":"the readings the record could not take, not a reading of room"}]}' \
    "$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --json 2>/dev/null | jq -c '.room.monitor')" \
    "the room object must state each difference from the monitor's record"
  printf '6\n' > "$home/config/lane-capacity"
  assert_equals null "$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --json 2>/dev/null | jq -c '.room')" \
    "a home without min-cpu-idle publishes no room object"
  assert_not_contains "$(run_capacity "$home" "$fakebin")" 'Room:' "a home without min-cpu-idle prints no Room line"
  pass "the room object and Room line carry the sample, limits, lanes, decision, reason and next check"
}

# watch_room_home <home> <fakebin>: run the home's real watcher on the case's
# probes, polling fast and publishing on every poll, so it keeps the room
# sample with no hand step.
watch_room_home() {
  touch "$1/config/quiet-empty-recovery"
  fm_test_track_watcher_state "$1/state"
  PATH="$2:$BASE_PATH" FM_HOME="$1" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_CPU_IDLE_SAMPLE_SECS=1 FM_LANE_CAPACITY_PUBLISH_INTERVAL=0 "$ROOT/bin/fm-watch.sh" >/dev/null 2>&1 &
}

stop_room_home() {  # <home> <fakebin>
  PATH="$2:$BASE_PATH" FM_HOME="$1" "$ROOT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
}

sample_field() { tr ' ' '\n' 2>/dev/null < "$1/state/.cpu-idle" | sed -n "s/^$2=//p"; }

# The real watchers of a root home and its local second mate keep the one
# sample current with no hand step, and a real spawn in the mate judges that
# shared sample, not the mate's own old 44.70% reading, while it holds the
# machine's lane admission lock.
# Quick-check gaps G1 and G6: the two watchers take one processor window at a
# time, never two on the same earlier sample, and each window reads memory and
# load once; the room's memory and load are that sample's, not a live probe's.
# Quick-check gap G2: the spawn's read of the shared sample file itself happens
# while the lane admission lock is held (the file says room at every other
# moment).
test_the_watchers_share_one_sample_and_admission_reads_it_under_the_lock() {
  local c="$TMP_ROOT/watched" root mate fakebin at1 i out rc=0 runs n
  if ! command -v tasks-axi >/dev/null 2>&1; then
    echo "skip: tasks-axi not found (watchers share one sample)"
    return 0
  fi
  mkdir -p "$c"
  fakebin=$(make_probes "$c/p" 1.00 60 8 20971520)
  # The processor window notes the sample it started on, and whether another
  # window was running at the same time.
  cat > "$fakebin/top" <<SH
#!/usr/bin/env bash
prior=\$(tr ' ' '\n' < "$c/root/state/.cpu-idle" 2>/dev/null | sed -n 's/^at=//p')
mine=0
if mkdir "$c/top.inflight" 2>/dev/null; then mine=1; else echo overlap >> "$c/top.overlap"; fi
echo "run \${prior:-none}" >> "$c/top.runs"
sleep 0.5
[ "\$mine" = 0 ] || rmdir "$c/top.inflight"
printf 'CPU usage: 1.0%% user, 1.0%% sys, 98.0%% idle\n'
printf 'CPU usage: 10.0%% user, 5.0%% sys, 10.0%% idle\n'
SH
  # Memory and load: the sampler (a --sample-cpu process) reads 45% and 2.00
  # and notes each read; every other caller reads the live 60% and 1.00.
  cat > "$fakebin/sysctl" <<SH
#!/usr/bin/env bash
case "\$(ps -o args= -p "\$PPID" 2>/dev/null)" in *--sample-cpu*) sampler=1 ;; *) sampler=0 ;; esac
case "\$2" in
  vm.loadavg) if [ "\$sampler" = 1 ]; then echo load >> "$c/sampler-reads"; echo "{ 2.00 1.00 1.00 }"; else echo "{ 1.00 1.00 1.00 }"; fi ;;
  kern.memorystatus_level) if [ "\$sampler" = 1 ]; then echo mem >> "$c/sampler-reads"; echo 45; else echo 60; fi ;;
  hw.logicalcpu) echo 8 ;;
esac
SH
  # A stand-in terminal and worktree pool: a launch is a new-window call.
  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$c/calls.log"
case "\${1:-}" in display-message) echo firstmate ;; esac
exit 0
SH
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fakebin/treehouse"
  chmod +x "$fakebin"/*
  fm_fake_exit0 "$fakebin" gh gh-axi no-mistakes codex
  : > "$c/calls.log"
  fm_git_init_commit "$c/project" >/dev/null
  fm_git_add_origin "$c/project" "$c/project.origin.git" >/dev/null
  for h in root mate; do
    mkdir -p "$c/$h/state" "$c/$h/config" "$c/$h/data" "$c/$h/projects"
    printf 'codex\n' > "$c/$h/config/crew-harness"
    printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$c/$h/data/backlog.md"
    fm_test_tasks_toml "$c/$h/.tasks.toml"
    room_config "$c/$h"
  done
  root="$c/root" mate="$c/mate"
  printf -- '- mate - a local mate (home: %s; scope: work; projects: project; added 2026-12-01)\n' "$mate" > "$root/data/secondmates.md"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$root" > "$mate/.fm-secondmate-parent"
  mkdir -p "$mate/data/m1"
  printf "# Task\n## Captain's intent\nBuild m1.\n\n## Firstmate spec\nStart it when there is room.\n\n# Definition of done\nDelivery contract: mode=no-mistakes\n" > "$mate/data/m1/brief.md"
  tasks-axi add m1 "item for m1" --kind ship --file "$mate/data/backlog.md" >/dev/null
  # The mate's own reading from before one sample per machine would admit.
  printf 'idle=44.70 secs=60 at=%s\n' "$(date +%s)" > "$mate/state/.cpu-idle"
  watch_room_home "$root" "$fakebin"
  watch_room_home "$mate" "$fakebin"
  i=0
  while [ "$i" -lt 300 ] && [ -z "$(sample_field "$root" mem_measure)" ]; do sleep 0.1; i=$((i + 1)); done
  at1=$(sample_field "$root" at)
  if [ -z "$(sample_field "$root" mem_measure)" ]; then
    stop_room_home "$root" "$fakebin"; stop_room_home "$mate" "$fakebin"
    fail "the watchers took no room sample in the root home"
  fi
  # Each watcher publishes every 30 s and rolls the sample once it is a window
  # old; let the two of them take at least three windows.
  i=0
  while [ "$i" -lt 1200 ] && [ "$(grep -c run "$c/top.runs" 2>/dev/null)" -lt 3 ]; do sleep 0.1; i=$((i + 1)); done
  assert_not_equals "$at1" "$(sample_field "$root" at)" "the watchers must keep the one sample current"
  assert_equals 10.0 "$(sample_field "$root" idle)" "the root home must hold the one sample"
  assert_contains "$(cat "$mate/state/.cpu-idle")" 'idle=44.70 secs=60' "the mate's own old reading must be left alone"
  # The published room holds the sample's memory and load, not the live probe's.
  assert_equals '[45,2,1]' "$(jq -c '[.room.mem_free_pct, .room.load1, .pressure.load1]' "$root/state/lane-capacity.json" 2>/dev/null)" \
    "the room's memory and load come from the sample, while the live probe reads 60% and 1.00"
  stop_room_home "$root" "$fakebin"
  stop_room_home "$mate" "$fakebin"
  i=0
  while [ "$i" -lt 100 ] && [ -d "$root/state/.cpu-idle-sampler.lock" ]; do sleep 0.1; i=$((i + 1)); done
  runs=$(grep -c run "$c/top.runs")
  [ "$runs" -ge 3 ] || fail "the watchers took only $runs processor windows"
  assert_absent "$c/top.overlap" "two watchers never run two processor windows at once"
  assert_equals "$runs" "$(sort -u "$c/top.runs" | grep -c run)" "no two windows start on the same earlier sample: $(tr '\n' ' ' < "$c/top.runs")"
  assert_equals "$runs" "$(grep -c mem "$c/sampler-reads")" "each window reads memory once"
  assert_equals "$runs" "$(grep -c load "$c/sampler-reads")" "each window reads load once"
  assert_absent "$mate/state/.cpu-idle-sampler.lock" "the mate runs no sampler of its own"
  assert_equals "$root/state/.cpu-idle" "$(grep -rl 'mem_free=' "$root/state" "$mate/state" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')" \
    "only the one sample file holds a memory reading"
  # The shared sample, rewritten every 10 ms: busy (10.0% idle) while the lane
  # admission lock is held, roomy (99.0%) while it is not. A spawn that read
  # the file outside the lock would see room and start; one that reads it
  # under the lock defers on 10.0%.
  rm -f "$c/flip.stop"
  (
    while [ ! -e "$c/flip.stop" ]; do
      if [ -d "$root/state/.lane-admission.lock" ]; then v=10.0; else v=99.0; fi
      printf 'idle=%s secs=60 at=%s mem_free=45 mem_measure=memorystatus load1=2.00 cores=8 v=2\n' "$v" "$(date +%s)" \
        > "$root/state/.cpu-idle.flip" && mv -f "$root/state/.cpu-idle.flip" "$root/state/.cpu-idle"
      sleep 0.01
    done
  ) &
  n=$!
  i=0
  while [ "$i" -lt 300 ] && ! grep -q 'idle=99.0' "$root/state/.cpu-idle" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
  grep -q 'idle=99.0' "$root/state/.cpu-idle" 2>/dev/null || { : > "$c/flip.stop"; fail "the rewriting loop wrote no sample in 30 s"; }
  out=$(PATH="$fakebin:$PATH" FM_HOME="$mate" "$ROOT/bin/fm-capacity.sh" --json 2>/dev/null | jq -c '[.room.decision, .room.cpu_idle_pct]')
  assert_equals '["room",99]' "$out" "outside the lock the shared sample says room"
  out=$(PATH="$fakebin:$PATH" FM_HOME="$mate" FM_ROOT_OVERRIDE='' FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' \
    FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_BACKEND=tmux \
    "$ROOT/bin/fm-spawn.sh" m1 "$c/project" --mode no-mistakes --yolo off 2>&1) || rc=$?
  : > "$c/flip.stop"
  wait "$n" 2>/dev/null
  expect_code 75 "$rc" "the mate's spawn on the shared busy sample: $out"
  assert_contains "$out" "cpu-idle: 10.0% of processors idle" "the deferral must name the root's reading, not the mate's 44.70"
  assert_contains "$out" "cpu-idle: 10.0% of processors idle" "the spawn read the shared sample file while it held the lane admission lock"
  assert_equals 0 "$(grep -c '^new-window' "$c/calls.log")" "nothing launched"
  pass "the real watchers keep one sample per machine, and a mate's spawn judges it under the lane admission lock"
}

test_no_target_prints_counts_only
test_no_target_never_prints_constrained_line
test_target_yields_open_lanes_and_full
test_host_constraints_close_lanes
test_unavailable_probes_degrade
test_invalid_target_is_reported
test_config_keys_parse_and_refuse_guessing
test_fresh_beat_replaces_probes
test_late_stale_missing_and_malformed_beats
test_several_pressure_files
test_beat_with_missing_fields
test_cap_only_memory_rule_unchanged
test_limits_and_admit
test_cpu_idle_start_limit
test_room_sample_is_shared_by_local_homes
test_room_limits_either_side
test_room_sample_needs_a_finished_window
test_fixed_cap_document_has_no_room
test_room_unknown_readings
test_room_keeps_every_other_check
test_room_reads_no_monitor
test_room_monitor_record_matches_no_reading
test_room_document_and_report
test_the_watchers_share_one_sample_and_admission_reads_it_under_the_lock
test_fixed_cap_scenarios
test_publish_document
test_captain_and_quota
test_watcher_publishes_only_when_opted_in
test_real_host_smoke

echo '# all fm-capacity tests passed'
