#!/usr/bin/env bash
# Behavior tests for the dialog mirror's Bridge sink (bin/fm-bridge-chat.py,
# bin/fm-host-mirror.sh "BRIDGE SINK"): a home's conversation on its lead chat
# on the Bridge, and replies to notes from the Bridge going back where they
# came from.
#
# Every hook runs through the tracked Claude registrations, as a child of a fake
# harness (a bash symlink named "claude") whose pid is the home's session lock,
# from a git checkout that passes the primary-scope check. The hook inputs are
# recorded Claude Code 2.1.332 payloads (tests/fixtures/bridge-chat/), with
# only their text and prompt id replaced; a note from the Bridge is the recorded
# shape of a Workshop-session delivery. Posts go to a stand-in Bridge
# (tests/fixtures/fm-bridge-standin.py) on 127.0.0.1, never to the live one.
# shellcheck disable=SC2016 # single-quoted scripts expand inside their own shells
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { printf 'skip: jq absent\n'; exit 0; }
command -v python3 >/dev/null 2>&1 || { printf 'skip: python3 absent\n'; exit 0; }

SINK="$ROOT/bin/fm-bridge-chat.py"
INBOX_BIN="$ROOT/bin/fm-inbox.sh"
OPINPUT="$ROOT/bin/fm-operational-input.sh"
FIXTURES="$ROOT/tests/fixtures/bridge-chat"
STANDIN="$ROOT/tests/fixtures/fm-bridge-standin.py"

TMP_ROOT=$(fm_test_tmproot fm-bridge-chat)
FAKEBIN=$(fm_fakebin "$TMP_ROOT/fakebin")
ln -s /bin/bash "$FAKEBIN/claude"
FAKE_CLAUDE="$FAKEBIN/claude"
trap fm_test_cleanup EXIT
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE CLAUDE_PROJECT_DIR CURSOR_PROJECT_DIR FM_TASK_INBOX
# Tests drive the sender themselves with `send --once`; one test lets the hook start it.
export FM_BRIDGE_CHAT_NO_SPAWN=1

PRIMARY_ROOT="$TMP_ROOT/primary"
mkdir -p "$PRIMARY_ROOT"
git init -q "$PRIMARY_ROOT"
: > "$PRIMARY_ROOT/AGENTS.md"
ln -s "$ROOT/bin" "$PRIMARY_ROOT/bin"

PROMPT_CMD=$(jq -r '.hooks.UserPromptSubmit[].hooks[] | select(.command | contains("fm-host-mirror.sh")) | .command' "$ROOT/.claude/settings.json")
STOP_CMD=$(jq -r '.hooks.Stop[].hooks[] | select(.command | contains("fm-host-mirror.sh")) | .command' "$ROOT/.claude/settings.json")

# A stand-in Bridge with the leads main and ui, and any boards a test seeds.
start_bridge() {  # <name> [<seed boards JSON>] -> prints the state file
  local dir="$TMP_ROOT/bridge-$1" i
  mkdir -p "$dir"
  jq -n --argjson boards "${2:-{\}}" '{boards: $boards, leads: ["main", "ui"], next_id: 5000}' > "$dir/state.json"
  python3 "$STANDIN" "$dir/state.json" "$dir/port" >/dev/null 2>&1 &
  i=0
  while [ ! -s "$dir/port" ]; do
    i=$((i + 1))
    [ "$i" -lt 100 ] || fail "the stand-in Bridge did not start"
    sleep 0.05
  done
  printf '%s\n' "$dir/state.json"
}

bridge_url() { printf 'http://127.0.0.1:%s' "$(cat "$(dirname "$1")/port")"; }

make_home() {  # <name> <bridge-state> [lead] [off]
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/config"
  [ "${4:-}" != off ] || : > "$home/config/supervision-host-off"
  printf 'url=%s\nlead=%s\n' "$(bridge_url "$2")" "${3:-main}" > "$home/config/bridge-chat"
  printf '%s\n' "$home"
}

# One recorded Claude hook payload, its text and prompt id replaced, through the
# tracked registration, as the lock-owning primary session of <home>.
hook() {  # <home> <prompt|stop> <text> [<prompt id>] [nolock]
  local home=$1 kind=$2 text=$3 id=${4:-p-$RANDOM} payload cmd
  if [ "$kind" = prompt ]; then
    payload=$(jq -c --arg t "$text" --arg id "$id" '.prompt = $t | .prompt_id = $id' "$FIXTURES/claude-2.1.332-UserPromptSubmit.json")
    cmd=$PROMPT_CMD
  else
    payload=$(jq -c --arg t "$text" --arg id "$id" '.last_assistant_message = $t | .prompt_id = $id' "$FIXTURES/claude-2.1.332-Stop.json")
    cmd=$STOP_CMD
  fi
  PAYLOAD="$payload" CMD="$cmd" NOLOCK="${5:-}" FM_HOME="$home" PRIMARY_ROOT="$PRIMARY_ROOT" "$FAKE_CLAUDE" -c '
    [ -n "$NOLOCK" ] || printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    printf "%s" "$PAYLOAD" | env CLAUDE_PROJECT_DIR="$PRIMARY_ROOT" bash -c "cd \"$PRIMARY_ROOT\" && $CMD"' \
    || fail "a tracked mirror hook failed"
}

send_once() {  # <home>
  FM_HOME="$1" python3 "$SINK" send --once
}

inbox() {  # <home> <args...>
  local home=$1
  shift
  FM_HOME="$home" "$INBOX_BIN" "$@"
}

# What a board on the stand-in holds: "<author>|<reply_to>|<body>" per message.
board() {  # <bridge-state> <slug>
  jq -r --arg s "$2" '(.boards[$s].messages // [])[] | "\(.author)|\(.reply_to // "-")|\(.body)"' "$1"
}

# A firstmate watcher wake, the prompt a notification starts a turn with.
wake_prompt() { printf '%s' "$1" | "$OPINPUT" encode watcher; }

# A note from the Bridge, as the board-deliver job saves it.
deliver_note() {  # <home> <message JSON> -> prints the note id
  printf '%s' "$2" | inbox "$1" note --request-id "bridge-$(printf '%s' "$2" | jq -r .id)" --json - | jq -r .id
}

josh_message() {  # <id> <body> [reply_to]
  jq -cn --argjson id "$1" --arg b "$2" --argjson r "${3:-null}" \
    '{id: $id, author: "josh", kind: "text", body: $b, reply_to: $r, created_at: "2026-11-29T03:22:32+00:00"}'
}

test_a_notification_reply_is_posted_and_its_prompt_is_not() {
  local bridge home
  bridge=$(start_bridge notification)
  home=$(make_home notification "$bridge")
  hook "$home" prompt "$(wake_prompt 'check: worker fix-login finished')"
  hook "$home" stop "Captain, the login fix is ready for review: https://example.test/pr/7"
  hook "$home" prompt '<task-notification>background job exited</task-notification>'
  hook "$home" stop "Captain, the merged PR is deployed."
  send_once "$home" || fail "the sender should post the queue"
  assert_equals "firstmate|-|Captain, the login fix is ready for review: https://example.test/pr/7
firstmate|-|Captain, the merged PR is deployed." "$(board "$bridge" lead-main)" \
    "a reply to a notification is posted to the chat, and the prompt that started it is not"
  pass "bridge chat: a reply to a notification is posted, the prompt that started it is not"
}

test_what_the_captain_types_is_posted_as_typed() {
  local bridge home
  bridge=$(start_bridge typed)
  home=$(make_home typed "$bridge")
  hook "$home" prompt "where are the builds?"
  hook "$home" stop "Two builds are done; one is still running."
  send_once "$home" || fail "the sender should post the queue"
  assert_equals "firstmate|-|(Josh, typed in the terminal)

where are the builds?
firstmate|-|Two builds are done; one is still running." "$(board "$bridge" lead-main)" \
    "the captain's typed prompt and the reply reach the chat, in order"
  pass "bridge chat: what the captain types in the terminal is posted, marked as typed there"
}

test_firstmate_doorbells_are_never_posted() {
  local bridge home record
  bridge=$(start_bridge doorbells)
  home=$(make_home doorbells "$bridge")
  record=$(printf 'do the thing' | FM_STATE_OVERRIDE="$home/state" "$OPINPUT" record launch-brief) \
    || fail "an operational doorbell record should be written"
  hook "$home" prompt "$record"
  mkdir -p "$TMP_ROOT/parent/state/doorbells.inbox"
  FM_TASK_INBOX="$TMP_ROOT/parent/state/doorbells.inbox" \
    hook "$home" prompt ": Firstmate instruction waiting: list \"\$FM_TASK_INBOX\"/*.msg in your 'doorbells.inbox' steering inbox, read and act on each in numeric order, then mv each into its handled/."
  hook "$home" stop "Done: the steer is handled."
  send_once "$home" || fail "the sender should post the queue"
  assert_equals "firstmate|-|Done: the steer is handled." "$(board "$bridge" lead-main)" \
    "firstmate's own doorbell lines are machinery, never the captain's words"
  assert_equals "" "$(jq -r 'select(.tag == "captain") | .text' "$home/state/.host-mirror.jsonl")" \
    "the mirror itself records no doorbell as the captain's words"
  pass "bridge chat: firstmate's operational and steering doorbells are never posted"
}

test_a_bridge_message_is_not_posted_again() {
  local bridge home msg note
  msg=$(josh_message 4001 "Is the deploy done?")
  bridge=$(start_bridge again "{\"lead-main\": {\"kind\": \"lead\", \"speaker\": \"main\", \"messages\": [$msg]}}")
  home=$(make_home again "$bridge")
  note=$(deliver_note "$home" "$(printf '%s' "$msg" | jq -c '. + {slug: "lead-main"} | del(.author, .created_at)')")
  hook "$home" prompt "$(wake_prompt "check: inbox note $note from the Bridge")"
  inbox "$home" drain --ack "$note" >/dev/null
  hook "$home" stop "Yes, the deploy finished at 9:40."
  send_once "$home" || fail "the sender should post the queue"
  assert_equals "josh|-|Is the deploy done?
firstmate|4001|Yes, the deploy finished at 9:40." "$(board "$bridge" lead-main)" \
    "the captain's Bridge message stays as the Bridge holds it, and the reply is posted once, as a reply to it"
  pass "bridge chat: a Bridge message is not posted again, and the reply answers it on the chat once"
}

test_a_reply_already_sent_with_board_note_is_not_posted() {
  local bridge home url msg note
  msg=$(josh_message 4101 "Rename the map legend." 4100)
  bridge=$(start_bridge noted "{\"lead-main\": {\"kind\": \"lead\", \"speaker\": \"main\", \"messages\": []},
    \"workshop-x\": {\"kind\": \"workshop\", \"speaker\": \"main\", \"messages\": [$(josh_message 4100 "first"), $msg]}}")
  home=$(make_home noted "$bridge")
  url=$(bridge_url "$bridge")
  # On the chat: the turn notes there itself, as `board.py note lead-main "..."` does.
  hook "$home" prompt "how far along is the legend?"
  send_once "$home" || fail "the sender should post the prompt"
  curl -fsS -X POST -H 'Content-Type: application/json' -d '{"body": "Halfway: the legend is renamed."}' \
    "$url/api/boards/lead-main/notes" >/dev/null || fail "the stand-in should take a note"
  hook "$home" stop "Captain, I answered on the Bridge."
  # On a board: the turn answers the captain's message there, as `board.py note workshop-x "..." --to 4101` does.
  note=$(deliver_note "$home" "$(printf '%s' "$msg" | jq -c '. + {slug: "workshop-x"} | del(.author, .created_at)')")
  hook "$home" prompt "$(wake_prompt "check: inbox note $note from the Bridge")"
  curl -fsS -X POST -H 'Content-Type: application/json' -d '{"body": "Renamed.", "reply_to": 4101}' \
    "$url/api/boards/workshop-x/notes" >/dev/null || fail "the stand-in should take a reply"
  inbox "$home" drain --ack "$note" >/dev/null
  hook "$home" stop "Renamed the legend and told Josh."
  send_once "$home" || fail "the sender should post the queue"
  assert_equals "firstmate|-|(Josh, typed in the terminal)

how far along is the legend?
firstmate|-|Halfway: the legend is renamed.
firstmate|-|Renamed the legend and told Josh." "$(board "$bridge" lead-main)" \
    "a turn that noted on the chat itself gets no second copy there; a later turn's reply still does"
  assert_equals "josh|-|first
josh|4100|Rename the map legend.
firstmate|4101|Renamed." "$(board "$bridge" workshop-x)" \
    "a captain's message the turn already answered on its board gets no second reply"
  pass "bridge chat: a reply the mate already sent with board.py note is not posted again"
}

test_a_turn_reply_goes_back_to_the_workshop_note() {
  local bridge home body note
  body=$(cat "$FIXTURES/workshop-note.json")
  bridge=$(start_bridge back "{\"$(jq -r .slug <<<"$body")\": {\"kind\": \"workshop\", \"speaker\": \"ui\", \"messages\": [$(josh_message 1384 "$(jq -r .body <<<"$body")")]}}")
  home=$(make_home back "$bridge" ui)
  note=$(deliver_note "$home" "$body")
  hook "$home" prompt "$(wake_prompt "check: inbox note $note from the Bridge")"
  inbox "$home" drain --ack "$note" >/dev/null
  hook "$home" stop "The map colors on the prices page are fixed in the live preview."
  send_once "$home" || fail "the sender should post the queue"
  assert_equals "firstmate|-|The map colors on the prices page are fixed in the live preview." \
    "$(board "$bridge" lead-ui)" "the reply reaches the mate's own chat"
  assert_equals "josh|-|The map colors look off on the prices page. Can you fix them?
firstmate|1384|The map colors on the prices page are fixed in the live preview." \
    "$(board "$bridge" "$(jq -r .slug <<<"$body")")" "the reply goes back to the Workshop session, as a reply to Josh's note"
  pass "bridge chat: a turn's reply to a Workshop note also goes back to that session as a reply"
}

test_a_workshop_note_answered_by_an_inbox_reply_reaches_josh() {
  local bridge home body slug note out receipt
  body=$(cat "$FIXTURES/workshop-note.json")
  slug=$(jq -r .slug <<<"$body")
  bridge=$(start_bridge inboxreply "{\"$slug\": {\"kind\": \"workshop\", \"speaker\": \"ui\", \"messages\": [$(josh_message 1384 "$(jq -r .body <<<"$body")")]}}")
  home=$(make_home inboxreply "$bridge" ui)
  note=$(deliver_note "$home" "$body")
  hook "$home" prompt "$(wake_prompt "check: inbox note $note from the Bridge")"
  out=$(inbox "$home" reply "$note" "Fixed: the prices map uses the new palette now." 2>&1) \
    || fail "the inbox reply should be recorded: $out"
  assert_contains "$out" "queued for the Bridge" "the reply says it is queued, not sent"
  receipt=$(inbox "$home" receipts --all-handled --all-pending | jq -r --arg id "$note" '.pending[] | select(.id == $id) | .reply.bridge')
  assert_equals "queued" "$receipt" "the reply counts as queued until the Bridge accepts it"
  inbox "$home" drain --ack "$note" >/dev/null
  hook "$home" stop "Answered Josh's Workshop note about the map colors."
  send_once "$home" || fail "the sender should post the queue"
  assert_equals "josh|-|The map colors look off on the prices page. Can you fix them?
firstmate|1384|Fixed: the prices map uses the new palette now." "$(board "$bridge" "$slug")" \
    "the inbox reply reaches Josh as a reply to his note, and the turn's reply is not posted there a second time"
  assert_equals "firstmate|-|Answered Josh's Workshop note about the map colors." "$(board "$bridge" lead-ui)" \
    "the turn's own reply still reaches the mate's chat"
  receipt=$(inbox "$home" receipts --all-handled | jq -r --arg id "$note" '.handled[] | select(.id == $id) | .reply.bridge')
  assert_equals "sent $(jq -r --arg s "$slug" '.boards[$s].messages[-1].id' "$bridge")" "$receipt" \
    "the reply counts as sent once the Bridge accepted it, naming the message"
  pass "bridge chat: a Workshop note answered by fm-inbox.sh reply reaches Josh and counts as sent once accepted"
}

test_an_inbox_reply_without_a_bridge_address_says_so() {
  local home note out
  home="$TMP_ROOT/no-address"
  mkdir -p "$home/state" "$home/config"
  note=$(deliver_note "$home" "$(cat "$FIXTURES/workshop-note.json")")
  out=$(inbox "$home" reply "$note" "Fixed." 2>&1) || fail "the inbox reply should be recorded: $out"
  assert_contains "$out" "not sent to the Bridge: this home names no Bridge address" \
    "a reply that cannot reach the Bridge says so plainly"
  assert_contains "$(inbox "$home" receipts | jq -r '.pending[0].reply.bridge')" "unsent" \
    "receipts report the reply as unsent"
  [ ! -e "$home/state/bridge-chat" ] || fail "a home without config/bridge-chat queues nothing"
  pass "bridge chat: an inbox reply to a Bridge note in a home with no Bridge address is reported unsent"
}

test_a_failed_post_stays_queued_and_is_retried() {
  local bridge home note
  bridge=$(start_bridge down "{\"workshop-y\": {\"kind\": \"workshop\", \"speaker\": \"main\", \"messages\": [$(josh_message 4200 "status?")]}}")
  home=$(make_home down "$bridge")
  printf 'down\n' > "$bridge.mode"
  note=$(deliver_note "$home" '{"id": 4200, "slug": "workshop-y", "kind": "text", "body": "status?", "reply_to": null}')
  inbox "$home" reply "$note" "All green." >/dev/null
  hook "$home" prompt "deploy it"
  hook "$home" stop "Deploying now."
  if send_once "$home"; then fail "a sender facing a Bridge that is down should report it"; fi
  assert_equals 3 "$(find "$home/state/bridge-chat/queue" -name '*.json' | wc -l | tr -d ' ')" \
    "every record stays queued while the Bridge is down"
  assert_contains "$(cat "$home/state/bridge-chat/last-error")" "503" "the last error names what the Bridge said"
  assert_equals queued "$(cat "$home/state/inbox/.replies/.bridge/$note")" "the reply is not counted as sent"
  rm -f "$bridge.mode"
  send_once "$home" || fail "the sender should post the queue once the Bridge is back"
  assert_equals "josh|-|status?
firstmate|4200|All green." "$(board "$bridge" workshop-y)" "the queued reply is posted on retry"
  assert_equals "firstmate|-|(Josh, typed in the terminal)

deploy it
firstmate|-|Deploying now." "$(board "$bridge" lead-main)" "the queued dialog is posted on retry, in order"
  assert_contains "$(cat "$home/state/inbox/.replies/.bridge/$note")" "sent " "the reply counts as sent after the retry"
  [ ! -e "$home/state/bridge-chat/last-error" ] || fail "a drained queue clears the last error"
  pass "bridge chat: a post that fails stays queued and is retried in order"
}

test_a_post_whose_answer_was_lost_is_not_duplicated() {
  local bridge home
  bridge=$(start_bridge drop)
  home=$(make_home drop "$bridge")
  hook "$home" prompt "$(wake_prompt 'check: worker finished')"
  hook "$home" stop "The worker finished."
  printf 'drop\n' > "$bridge.mode"
  # Opening the chat succeeds; the note is stored but its answer never arrives.
  if send_once "$home"; then fail "a lost answer should leave the record queued"; fi
  send_once "$home" || fail "the sender should finish the record"
  assert_equals "firstmate|-|The worker finished." "$(board "$bridge" lead-main)" \
    "a note the Bridge stored before its answer was lost is not posted twice"
  pass "bridge chat: a post whose answer was lost is found on the board, not posted twice"
}

test_a_refused_post_is_parked_not_retried_forever() {
  local bridge home
  bridge=$(start_bridge refuse "{\"lead-main\": {\"kind\": \"lead\", \"speaker\": \"main\", \"messages\": []}}")
  home=$(make_home refuse "$bridge")
  printf 'refuse\n' > "$bridge.mode"
  hook "$home" stop "first"
  send_once "$home" || fail "a refused record must not hold the sender as if it may clear"
  rm -f "$bridge.mode"
  hook "$home" stop "second"
  send_once "$home" || fail "the sender should post the next record"
  assert_equals 1 "$(find "$home/state/bridge-chat/failed" -name '*.json' | wc -l | tr -d ' ')" \
    "a refused record is parked"
  assert_contains "$(FM_HOME="$home" python3 "$SINK" status)" "failed 1" "status reports the parked record"
  assert_equals "firstmate|-|second" "$(board "$bridge" lead-main)" "the next record is still posted"
  pass "bridge chat: a post the Bridge refuses is parked in failed/ and the queue moves on"
}

test_a_home_whose_mirror_does_not_write_says_so_on_its_chat() {
  local bridge off unowned held
  bridge=$(start_bridge silent)
  off=$(make_home silent-off "$bridge" main off)
  hook "$off" prompt "hello"
  hook "$off" stop "hi"
  send_once "$off" || fail "the sender should post the notice"
  assert_contains "$(board "$bridge" lead-main)" "runs without the supervision host" \
    "a home without the supervision host says so on its chat"
  assert_equals 1 "$(board "$bridge" lead-main | grep -c 'supervision host')" "the notice is said once, not every turn"
  assert_equals 0 "$(board "$bridge" lead-main | grep -c 'hello')" "nothing the unmirrored session said is posted"

  unowned=$(make_home silent-unowned "$bridge" ui)
  hook "$unowned" prompt "hello" "" nolock
  send_once "$unowned" || fail "the sender should post the notice"
  assert_contains "$(board "$bridge" lead-ui)" "does not hold ui's session lock" \
    "a home whose session holds no lock says so on its chat"
  hook "$unowned" prompt "back again"
  hook "$unowned" stop "writing now"
  send_once "$unowned" || fail "the sender should post the queue"
  assert_contains "$(board "$bridge" lead-ui)" "ui's conversation is reaching this chat again" \
    "the chat is told when the mirror writes again"
  assert_contains "$(board "$bridge" lead-ui)" "writing now" "and the dialog follows"

  held=$(make_home silent-held "$bridge" ui)
  "$FAKE_CLAUDE" -c 'sleep 30; :' &
  printf '%s\n' "$!" > "$held/state/.lock"
  hook "$held" prompt "read-only session" "" nolock
  kill "$(cat "$held/state/.lock")" 2>/dev/null
  [ ! -d "$held/state/bridge-chat/queue" ] || [ -z "$(ls "$held/state/bridge-chat/queue")" ] \
    || fail "a read-only second session must not tell the chat anything: the lock owner writes"
  pass "bridge chat: a home whose mirror does not write says so plainly on its chat"
}

test_a_long_reply_is_posted_uncapped_in_parts() {
  local bridge home text posted
  bridge=$(start_bridge long)
  home=$(make_home long "$bridge")
  text=$(python3 -c 'print("".join("line %05d of the long report\n" % i for i in range(1000)), end="")')
  hook "$home" stop "$text"
  assert_contains "$(jq -r .text "$home/state/.host-mirror.jsonl")" "mirror truncated" "the mirror's own copy stays capped"
  send_once "$home" || fail "the sender should post the queue"
  posted=$(jq -r '[.boards["lead-main"].messages[].body | sub("^\\([0-9]+/[0-9]+\\)\n"; "")] | join("")' "$bridge")
  assert_equals "$text" "$posted" "the chat gets the whole reply"
  assert_equals 2 "$(jq '.boards["lead-main"].messages | length' "$bridge")" "a reply past one note's limit is split into parts"
  pass "bridge chat: a reply longer than one note is posted whole, in numbered parts"
}

test_a_hook_never_waits_on_the_bridge() {
  local bridge home started took i
  bridge=$(start_bridge hang)
  home=$(make_home hang "$bridge")
  printf 'hang\n' > "$bridge.mode"
  started=$(date +%s)
  FM_BRIDGE_CHAT_NO_SPAWN=0 hook "$home" prompt "$(wake_prompt 'check: worker finished')"
  FM_BRIDGE_CHAT_NO_SPAWN=0 hook "$home" stop "The worker finished."
  took=$(( $(date +%s) - started ))
  [ "$took" -lt 10 ] || fail "the hooks took ${took}s against a Bridge that hangs"
  rm -f "$bridge.mode"
  i=0
  until [ "$(board "$bridge" lead-main)" = "firstmate|-|The worker finished." ]; do
    i=$((i + 1))
    [ "$i" -lt 400 ] || fail "the detached sender never posted the reply"
    sleep 0.25
  done
  pass "bridge chat: a hook only queues; its detached sender posts once the Bridge answers"
}

test_a_home_without_a_chat_is_untouched() {
  local home
  home="$TMP_ROOT/unconfigured"
  mkdir -p "$home/state" "$home/config"
  hook "$home" prompt "hello"
  hook "$home" stop "hi"
  [ ! -e "$home/state/bridge-chat" ] || fail "a home without config/bridge-chat must not queue anything"
  assert_equals 2 "$(wc -l < "$home/state/.host-mirror.jsonl" | tr -d ' ')" "the mirror itself writes as before"
  pass "bridge chat: a home without config/bridge-chat keeps the mirror exactly as before"
}

# --- keyed notices (`notice --key`, the Claude limits gate's messages) -------

notice() {  # <home> <key> <text> -> prints what the sink said
  printf '%s' "$3" | FM_HOME="$1" python3 "$SINK" notice --key "$2"
}

queued_count() { find "$1/state/bridge-chat/queue" -name '*.json' 2>/dev/null | wc -l | tr -d ' '; }

test_a_keyed_notice_is_queued_once_and_never_posted_again() {
  local bridge home
  bridge=$(start_bridge keyed)
  home=$(make_home keyed "$bridge")
  assert_equals queued "$(notice "$home" limits:main:1:open "main's builds are waiting.")" "a new key is queued"
  assert_equals queued "$(notice "$home" limits:main:1:open "main's builds are waiting.")" "the same key again is still queued"
  assert_equals 1 "$(queued_count "$home")" "the same key is never queued twice"
  send_once "$home" || fail "the sender should post the notice"
  assert_equals sent "$(notice "$home" limits:main:1:open "main's builds are waiting.")" "a delivered key reads sent"
  assert_equals 0 "$(queued_count "$home")" "a delivered key is not queued again"
  send_once "$home" || fail "an empty queue sends nothing"
  assert_equals "firstmate|-|main's builds are waiting." "$(board "$bridge" lead-main)" "the notice is posted once, to the home's chat"
  assert_equals queued "$(notice "$home" limits:main:1:close "main's Claude limits are back.")" "another key is its own notice"
  send_once "$home" || fail "the sender should post the second notice"
  assert_equals 2 "$(board "$bridge" lead-main | wc -l | tr -d ' ')" "each key is posted once"
  if out=$(notice "$home" 'bad key' x 2>&1); then fail "a key outside the allowed characters must be refused: $out"; fi
  pass "bridge chat: a keyed notice is queued once, posted once, and reads sent after"
}

FAULT="$ROOT/tests/fixtures/fm-bridge-chat-fault.py"

# fault_send <home> <fault>: one `send --once` run that meets <fault>.
fault_send() { FM_HOME="$1" python3 "$FAULT" "$2" send --once; }

# left_record <home>: the one record the dead sender left in the queue.
left_record() { cat "$(find "$1/state/bridge-chat/queue" -name '*.json')"; }

# age_posts <bridge-state> <text>: the Bridge still holds the post, but it no
# longer reads as one made since the attempt, so the sender cannot find it.
age_posts() {
  jq --arg t "$2" '(.boards["lead-main"].messages[] | select(.body == $t) | .created_at) = "2020-01-01T00:00:00+00:00"' \
    "$1" > "$1.aged" && mv "$1.aged" "$1"
}

test_a_keyed_notice_survives_a_lost_answer() {
  local bridge home
  bridge=$(start_bridge keyed-lost)
  home=$(make_home keyed-lost "$bridge")
  # The Bridge stores the note but its answer never arrives.
  notice "$home" limits:main:1:open "lost answer" >/dev/null
  printf 'drop\n' > "$bridge.mode"
  if send_once "$home"; then fail "a lost answer should leave the record queued"; fi
  assert_equals queued "$(notice "$home" limits:main:1:open "lost answer")" "the record whose answer was lost is still queued, not queued again"
  assert_equals 1 "$(queued_count "$home")" "one record for the key"
  send_once "$home" || fail "the sender should finish the record"
  assert_equals sent "$(notice "$home" limits:main:1:open "lost answer")" "the key reads sent after the repair"
  assert_equals 1 "$(board "$bridge" lead-main | grep -c 'lost answer')" "the note the Bridge stored is not posted twice"
  # A lost answer whose stored note the sender cannot find: one repeat, no more.
  notice "$home" limits:main:2:open "lost and not found" >/dev/null
  printf 'drop\n' > "$bridge.mode"
  if send_once "$home"; then fail "a lost answer should leave the record queued"; fi
  age_posts "$bridge" "lost and not found"
  send_once "$home" || fail "the sender should deliver the record"
  send_once "$home" || fail "an empty queue sends nothing"
  assert_equals 2 "$(board "$bridge" lead-main | grep -c 'lost and not found')" "a stored note the sender cannot find is posted once more"
  assert_equals sent "$(notice "$home" limits:main:2:open "lost and not found")" "and its key reads sent"
  pass "bridge chat: a keyed notice whose Bridge answer was lost is posted once when found, and at most twice when not"
}

test_a_keyed_notice_whose_sender_died_is_posted_at_most_twice() {
  local bridge home rc record
  bridge=$(start_bridge keyed-died)
  home=$(make_home keyed-died "$bridge")

  # Dead after the Bridge accepted the post, before the answer was stored.
  notice "$home" limits:main:1:open "died after the post" >/dev/null
  rc=0; fault_send "$home" die-after-post || rc=$?
  assert_equals 9 "$rc" "the sender died at the fault"
  record=$(left_record "$home")
  assert_equals "number|null|null" "$(jq -r '.targets[0] | "\(.tried | type)|\(.posted // null)|\(.done // null)"' <<< "$record")" \
    "the dead sender left its record queued, naming the attempt, with no progress stored"
  assert_absent "$home/state/bridge-chat/sent-keys" "the dead sender recorded no key"
  assert_absent "$home/state/bridge-chat/sent" "the dead sender recorded no message id"
  assert_equals queued "$(notice "$home" limits:main:1:open "died after the post")" "the left record is not queued again"
  send_once "$home" || fail "the next sender should finish the left record"
  assert_equals 1 "$(board "$bridge" lead-main | grep -c 'died after the post')" "a post found on the board is not posted again"
  assert_equals sent "$(notice "$home" limits:main:1:open "died after the post")" "and its key reads sent"

  # The same death, but the accepted post cannot be found: posted once more.
  notice "$home" limits:main:2:open "posted but not found" >/dev/null
  rc=0; fault_send "$home" die-after-post || rc=$?
  assert_equals 9 "$rc" "the sender died at the fault"
  age_posts "$bridge" "posted but not found"
  send_once "$home" || fail "the next sender should deliver the left record"
  assert_equals 2 "$(board "$bridge" lead-main | grep -c 'posted but not found')" \
    "a post the sender cannot find is posted again, once"
  send_once "$home" || fail "an empty queue sends nothing"
  assert_equals sent "$(notice "$home" limits:main:2:open "posted but not found")" "and reads sent"
  assert_equals 2 "$(board "$bridge" lead-main | grep -c 'posted but not found')" "never a third time"

  # Dead after the message id was recorded, before the key and the queue moved.
  notice "$home" limits:main:3:open "died before the queue moved" >/dev/null
  rc=0; fault_send "$home" die-before-dequeue || rc=$?
  assert_equals 9 "$rc" "the sender died at the fault"
  record=$(left_record "$home")
  assert_equals "posted|1" "$(jq -r '.targets[0] | "\(.done)|\(.posted)"' <<< "$record")" \
    "the dead sender left its record queued and marked posted"
  grep -qx "$(jq -r '.targets[0].message' <<< "$record")" "$home/state/bridge-chat/sent" ||
    fail "the dead sender had recorded the message id"
  ! grep -qx limits:main:3:open "$home/state/bridge-chat/sent-keys" || fail "the dead sender had not recorded the key"
  assert_equals queued "$(notice "$home" limits:main:3:open "died before the queue moved")" "the left record is not queued again"
  send_once "$home" || fail "the next sender should finish the left record"
  assert_equals 0 "$(queued_count "$home")" "the left record is finished"
  assert_equals sent "$(notice "$home" limits:main:3:open "died before the queue moved")" "and its key reads sent"
  assert_equals 1 "$(board "$bridge" lead-main | grep -c 'died before the queue moved')" "a record already posted is not posted again"
  pass "bridge chat: a sender that dies after the post or before the queue moves leaves its record queued; the next posts it at most once more"
}

test_concurrent_notices_queue_one_record_and_an_old_key_stays_sent() {
  local bridge home i
  bridge=$(start_bridge keyed-many)
  home=$(make_home keyed-many "$bridge")
  for i in $(seq 1 12); do
    notice "$home" limits:main:1:open "at once" > "$home/said.$i" &
  done
  wait
  assert_equals 1 "$(queued_count "$home")" "twelve submissions at once queue one record"
  assert_equals queued "$(cat "$home"/said.* | sort -u)" "every submission reads queued"
  send_once "$home" || fail "the sender should post the notice"
  # Six hundred later notices are delivered after it.
  for i in $(seq 1 600); do printf 'limits:main:%s:open\n' "$((i + 1))"; done >> "$home/state/bridge-chat/sent-keys"
  notice "$home" limits:main:602:open "the newest" >/dev/null
  send_once "$home" || fail "the sender should post the newest notice"
  assert_equals sent "$(notice "$home" limits:main:1:open "at once")" "the oldest delivered key still reads sent"
  assert_equals 0 "$(queued_count "$home")" "and is never queued again"
  assert_equals 1 "$(board "$bridge" lead-main | grep -c 'at once')" "it was posted once"
  pass "bridge chat: concurrent submissions of one key queue one record, and a long-delivered key never queues again"
}

# The sender's own give-up, at its default, on a virtual clock: it retries a
# Bridge that answers 503 until half an hour of failure has passed, then exits
# with the record still queued.
test_a_sender_gives_up_after_half_an_hour_by_default() {
  local bridge home rc virtual
  bridge=$(start_bridge keyed-give-up)
  home=$(make_home keyed-give-up "$bridge")
  printf 'down\n' > "$bridge.mode"
  notice "$home" limits:main:1:open "still down" >/dev/null
  rc=0
  virtual=$(env -u FM_BRIDGE_CHAT_GIVE_UP_SECONDS -u FM_BRIDGE_CHAT_BACKOFF_SECONDS FM_HOME="$home" \
    python3 "$FAULT" clock send 2>&1 >/dev/null) || rc=$?
  assert_equals 1 "$rc" "the sender gives up"
  virtual=${virtual#virtual }
  [ "$virtual" -gt 1800 ] && [ "$virtual" -le 2100 ] ||
    fail "the sender gave up after $virtual virtual seconds, not at the first failure past 1800"
  # One request per attempt: the post, then a look for it on the board before each retry.
  [ "$(wc -l < "$bridge.log")" -ge 10 ] ||
    fail "the sender did not keep retrying: $(cat "$bridge.log")"
  assert_equals 1 "$(queued_count "$home")" "the record is left queued for the next sender"
  pass "bridge chat: a sender retries a down Bridge and gives up at the first failure past its default 30 minutes"
}

test_a_refused_keyed_notice_is_reported_and_not_queued_again() {
  local bridge home out
  bridge=$(start_bridge keyed-refused "{\"lead-main\": {\"kind\": \"lead\", \"speaker\": \"main\", \"messages\": []}}")
  home=$(make_home keyed-refused "$bridge")
  printf 'refuse\n' > "$bridge.mode"
  notice "$home" limits:main:1:open "refused" >/dev/null
  send_once "$home" || fail "a refused record must not hold the sender"
  rm -f "$bridge.mode"
  out=$(notice "$home" limits:main:1:open "refused")
  assert_contains "$out" "refused " "a notice the Bridge refused for good reads refused"
  assert_equals 0 "$(queued_count "$home")" "a refused key is not queued again"
  pass "bridge chat: a keyed notice the Bridge refused is reported refused and never queued again"
}

test_a_keyed_notice_without_a_chat_is_unsent_and_writes_nothing() {
  local home out
  home="$TMP_ROOT/keyed-unconfigured"
  mkdir -p "$home/state" "$home/config"
  out=$(notice "$home" limits:x:1:open "nobody hears this")
  assert_contains "$out" "unsent this home names no Bridge chat" "a home with no config/bridge-chat reads unsent"
  [ ! -e "$home/state/bridge-chat" ] || fail "a home without config/bridge-chat must not queue anything"
  pass "bridge chat: a keyed notice in a home with no config/bridge-chat reads unsent and writes nothing"
}

fm_test_run \
  test_a_notification_reply_is_posted_and_its_prompt_is_not \
  test_what_the_captain_types_is_posted_as_typed \
  test_firstmate_doorbells_are_never_posted \
  test_a_bridge_message_is_not_posted_again \
  test_a_reply_already_sent_with_board_note_is_not_posted \
  test_a_turn_reply_goes_back_to_the_workshop_note \
  test_a_workshop_note_answered_by_an_inbox_reply_reaches_josh \
  test_an_inbox_reply_without_a_bridge_address_says_so \
  test_a_failed_post_stays_queued_and_is_retried \
  test_a_post_whose_answer_was_lost_is_not_duplicated \
  test_a_refused_post_is_parked_not_retried_forever \
  test_a_home_whose_mirror_does_not_write_says_so_on_its_chat \
  test_a_long_reply_is_posted_uncapped_in_parts \
  test_a_hook_never_waits_on_the_bridge \
  test_a_home_without_a_chat_is_untouched \
  test_a_keyed_notice_is_queued_once_and_never_posted_again \
  test_a_keyed_notice_survives_a_lost_answer \
  test_a_keyed_notice_whose_sender_died_is_posted_at_most_twice \
  test_concurrent_notices_queue_one_record_and_an_old_key_stays_sent \
  test_a_sender_gives_up_after_half_an_hour_by_default \
  test_a_refused_keyed_notice_is_reported_and_not_queued_again \
  test_a_keyed_notice_without_a_chat_is_unsent_and_writes_nothing
