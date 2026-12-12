#!/usr/bin/env python3
"""A stand-in for the Bridge's start page, for tests/fm-session-start-page.test.sh.

Usage: fm-start-page-standin.py <dir>
Serves GET /api/mates/<id>/start-page on 127.0.0.1 at a free port, written to <dir>/port.
Each request reads <dir>/mode: `ok` answers 200 with the bytes of <dir>/page.<id> (404 when
that file is absent), `hang` accepts and never answers, `fail` answers 500, and `noversion`
answers 200 with a page that has no version line. Every request is appended to <dir>/requests.
"""

from __future__ import annotations

import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

DIR = Path(sys.argv[1])


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args: object) -> None:
        return

    def answer(self, status: int, body: bytes) -> None:
        self.send_response(status)
        self.send_header("Content-Type", "text/markdown; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:  # noqa: N802
        with (DIR / "requests").open("a") as log:
            log.write(self.path + "\n")
        mode = (DIR / "mode").read_text().strip()
        parts = self.path.split("/")
        if len(parts) != 5 or parts[1:3] != ["api", "mates"] or parts[4] != "start-page":
            self.answer(404, b"not found\n")
        elif mode == "hang":
            time.sleep(60)
        elif mode == "fail":
            self.answer(500, b"internal error\n")
        elif mode == "noversion":
            self.answer(200, b"# Start page: someone\n\nNo version line here.\n")
        else:
            page = DIR / f"page.{parts[3]}"
            if page.is_file():
                self.answer(200, page.read_bytes())
            else:
                self.answer(404, b"unknown mate\n")


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
(DIR / "port.tmp").write_text(str(server.server_address[1]))
(DIR / "port.tmp").rename(DIR / "port")
server.serve_forever()
