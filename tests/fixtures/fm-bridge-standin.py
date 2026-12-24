#!/usr/bin/env python3
"""A stand-in Bridge for tests/fm-bridge-chat.test.sh: the few board endpoints the sink calls.

Usage: fm-bridge-standin.py <state.json> <port-file>

It serves on 127.0.0.1 at a free port, written to <port-file> once it listens. <state.json>
holds {"boards": {slug: {"kind", "speaker", "messages": [...]}}, "leads": [id, ...],
"next_id": N} and is rewritten after every change, so a test reads what was posted from it.
<state.json>.mode, when present, changes one behaviour:
  down     every request is answered 503;
  drop     the next note is stored, then the connection is closed with no answer;
  refuse   every note is answered 403;
  hang     every request waits 30 seconds first.
Every request is appended to <state.json>.log as "METHOD PATH".
GET /api/mail/questions/<n> answers the bytes of question-<n>.json beside <state.json>, or 404.
Like the real Bridge, a note's reply_to must name a message on that board (422 otherwise), a
board that does not exist is 404, and opening a lead's chat creates lead-<id> for a known lead.
"""

from __future__ import annotations

import json
import socketserver
import sys
import time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

STATE = Path(sys.argv[1])
PORT_FILE = Path(sys.argv[2])
MODE = STATE.with_name(STATE.name + ".mode")
LOG = STATE.with_name(STATE.name + ".log")


def read() -> dict:
    return json.loads(STATE.read_text())


def write(state: dict) -> None:
    tmp = STATE.with_name(STATE.name + ".tmp")
    tmp.write_text(json.dumps(state, indent=1))
    tmp.replace(STATE)


def mode() -> str:
    try:
        return MODE.read_text().strip()
    except OSError:
        return ""


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args: object) -> None:  # quiet
        pass

    def answer(self, status: int, body: object) -> None:
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def begin(self) -> bool:
        with LOG.open("a") as log:
            log.write(f"{self.command} {self.path}\n")
        current = mode()
        if current == "hang":
            time.sleep(30)
        if current == "down":
            self.answer(503, {"detail": "down"})
            return False
        return True

    def do_GET(self) -> None:  # noqa: N802
        if not self.begin():
            return
        parts = self.path.strip("/").split("/")
        if len(parts) == 3 and parts[:2] == ["api", "boards"]:
            board = read()["boards"].get(parts[2])
            if board is None:
                self.answer(404, {"detail": f"no board {parts[2]!r}"})
                return
            detail = {
                "board": {"slug": parts[2], "kind": board["kind"], "firstmate": board["speaker"]},
                "messages": board["messages"],
                "cards": [],
            }
            self.answer(200, {"data": detail, "meta": {}})
            return
        if len(parts) == 4 and parts[:3] == ["api", "mail", "questions"] and parts[3].isdigit():
            # A question's record is served byte for byte from question-<n>.json beside
            # the state file, so a test controls every byte of the answer.
            path = STATE.with_name(f"question-{parts[3]}.json")
            if not path.exists():
                self.answer(404, {"detail": f"no question {parts[3]}"})
                return
            data = path.read_bytes()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        self.answer(404, {"detail": "not found"})

    def do_POST(self) -> None:  # noqa: N802
        if not self.begin():
            return
        length = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(length) or b"{}")
        parts = self.path.strip("/").split("/")
        state = read()
        if len(parts) == 5 and parts[:3] == ["api", "agents", "leads"] and parts[4] == "chat":
            lead = parts[3]
            if lead not in state["leads"]:
                self.answer(404, {"detail": f"no lead {lead!r}"})
                return
            board = state["boards"].setdefault(
                f"lead-{lead}", {"kind": "lead", "speaker": lead, "messages": []}
            )
            write(state)
            self.answer(200, {"data": {"board": {"slug": f"lead-{lead}", "kind": board["kind"]}}})
            return
        if len(parts) == 4 and parts[:2] == ["api", "boards"] and parts[3] == "notes":
            if mode() == "refuse":
                self.answer(403, {"detail": "refused"})
                return
            board = state["boards"].get(parts[2])
            if board is None:
                self.answer(404, {"detail": f"no board {parts[2]!r}"})
                return
            text = body.get("body")
            if not isinstance(text, str) or not 1 <= len(text) <= 20000:
                self.answer(422, {"detail": "body"})
                return
            reply_to = body.get("reply_to")
            if reply_to is not None and reply_to not in [m["id"] for m in board["messages"]]:
                self.answer(422, {"detail": "reply_to must name a message on this board"})
                return
            message = {
                "id": state["next_id"],
                "author": "firstmate",
                "kind": "text",
                "body": text,
                "reply_to": reply_to,
                "created_at": datetime.now(timezone.utc).isoformat(),
            }
            state["next_id"] += 1
            board["messages"].append(message)
            write(state)
            if mode() == "drop":
                MODE.unlink()
                self.close_connection = True
                self.connection.close()
                return
            self.answer(200, {"data": message, "meta": {}})
            return
        self.answer(404, {"detail": "not found"})


class Server(ThreadingHTTPServer):
    def server_bind(self) -> None:
        # HTTPServer.server_bind looks up the host's full name, which can wait on a slow
        # resolver; a loopback stand-in needs no name.
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = "127.0.0.1", self.server_address[1]


def main() -> None:
    server = Server(("127.0.0.1", 0), Handler)
    tmp = PORT_FILE.with_name(PORT_FILE.name + ".tmp")
    tmp.write_text(str(server.server_address[1]))
    tmp.replace(PORT_FILE)
    server.serve_forever()


if __name__ == "__main__":
    main()
