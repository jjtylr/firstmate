#!/usr/bin/env python3
"""fm-bridge-chat.py - the dialog mirror's Bridge sink: a home's conversation on its lead chat.

The Bridge (the captain's boards app) gives each lead one chat, a board of kind `lead` at
the fixed address lead-<id>. A message the captain sends there already reaches the home
through its board-deliver job, as an inbox note. This sink carries the other side: every new
dialog-mirror entry (bin/fm-host-mirror.sh) is posted, uncapped, to the home's chat, and a
reply to a note from the Bridge also goes back to where that note came from.

Hooks never wait on the network. A hook only writes a record into this home's local queue and
starts a detached sender; the sender posts the queue in order, keeps a record whose post failed
for a reason that can clear (the Bridge unreachable, a 5xx, a 408 or 429) and retries it, and
parks a record the Bridge refused for good in failed/ with the reason in last-error. A sender
that has failed for half an hour without a break exits, leaving the queue as it is; the next
hook, acknowledgement or inbox reply starts another.

WHAT IS POSTED. The mirror decides what counts as dialog, so this sink adds no filter of its
own: firstmate's own prompts (watcher wakes, guard follow-ups, launch briefs, a harness's
<task-notification> rewake) never reach it. Each record is one of:
  - a captain entry: what the captain typed in the terminal, posted marked as typed there;
  - a main entry: the turn's final reply, posted to the chat unless the turn already put a
    note on the chat itself (`board.py note lead-<id> ...`): a note by this home's speaker
    created on the chat since the turn's prompt (a second early, for clock skew, but never
    before the previous turn's reply), other than a post this sender made, counts;
  - the same main entry, for each note from the Bridge the turn acknowledged
    (`fm-inbox.sh drain --ack`), posted to that note's board as a reply to the captain's
    message, unless the home already answered it there (a speaker's message on that board,
    newer than the captain's, replying to the same thread, not posted by this sender) or
    answered it with `fm-inbox.sh reply`; when that board is the chat itself the reply is
    posted once;
  - an inbox reply: `fm-inbox.sh reply <id>` on a note from the Bridge, posted to the note's
    board as a reply to the captain's message;
  - a notice: the plain sentence that this home's mirror stopped (or started again) writing,
    so a chat is never left silently empty;
  - a keyed notice: a sentence another script hands over with `notice --key <key>` (the Claude
    limits gate's open and close messages, bin/fm-claude-limits.sh), posted to the home's chat
    at least once and rarely twice (see KEYED NOTICES).
A message the captain sent on the Bridge is never posted again: it reaches the home as an
inbox note, which the mirror does not record as dialog.
A text longer than the Bridge takes in one note (20000 characters) is posted in numbered parts.

THE TURN. The prompt-submit hook records the turn's start (state/bridge-chat/turn.json) for
every prompt, mirrored or not, so a turn a notification started still has a start. An
acknowledged note from the Bridge is added to the current turn; the turn's next mirrored reply
takes those notes with it.

INBOX REPLIES. A reply to a note from the Bridge counts as sent only once the Bridge accepts it.
Its state is state/inbox/.replies/.bridge/<note id>, one line: `queued`, `sent <message id>`,
`refused <reason>`, or `unsent <reason>` when this home names no Bridge address; fm-inbox.sh
receipts reports it.

KEYED NOTICES. `notice --key <key>` takes the text on stdin and prints one word for the
notice's delivery: `sent` once the sender has posted it (the key is in state/bridge-chat/
sent-keys, kept whole), `queued` while it waits in the queue (the call also restarts the
sender, so calling again re-arms a sender that gave up), `refused <reason>` when the Bridge
refused it for good (it sits in failed/ and is never queued again), or `unsent <reason>` when
this home names no Bridge chat in config/bridge-chat (nothing is written). A key never queued
before is queued, then reported `queued`. The key is checked under a lock against sent-keys,
the queue and failed/, so the same key is never queued twice and never posted again once
delivered. The promise is at least once, rarely twice: the Bridge's notes endpoint takes no
replay key, so a sender that dies after the Bridge accepted a post but before it recorded the
answer may post it once more when the board cannot show the earlier post (`landed`).

CONFIGURATION. The optional, gitignored config/bridge-chat (docs/configuration.md "Bridge
chat") turns the sink on, with one `key=value` per line: `url=` the Bridge's base address and
`lead=` this home's roster id on the Bridge (main, dpz, ui, bliss). Without the file the mirror
behaves exactly as before and an inbox reply to a Bridge note is recorded but reported unsent.
A line this file does not know, or a malformed value, turns the sink off and is reported by
`status`.

START PAGE. `start-page` reads this home's start page, GET <url>/api/mates/<lead>/start-page,
for the session-start digest (bin/fm-session-start.sh, which bounds the whole call to 5 seconds).
The page is printed only when the Bridge answered 200 with UTF-8 text of at most 64 KiB whose
first line is the version it knows, `<!-- ripplez-start-page v1 -->`; anything else is a failure
with a short reason, and what was read is not shown, because a page of an unknown version reads
as not known. A home with no config/bridge-chat, a file the sink does not take, or no `lead=`
has no start page: the command prints nothing and exits 3.

FLOORS. `floors` reads each Claude account's floor, GET <url>/api/usage/floors (contract `v1`,
docs/configuration.md "Claude limits gate"), for bin/fm-claude-limits.sh tick, which bounds the
whole call to 5 seconds; each read waits at most 3. It prints one JSON line,
{"revision": "v1", "ids": {<id>: <floor>}, "floors": {<key>: <floor>}}: `ids` by each row's `id`
(firstmate's account id, which the tick matches first) and `floors` by its `key` (the Bridge's
own form of the account entry). It does so only when the Bridge answered 200 with JSON whose `data`
(or the answer itself) carries revision `v1` and a non-empty list of accounts, each with its own
non-empty string `id` and `key`, no id or key twice, and a numeric floor from 0 to 100; anything
else, another status or a revision it does not know included, is a failure
with a short reason on stderr, and what was read is not shown. A home with no config/bridge-chat
or a file the sink does not take prints nothing and exits 3.

STATE. state/bridge-chat/: queue/ (one JSON record per file, posted in name order), failed/,
sender.lock, last-error, sent (the message ids this sender posted, newest 500), sent-keys (the
keys of the keyed notices it delivered, every one, never trimmed), notice.lock, turn.json, and writing (the mirror state the chat was last told). Every record is written beside its target
and renamed into place, so the sender never reads half a record.

Usage:
  fm-bridge-chat.py record <captain|main> <0|1>   text on stdin; 1 when the mirror recorded it
  fm-bridge-chat.py writing <writing|host-off|no-lock>
  fm-bridge-chat.py answered <note-file>
  fm-bridge-chat.py inbox-reply <note-file> <reply-file>
  fm-bridge-chat.py notice --key <key>             text on stdin
  fm-bridge-chat.py send [--once]
  fm-bridge-chat.py status
  fm-bridge-chat.py start-page
  fm-bridge-chat.py floors
record, writing, answered and inbox-reply exit 0 and print nothing (inbox-reply prints one line
on stderr when the reply cannot reach the Bridge); notice exits 0 and prints its delivery word
(KEYED NOTICES), or exits 2 for a key outside [A-Za-z0-9._:-]{1,128}; send exits 0, or 1 when --once stopped on a
post that may clear; status prints the sink's configuration, queue and last error; start-page
exits 0 with the page on stdout, 1 with the reason on stderr, or 3 when no Bridge chat is named;
floors exits the same way, with its JSON line on stdout.

Environment: FM_HOME, FM_STATE_OVERRIDE, FM_CONFIG_OVERRIDE as for every firstmate script;
FM_BRIDGE_CHAT_NO_SPAWN=1 queues without starting a sender (tests drive `send --once`);
FM_BRIDGE_CHAT_BACKOFF_SECONDS (15) and FM_BRIDGE_CHAT_GIVE_UP_SECONDS (1800) shorten the
sender's first retry wait and its give-up for tests.
"""

from __future__ import annotations

import contextlib
import fcntl
import json
import os
import re
import secrets
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

NOTE_LIMIT = 20000
PART_ROOM = NOTE_LIMIT - 40
SENT_KEEP = 500
TIMEOUT = 10
# The session start bounds the whole call to 5 seconds; this per-read limit only stops a
# call made by hand from waiting for ever.
START_PAGE_TIMEOUT = 10
FLOORS_TIMEOUT = 3
FLOORS_MAX_BYTES = 256 * 1024
SKEW = 1.0
BACKOFF_FIRST = int(os.environ.get("FM_BRIDGE_CHAT_BACKOFF_SECONDS") or 15)
BACKOFF_MAX = 300
GIVE_UP = int(os.environ.get("FM_BRIDGE_CHAT_GIVE_UP_SECONDS") or 1800)
LEAD_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,62}$")
SLUG_RE = re.compile(r"^[A-Za-z0-9._:-]{1,128}$")
MID_RE = re.compile(r"^[0-9]{1,18}$")
KNOWN_KEYS = ("url", "lead")

SCRIPT = Path(__file__).resolve()
HOME = Path(os.environ.get("FM_HOME") or SCRIPT.parent.parent)
STATE = Path(os.environ.get("FM_STATE_OVERRIDE") or HOME / "state")
CONFIG = Path(os.environ.get("FM_CONFIG_OVERRIDE") or HOME / "config")
SINK = STATE / "bridge-chat"
QUEUE = SINK / "queue"
FAILED = SINK / "failed"
REPLY_STATE = STATE / "inbox" / ".replies" / ".bridge"


class Transient(Exception):
    """A post that may succeed later: keep the record and retry it."""


class Refused(Exception):
    """The Bridge refused the post for good."""

    def __init__(self, status: int, detail: str) -> None:
        super().__init__(f"HTTP {status}: {detail}")
        self.status = status


# ------------------------------------------------------------------ configuration


def read_config() -> tuple[dict[str, str], str]:
    """The sink's settings, and a problem sentence when the file is present but unusable."""
    path = CONFIG / "bridge-chat"
    if not path.exists():
        return {}, ""
    try:
        lines = path.read_text().splitlines()
    except OSError as exc:
        return {}, f"{path} cannot be read: {exc}"
    settings: dict[str, str] = {}
    for raw in lines:
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        key, sep, value = line.partition("=")
        key, value = key.strip(), value.strip()
        if not sep or key not in KNOWN_KEYS or key in settings:
            return {}, f"{path} has a line it does not take: {raw.strip()!r}"
        settings[key] = value
    url = settings.get("url", "")
    if url and not re.match(r"^https?://[^\s/]+(/[^\s]*)?$", url):
        return {}, f"{path} url= is not an http address: {url!r}"
    lead = settings.get("lead", "")
    if lead and not LEAD_RE.match(lead):
        return {}, f"{path} lead= is not a roster id: {lead!r}"
    if not url:
        return {}, f"{path} names no url="
    settings["url"] = url.rstrip("/")
    return settings, ""


# ------------------------------------------------------------------ local records


def store(path: Path, value: object) -> None:
    """Publish a complete owner-only file beside its target."""
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".tmp-")
    try:
        with os.fdopen(fd, "w") as file:
            if isinstance(value, str):
                file.write(value)
            else:
                json.dump(value, file)
            file.flush()
            os.fsync(file.fileno())
        os.replace(tmp, path)
    finally:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(tmp)


def load(path: Path) -> object | None:
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return None


@contextlib.contextmanager
def locked(name: str):
    SINK.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (SINK / name).open("a") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(handle, fcntl.LOCK_UN)


def enqueue(record: dict) -> None:
    record.setdefault("epoch", time.time())
    name = f"{time.time_ns():020d}-{secrets.token_hex(4)}.json"
    store(QUEUE / name, record)
    if os.environ.get("FM_BRIDGE_CHAT_NO_SPAWN") != "1":
        start_sender()


def start_sender() -> None:
    with contextlib.suppress(OSError):
        subprocess.Popen(  # noqa: S603 - this script in sender mode
            [sys.executable, str(SCRIPT), "send"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
            env=os.environ.copy(),
        )


def note_fields(path: Path) -> dict | None:
    """The Bridge message a note from the Bridge carries, or None for any other note."""
    try:
        text = path.read_text()
    except OSError:
        return None
    head, sep, body = text.partition("\n--\n")
    if not sep:
        return None
    meta = dict(line.split("=", 1) for line in head.splitlines() if "=" in line)
    request = meta.get("request_id", "")
    if not request.startswith("bridge-"):
        return None
    try:
        message = json.loads(body)
    except ValueError:
        return None
    if not isinstance(message, dict):
        return None
    slug, mid = message.get("slug"), message.get("id")
    if not isinstance(slug, str) or not SLUG_RE.match(slug):
        return None
    if isinstance(mid, bool) or not MID_RE.match(str(mid)):
        return None
    thread = message.get("reply_to")
    if isinstance(thread, bool) or not MID_RE.match(str(thread or "")):
        thread = mid
    return {"note": meta.get("id", path.stem), "slug": slug, "message": int(mid), "thread": int(thread)}


# ------------------------------------------------------------------ hook-side commands


def cmd_record(tag: str, mirrored: str) -> None:
    text = sys.stdin.read()
    settings, _ = read_config()
    if not settings.get("lead"):
        return
    with locked("turn.lock"):
        turn = load(SINK / "turn.json")
        turn = turn if isinstance(turn, dict) else {}
        last_stop = turn.get("last_stop") or 0
        origins = []
        if tag == "captain":
            # A note the previous turn made came before that turn's reply, so the
            # window opens no earlier than it, however close the turns are.
            turn = {"epoch": max(time.time() - SKEW, last_stop), "last_stop": last_stop, "origins": []}
        else:
            if mirrored == "1":
                origins = [o for o in turn.get("origins", []) if isinstance(o, dict)]
                turn["origins"] = []
            turn["last_stop"] = time.time()
        store(SINK / "turn.json", turn)
    announce_writing("writing", settings)
    if mirrored != "1" or not text.strip():
        return
    chat = f"lead-{settings['lead']}"
    if tag == "captain":
        targets = [{"slug": chat, "lead": settings["lead"]}]
        body = f"(Josh, typed in the terminal)\n\n{text}"
    else:
        body = text
        since = turn.get("epoch")
        lead_target = {"slug": chat, "lead": settings["lead"], "since": since}
        targets = []
        for origin in origins:
            target = {
                "slug": origin["slug"],
                "reply_to": origin["thread"],
                "after": origin["message"],
                "note": origin["note"],
            }
            if origin["slug"] == chat:
                target.update(lead=settings["lead"], since=since)
                lead_target = None
            targets.append(target)
        if lead_target is not None:
            targets.insert(0, lead_target)
    enqueue({"kind": tag, "body": body, "targets": targets})


NOTICES = {
    "host-off": "{lead}'s conversation is not reaching this chat: this home runs without the "
    "supervision host, so its dialog mirror records nothing. Messages you send here still "
    "reach {lead}'s inbox.",
    "no-lock": "{lead}'s conversation is not reaching this chat: the session that is running "
    "does not hold {lead}'s session lock, so its dialog mirror records nothing. Messages you "
    "send here still wait in {lead}'s inbox.",
    "writing": "{lead}'s conversation is reaching this chat again.",
}


def announce_writing(state: str, settings: dict[str, str]) -> None:
    lead = settings.get("lead")
    if not lead:
        return
    with locked("turn.lock"):
        try:
            last = (SINK / "writing").read_text().strip()
        except OSError:
            last = "writing"
        if last == state:
            return
        store(SINK / "writing", state + "\n")
    enqueue(
        {
            "kind": "notice",
            "body": NOTICES[state].format(lead=lead),
            "targets": [{"slug": f"lead-{lead}", "lead": lead}],
        }
    )


def cmd_writing(state: str) -> None:
    if state not in NOTICES:
        sys.exit(2)
    settings, _ = read_config()
    announce_writing(state, settings)


def cmd_answered(note: str) -> None:
    settings, _ = read_config()
    origin = note_fields(Path(note))
    if not settings or origin is None:
        return
    with locked("turn.lock"):
        turn = load(SINK / "turn.json")
        if not isinstance(turn, dict):
            return
        origins = [o for o in turn.get("origins", []) if o.get("note") != origin["note"]]
        store(SINK / "turn.json", {**turn, "origins": [*origins, origin]})


def cmd_inbox_reply(note: str, reply: str) -> None:
    origin = note_fields(Path(note))
    if origin is None:
        return
    try:
        text = Path(reply).read_text().partition("\n--\n")[2]
    except OSError:
        return
    settings, problem = read_config()
    state = REPLY_STATE / origin["note"]
    if not settings:
        why = problem or "this home names no Bridge address in config/bridge-chat"
        store(state, f"unsent {why}\n")
        print(f"fm-inbox: reply recorded but not sent to the Bridge: {why}", file=sys.stderr)
        return
    store(state, "queued\n")
    enqueue(
        {
            "kind": "inbox-reply",
            "body": text.rstrip("\n"),
            "note": origin["note"],
            "targets": [
                {
                    "slug": origin["slug"],
                    "reply_to": origin["thread"],
                    "after": origin["message"],
                }
            ],
        }
    )


def keyed(folder: Path, key: str) -> Path | None:
    """The record in <folder> that carries <key>, if any."""
    for path in sorted(folder.glob("*.json")):
        record = load(path)
        if isinstance(record, dict) and record.get("key") == key:
            return path
    return None


def cmd_notice(key: str) -> int:
    if not SLUG_RE.match(key):
        print(f"fm-bridge-chat: notice key is not [A-Za-z0-9._:-]{{1,128}}: {key!r}", file=sys.stderr)
        return 2
    text = sys.stdin.read().strip()
    settings, problem = read_config()
    if not settings.get("lead"):
        why = problem or (
            "config/bridge-chat names no lead chat"
            if settings
            else "this home names no Bridge chat in config/bridge-chat"
        )
        print(f"unsent {why}")
        return 0
    # The queue is looked at before sent-keys and failed/: the sender records a key before it
    # removes the record from the queue, and moves a refused one to failed/ in one rename, so a
    # notice leaving the queue is always found in one of the next two places.
    with locked("notice.lock"):
        if keyed(QUEUE, key) is None:
            if key in sent_keys():
                print("sent")
                return 0
            failed = keyed(FAILED, key)
            if failed is not None:
                try:
                    why = (SINK / "last-error").read_text().strip()
                except OSError:
                    why = ""
                print(f"refused {why if why.startswith(failed.name) else failed.name}")
                return 0
            lead = settings["lead"]
            record = {
                "kind": "notice",
                "key": key,
                "body": text,
                "targets": [{"slug": f"lead-{lead}", "lead": lead}],
                "epoch": time.time(),
            }
            store(QUEUE / f"{time.time_ns():020d}-{secrets.token_hex(4)}.json", record)
    if os.environ.get("FM_BRIDGE_CHAT_NO_SPAWN") != "1":
        start_sender()
    print("queued")
    return 0


# ------------------------------------------------------------------ the sender


def request(base: str, method: str, path: str, body: dict | None = None) -> object:
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(
        base + path, data=data, method=method, headers={"Content-Type": "application/json"}
    )
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT) as response:  # noqa: S310
            payload = json.loads(response.read() or b"null")
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", "replace")[:300]
        if exc.code in (408, 429) or exc.code >= 500:
            raise Transient(f"the Bridge answered {exc.code}") from exc
        raise Refused(exc.code, detail) from exc
    except (urllib.error.URLError, OSError, ValueError) as exc:
        raise Transient(f"cannot reach the Bridge: {exc}") from exc
    if isinstance(payload, dict) and "data" in payload:
        return payload["data"]
    return payload


START_PAGE_VERSION = "<!-- ripplez-start-page v1 -->"
START_PAGE_MAX_BYTES = 64 * 1024


def cmd_start_page() -> int:
    """Print this home's start page from the Bridge (START PAGE in the docstring)."""
    settings, problem = read_config()
    if problem or not settings.get("lead"):
        return 3
    url = f"{settings['url']}/api/mates/{settings['lead']}/start-page"
    req = urllib.request.Request(url, method="GET", headers={"Accept": "text/markdown"})
    try:
        with urllib.request.urlopen(req, timeout=START_PAGE_TIMEOUT) as response:  # noqa: S310
            raw = response.read(START_PAGE_MAX_BYTES + 1)
    except urllib.error.HTTPError as exc:
        print(f"the Bridge answered {exc.code}", file=sys.stderr)
        return 1
    except (urllib.error.URLError, OSError, ValueError) as exc:
        reason = getattr(exc, "reason", exc)
        print(f"the Bridge could not be reached: {reason}", file=sys.stderr)
        return 1
    if len(raw) > START_PAGE_MAX_BYTES:
        print("the page was longer than 64 KiB", file=sys.stderr)
        return 1
    try:
        page = raw.decode("utf-8")
    except UnicodeDecodeError:
        print("the page was not UTF-8 text", file=sys.stderr)
        return 1
    if page.split("\n", 1)[0].rstrip("\r") != START_PAGE_VERSION:
        print("the page carried no version this home knows", file=sys.stderr)
        return 1
    sys.stdout.write(page if page.endswith("\n") else page + "\n")
    return 0


def parse_floors(raw: bytes) -> dict[str, dict[str, float]] | str:
    """The floors by account id and by key from a `v1` answer, or why it is not one (FLOORS)."""
    try:
        payload = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        return "the answer was not JSON"
    data = payload.get("data", payload) if isinstance(payload, dict) else None
    if not isinstance(data, dict) or data.get("revision") != "v1":
        return "the answer carried no revision this home knows"
    rows = data.get("accounts")
    if not isinstance(rows, list) or not rows:
        return "the answer listed no accounts"
    ids: dict[str, float] = {}
    floors: dict[str, float] = {}
    for row in rows:
        row = row if isinstance(row, dict) else {}
        key, ident, floor = row.get("key"), row.get("id"), row.get("floor")
        if not isinstance(ident, str) or not ident or ident in ids:
            return "an account has no id of its own"
        if not isinstance(key, str) or not key or key in floors:
            return "an account has no key of its own"
        if isinstance(floor, bool) or not isinstance(floor, (int, float)) or not 0 <= floor <= 100:
            return "an account's floor is not a percentage from 0 to 100"
        ids[ident] = floor
        floors[key] = floor
    return {"ids": ids, "floors": floors}


def cmd_floors() -> int:
    """Print each Claude account's floor from the Bridge (FLOORS in the docstring)."""
    settings, problem = read_config()
    if problem or not settings.get("url"):
        return 3
    req = urllib.request.Request(
        f"{settings['url']}/api/usage/floors", method="GET", headers={"Accept": "application/json"}
    )
    try:
        with urllib.request.urlopen(req, timeout=FLOORS_TIMEOUT) as response:  # noqa: S310
            status = response.status
            raw = response.read(FLOORS_MAX_BYTES + 1)
    except urllib.error.HTTPError as exc:
        print(f"the Bridge answered {exc.code}", file=sys.stderr)
        return 1
    except (urllib.error.URLError, OSError, ValueError) as exc:
        print(f"the Bridge could not be reached: {getattr(exc, 'reason', exc)}", file=sys.stderr)
        return 1
    if status != 200:
        print(f"the Bridge answered {status}", file=sys.stderr)
        return 1
    floors = parse_floors(raw) if len(raw) <= FLOORS_MAX_BYTES else "the answer was too long"
    if isinstance(floors, str):
        print(floors, file=sys.stderr)
        return 1
    print(json.dumps({"revision": "v1", **floors}, separators=(",", ":"), sort_keys=True))
    return 0


def messages(base: str, slug: str) -> list[dict] | None:
    """A board's messages, or None when it cannot be read (a missing chat has none yet)."""
    try:
        detail = request(base, "GET", f"/api/boards/{slug}")
    except Refused:
        return None
    found = detail.get("messages") if isinstance(detail, dict) else None
    return [m for m in found or [] if isinstance(m, dict)]


def created(message: dict) -> float:
    value = message.get("created_at")
    if not isinstance(value, str):
        return 0.0
    try:
        stamp = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return 0.0
    if stamp.tzinfo is None:
        stamp = stamp.replace(tzinfo=timezone.utc)
    return stamp.timestamp()


def sent_ids() -> set[int]:
    try:
        return {int(x) for x in (SINK / "sent").read_text().split() if x.isdigit()}
    except OSError:
        return set()


def sent_keys() -> list[str]:
    try:
        return (SINK / "sent-keys").read_text().split()
    except OSError:
        return []


def remember_key(key: str) -> None:
    # Kept whole, never trimmed: a delivered key must read sent for ever. It grows by one line
    # per delivered keyed notice (the limits gate's two per episode).
    keys = [k for k in sent_keys() if k != key]
    keys.append(key)
    store(SINK / "sent-keys", "\n".join(keys) + "\n")


def remember_sent(mid: int) -> None:
    try:
        ids = (SINK / "sent").read_text().split()
    except OSError:
        ids = []
    ids.append(str(mid))
    store(SINK / "sent", "\n".join(ids[-SENT_KEEP:]) + "\n")


def by_speaker(found: list[dict], own: set[int]) -> list[dict]:
    return [m for m in found if m.get("author") == "firstmate" and m.get("id") not in own]


def already_answered(base: str, target: dict) -> bool:
    """True when the home already put this reply on the board itself."""
    if target.get("note") and (STATE / "inbox" / ".replies" / target["note"]).is_file():
        return True
    if "since" not in target and "after" not in target:
        return False
    found = messages(base, target["slug"])
    if not found:
        return False
    mine = by_speaker(found, sent_ids())
    since = target.get("since")
    if since is not None and any(created(m) >= since for m in mine):
        return True
    after = target.get("after")
    if after is not None:
        thread = {after, target.get("reply_to")}
        if any((m.get("id") or 0) > after and m.get("reply_to") in thread for m in mine):
            return True
    return False


def parts(body: str) -> list[str]:
    if len(body) <= NOTE_LIMIT:
        return [body]
    chunks = [body[i : i + PART_ROOM] for i in range(0, len(body), PART_ROOM)]
    return [f"({n}/{len(chunks)})\n{chunk}" for n, chunk in enumerate(chunks, 1)]


def landed(base: str, slug: str, text: str, since: float) -> int | None:
    """After a post whose answer was lost, the message it may have left on the board."""
    for message in by_speaker(messages(base, slug) or [], sent_ids()):
        if message.get("body") == text and created(message) >= since - SKEW:
            return message.get("id")
    return None


def post(base: str, target: dict, text: str) -> int:
    slug = target["slug"]
    body: dict = {"body": text}
    if target.get("reply_to"):
        body["reply_to"] = target["reply_to"]
    for attempt in range(2):
        try:
            message = request(base, "POST", f"/api/boards/{slug}/notes", body)
        except Refused as exc:
            if exc.status == 404 and target.get("lead") and attempt == 0:
                request(base, "POST", f"/api/agents/leads/{target['lead']}/chat")
                continue
            if exc.status == 422 and "reply_to" in body and attempt == 0:
                body.pop("reply_to")
                continue
            raise
        return int(message["id"]) if isinstance(message, dict) and "id" in message else 0
    raise Refused(404, f"no board {slug!r}")


def deliver(base: str, path: Path, record: dict) -> None:
    """Post one record, saving its progress after every message, so a retry never repeats one."""
    pieces = parts(record["body"])
    for target in record["targets"]:
        if target.get("done"):
            continue
        if not target.get("posted") and not target.get("tried") and already_answered(base, target):
            target["done"] = "already answered"
            store(path, record)
            continue
        posted = target.get("posted", 0)
        while posted < len(pieces):
            text = pieces[posted]
            mid = landed(base, target["slug"], text, target["tried"]) if target.get("tried") else None
            if mid is None:
                target["tried"] = time.time()
                store(path, record)
                mid = post(base, target, text)
            if mid:
                remember_sent(mid)
            posted += 1
            target.update(posted=posted, tried=None, message=mid)
            store(path, record)
        target["done"] = "posted"
        store(path, record)
    if record.get("kind") == "inbox-reply":
        last = record["targets"][-1]
        store(REPLY_STATE / record["note"], f"sent {last.get('message') or 0}\n")
    if isinstance(record.get("key"), str):
        remember_key(record["key"])


def fail_record(path: Path, record: dict, why: str) -> None:
    FAILED.mkdir(mode=0o700, parents=True, exist_ok=True)
    store(SINK / "last-error", f"{path.name}: {why}\n")
    if record.get("kind") == "inbox-reply":
        store(REPLY_STATE / record["note"], f"refused {why}\n")
    os.replace(path, FAILED / path.name)


def cmd_send(once: bool) -> int:
    settings, problem = read_config()
    if not settings:
        if problem:
            SINK.mkdir(mode=0o700, parents=True, exist_ok=True)
            store(SINK / "last-error", problem + "\n")
        return 0
    base = settings["url"]
    SINK.mkdir(mode=0o700, parents=True, exist_ok=True)
    while True:
        with (SINK / "sender.lock").open("a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return 0  # The running sender drains the queue.
            wait = BACKOFF_FIRST
            failing_since = None
            while pending := sorted(QUEUE.glob("*.json")):
                path = pending[0]
                record = load(path)
                if not isinstance(record, dict) or not isinstance(record.get("targets"), list):
                    fail_record(path, {}, "not a sink record")
                    continue
                try:
                    deliver(base, path, record)
                except Transient as exc:
                    store(SINK / "last-error", f"{path.name}: {exc}\n")
                    failing_since = failing_since or time.time()
                    if once or time.time() - failing_since > GIVE_UP:
                        return 1
                    time.sleep(wait)
                    wait = min(wait * 2, BACKOFF_MAX)
                    continue
                except (Refused, KeyError, TypeError, ValueError) as exc:
                    fail_record(path, record, str(exc))
                    continue
                path.unlink()
                wait, failing_since = BACKOFF_FIRST, None
                with contextlib.suppress(FileNotFoundError):
                    (SINK / "last-error").unlink()
        # A record queued while this sender was finishing saw its lock and left; look again.
        if not any(QUEUE.glob("*.json")):
            return 0


def cmd_status() -> None:
    settings, problem = read_config()
    if problem:
        print(f"off: {problem}")
    elif not settings:
        print("off: no config/bridge-chat")
    else:
        lead = settings.get("lead")
        print(f"on: {settings['url']}" + (f", chat lead-{lead}" if lead else ", no lead chat"))
    queued = len(list(QUEUE.glob("*.json")))
    failed = len(list(FAILED.glob("*.json")))
    print(f"queued {queued}, failed {failed}")
    with contextlib.suppress(OSError):
        print("last error: " + (SINK / "last-error").read_text().strip())


def main(argv: list[str]) -> int:
    command, args = (argv[0], argv[1:]) if argv else ("", [])
    if command == "record" and len(args) == 2 and args[0] in ("captain", "main"):
        cmd_record(*args)
    elif command == "writing" and len(args) == 1:
        cmd_writing(args[0])
    elif command == "answered" and len(args) == 1:
        cmd_answered(args[0])
    elif command == "inbox-reply" and len(args) == 2:
        cmd_inbox_reply(*args)
    elif command == "notice" and len(args) == 2 and args[0] == "--key":
        return cmd_notice(args[1])
    elif command == "send" and args in ([], ["--once"]):
        return cmd_send(bool(args))
    elif command == "status" and not args:
        cmd_status()
    elif command == "start-page" and not args:
        return cmd_start_page()
    elif command == "floors" and not args:
        return cmd_floors()
    elif command in ("-h", "--help"):
        print(__doc__)
    else:
        print(__doc__.split("Usage:", 1)[1].split("record, writing", 1)[0], file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    os.umask(0o077)
    sys.exit(main(sys.argv[1:]))
