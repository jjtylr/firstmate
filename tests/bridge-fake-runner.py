#!/usr/bin/env python3
"""A stand-in for ripplez's builder runner (scripts/builder_sdk.py) at its firstmate seam.

It takes the runner's arguments, reads and drops RIPPLEZ_BUILD_TOKEN, serves <folder>/runner.sock
(one JSON object a line: send, interrupt, close, state) and writes <folder>/state.json and
<folder>/capture.log the way the real runner does, with no model and no CLI. Each start appends one
JSON line to $FM_BRIDGE_FAKE_LOG: its argv, whether the token reached it, and whether any variable
still carried the token after it dropped it.

Knobs (environment):
  FM_BRIDGE_FAKE_CONTRACT   the version --contract prints (default 1)
  FM_BRIDGE_FAKE_REFUSE     a start refusal line: printed as `builder: <line>`, exit 2
  FM_BRIDGE_FAKE_CHILD      1: start one `sleep` in a session of its own and record it, as the real
                            runner records what the CLI started
  FM_BRIDGE_FAKE_CLOSE      uncertain: a close leaves that child running and reports it (exit 3);
                            lie: a close leaves that child running but reports clean and drops it
                            from its process list
  FM_BRIDGE_FAKE_EXIT_DELAY seconds to stay alive after replying to close (default 0)
  FM_BRIDGE_FAKE_REFUSE_SEND 1: every send answers {ok: false}
  FM_BRIDGE_FAKE_NEVER_READY 1: write the first state file but stay `starting`
  FM_BRIDGE_FAKE_START_DELAY seconds to wait, holding the lock, before the first state file
  FM_BRIDGE_FAKE_SESSION    the SDK session id a fresh start reports (default fake-session-<n>)

As the real runner does, it writes its pid to <folder>/runner.lock first, closes on SIGTERM, and,
given --bridge, registers there (POST <bridge>/api/builds/register) and posts its readings
(/api/builds/readings), keeping on whether or not the Bridge answers; each attempt is a JSON line in
<folder>/fake-bridge.log.

A message whose text holds HOLD keeps its turn working until an interrupt; one holding ASK <id>
opens a permission ask with tool-use id <id> (turn needs-you, on josh) until an interrupt; any other
ends in a moment.
"""

from __future__ import annotations

import argparse
import asyncio
import hashlib
import json
import os
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request
import uuid
from datetime import UTC, datetime
from pathlib import Path


def now() -> str:
    return datetime.now(UTC).isoformat()


def lstart(pid: int) -> str:
    out = subprocess.run(["ps", "-o", "lstart=", "-p", str(pid)], capture_output=True, text=True)
    return out.stdout.strip()


def meta_mode(args: argparse.Namespace) -> str | None:
    """The task record's mode as the runner starts: the record sits beside the task folder."""
    meta = Path(args.folder).parent / f"{args.task}.meta"
    try:
        return oct(meta.stat().st_mode & 0o777)
    except OSError:
        return None


class Fake:
    def __init__(self, args: argparse.Namespace) -> None:
        self.args = args
        self.folder = Path(args.folder)
        self.closed = asyncio.Event()
        self.children: list[subprocess.Popen[bytes]] = []
        self.state = {
            "contract": os.environ.get("FM_BRIDGE_FAKE_CONTRACT", "1"),
            "task": args.task,
            "home": args.home,
            "pid": os.getpid(),
            "incarnation": str(uuid.uuid4()),
            "sdk_session_id": args.resume,
            "turn": "starting",
            "step": None,
            "on": None,
            "ask": None,
            "last_frame_at": None,
            "context": None,
            "limits": None,
            "cli_pid": None,
            "processes": [],
            "close": None,
            "left": [],
            "bridge": "registering" if args.bridge else "none",
            "updated_at": now(),
        }
        self.turn_task: asyncio.Task[None] | None = None
        self.sends = 0
        self.close_result: dict[str, object] | None = None
        self.token = ""

    def write(self, **values: object) -> None:
        self.state.update(values)
        self.state["updated_at"] = now()
        path = self.folder / "state.json"
        temp = path.with_name(f".state.{os.getpid()}.json")
        temp.write_text(json.dumps(self.state, indent=1) + "\n")
        os.chmod(temp, 0o600)
        os.replace(temp, path)

    def capture(self, kind: str, text: str) -> None:
        with open(self.folder / "capture.log", "a") as fh:
            fh.write(f"[{kind}] {text}\n")

    async def finish_turn(self) -> None:
        await asyncio.sleep(0.3)
        self.capture("assistant", "ok")
        self.write(turn="idle", step=None, last_frame_at=now())

    async def send(self, text: str) -> str:
        ident = str(uuid.uuid4())
        self.sends += 1
        if not self.state["sdk_session_id"]:
            self.state["sdk_session_id"] = os.environ.get(
                "FM_BRIDGE_FAKE_SESSION", f"fake-session-{os.getpid()}"
            )
        self.capture("user", text.splitlines()[0][:200] if text else "")
        self.write(turn="working", step="thinking", last_frame_at=now())
        with open(self.folder / "fake-sends.log", "a") as fh:
            fh.write(json.dumps({"text": text}) + "\n")
        asked = [w for w in text.split() if w] if "ASK " in text else []
        if asked:
            used = asked[asked.index("ASK") + 1]
            self.write(
                turn="needs-you",
                on="josh",
                ask={"id": f"{used}:{self.state['incarnation']}", "tool_use_id": used, "since": now(),
                     "card": None},
            )
        elif "HOLD" not in text:
            self.turn_task = asyncio.create_task(self.finish_turn())
        return ident

    async def interrupt(self) -> str:
        was = self.state["turn"]
        if self.turn_task is not None:
            self.turn_task.cancel()
        self.write(
            turn="stopped" if was in ("working", "needs-you") else self.state["turn"],
            step=None,
            on=None,
            ask=None,
        )
        return was

    async def close(self) -> dict[str, object]:
        self.write(turn="closing", step=None)
        mode = os.environ.get("FM_BRIDGE_FAKE_CLOSE")
        uncertain = mode == "uncertain"
        left = []
        for child in self.children:
            if uncertain:
                left.append(child.pid)
                continue
            if mode == "lie":
                continue
            child.terminate()
            try:
                child.wait(5)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait(5)
        outcome = "uncertain" if left else "clean"
        processes = [p for p in self.state["processes"] if p["pid"] in left]
        self.write(turn="closed", close=outcome, left=left, processes=processes)
        return {"close": outcome, "left": left}

    async def closing(self) -> dict[str, object]:
        if self.close_result is None:
            self.close_result = await self.close()
            self.closed.set()
        return self.close_result

    def on_term(self) -> None:
        asyncio.get_running_loop().create_task(self.closing())

    def bridge_post(self, route: str, body: dict[str, object]) -> str:
        url = self.args.bridge.rstrip("/") + route
        request = urllib.request.Request(
            url, data=json.dumps(body).encode(), method="POST",
            headers={"Content-Type": "application/json", "Authorization": f"Bearer {self.token}"},
        )
        try:
            with urllib.request.urlopen(request, timeout=1) as reply:
                said = f"http {reply.status}"
        except urllib.error.HTTPError as exc:
            said = f"http {exc.code}"
        except (urllib.error.URLError, OSError) as exc:
            said = f"unreachable: {type(exc).__name__}"
        with open(self.folder / "fake-bridge.log", "a") as fh:
            fh.write(json.dumps({"route": route, "said": said}) + "\n")
        return said

    async def bridge_loop(self) -> None:
        said = await asyncio.to_thread(
            self.bridge_post, "/api/builds/register",
            {"task": self.args.task, "home": self.args.home, "incarnation": self.state["incarnation"],
             "contract": self.state["contract"]},
        )
        self.write(bridge="registered" if said == "http 200" else f"refused or unreachable ({said})")
        while not self.closed.is_set():
            await asyncio.to_thread(
                self.bridge_post, "/api/builds/readings",
                {"incarnation": self.state["incarnation"], "turn": self.state["turn"]},
            )
            await asyncio.sleep(0.5)

    async def answer(self, line: bytes) -> dict[str, object]:
        try:
            asked = json.loads(line)
        except ValueError:
            return {"ok": False, "error": "not JSON"}
        verb = asked.get("verb")
        if verb == "state":
            return {"ok": True, "state": self.state}
        if verb == "close":
            result = await self.closing()
            return {"ok": True, **result}
        if self.state["turn"] in ("starting", "closing", "closed"):
            return {"ok": False, "error": f"the session is {self.state['turn']}"}
        if verb == "send" and os.environ.get("FM_BRIDGE_FAKE_REFUSE_SEND") == "1":
            return {"ok": False, "error": "the fake refuses every message"}
        if verb == "send":
            text = asked.get("text")
            if not isinstance(text, str) or not text:
                return {"ok": False, "error": "send needs text"}
            return {"ok": True, "uuid": await self.send(text)}
        if verb == "interrupt":
            return {"ok": True, "was": await self.interrupt()}
        return {"ok": False, "error": f"no verb {verb!r}"}

    async def serve(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        try:
            while True:
                line = await reader.readline()
                if not line:
                    break
                writer.write((json.dumps(await self.answer(line)) + "\n").encode())
                await writer.drain()
        finally:
            writer.close()

    async def main(self) -> int:
        sock = self.folder / "runner.sock"
        if sock.exists():
            sock.unlink()
        old = os.umask(0o077)
        server = await asyncio.start_unix_server(self.serve, path=str(sock))
        os.umask(old)
        delay = float(os.environ.get("FM_BRIDGE_FAKE_START_DELAY") or 0)
        if delay:
            await asyncio.sleep(delay)
        loop = asyncio.get_running_loop()
        loop.add_signal_handler(signal.SIGTERM, self.on_term)
        self.write()
        bridge = asyncio.create_task(self.bridge_loop()) if self.args.bridge else None
        if os.environ.get("FM_BRIDGE_FAKE_CHILD") == "1":
            child = subprocess.Popen(["sleep", "300"], start_new_session=True)
            self.children.append(child)
            self.write(cli_pid=child.pid, processes=[{"pid": child.pid, "started": lstart(child.pid)}])
        await asyncio.sleep(0.2)
        if os.environ.get("FM_BRIDGE_FAKE_NEVER_READY") != "1":
            self.write(turn="idle")
        await self.closed.wait()
        if bridge is not None:
            bridge.cancel()
        await asyncio.sleep(0.05)  # Let the close reply flush before delaying exit.
        delay = float(os.environ.get("FM_BRIDGE_FAKE_EXIT_DELAY") or 0)
        if delay:
            await asyncio.sleep(delay)
        server.close()
        if sock.exists():
            sock.unlink()
        return 3 if self.state["close"] == "uncertain" else 0


def main() -> int:
    token = os.environ.pop("RIPPLEZ_BUILD_TOKEN", "")
    parser = argparse.ArgumentParser(allow_abbrev=False)
    parser.add_argument("--contract", action="store_true")
    for name in ("task", "home", "worktree", "folder", "cli", "model", "effort", "bridge",
                 "account", "repo", "spec", "resume"):
        parser.add_argument(f"--{name}", default=None if name == "resume" else "")
    args = parser.parse_args()
    if args.contract:
        print(os.environ.get("FM_BRIDGE_FAKE_CONTRACT", "1"))
        return 0
    log = os.environ.get("FM_BRIDGE_FAKE_LOG")
    if log:
        leaked = any(token and token in value for value in os.environ.values())
        with open(log, "a") as fh:
            fh.write(json.dumps({
                "argv": sys.argv[1:],
                "token_seen": bool(token),
                "token_sha256": hashlib.sha256(token.encode()).hexdigest() if token else None,
                "token_len": len(token),
                "token_left_in_env": leaked,
                "cwd": os.getcwd(),
                "pgid_is_pid": os.getpgid(0) == os.getpid(),
                "env": {k: os.environ.get(k) for k in (
                    "FM_TASK_ID", "FM_TASK_INBOX", "FM_HOME", "COMPACT_ADVISER_DISABLE",
                    "CLAUDE_CODE_SEND_FEEDBACK", "CLAUDE_CONFIG_DIR", "GOTMPDIR", "TRACEPARENT")},
                "meta_mode": meta_mode(args),
                "at": time.time(),
            }) + "\n")
    token_file = os.environ.get("FM_BRIDGE_FAKE_TOKEN_FILE")
    if token_file and token:
        # Test-only: the test greps every file it can see for this value.
        with open(token_file, "a") as fh:
            fh.write(token + "\n")
    refuse = os.environ.get("FM_BRIDGE_FAKE_REFUSE")
    if refuse:
        print(f"builder: {refuse}", file=sys.stderr)
        return 2
    Path(args.folder).mkdir(parents=True, exist_ok=True)
    (Path(args.folder) / "runner.lock").write_text(f"{os.getpid()}\n")
    fake = Fake(args)
    fake.token = token
    return asyncio.run(fake.main())


if __name__ == "__main__":
    sys.exit(main())
