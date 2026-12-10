#!/usr/bin/env python3
"""Run bin/fm-bridge-chat.py with one fault, for the keyed-notice tests.

Usage: fm-bridge-chat-fault.py <fault> <fm-bridge-chat.py arguments...>

The real script is loaded as a module and run with the same arguments; only the named point
is changed, so what it leaves behind is what the real sender leaves at that point.
  die-after-post      the process dies the moment the Bridge has accepted a post, before the
                      sender stores the answer (its message id, the record's progress, the key);
  die-before-dequeue  the process dies after the record is stored as posted and its message id
                      recorded, before the key is recorded and the record leaves the queue;
  clock               time runs on a virtual clock that each sleep moves on at once, so the
                      sender's own give-up is reached without waiting; on exit it prints
                      `virtual <seconds>` on stderr, the virtual time that passed.
"""

from __future__ import annotations

import atexit
import importlib.util
import os
import sys
import time
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "bin" / "fm-bridge-chat.py"


class VirtualClock:
    """The parts of the time module the sender uses, on a clock only sleep moves."""

    def __init__(self) -> None:
        self.start = time.time()
        self.now = self.start

    def time(self) -> float:
        return self.now

    def time_ns(self) -> int:
        return time.time_ns()

    def sleep(self, seconds: float) -> None:
        self.now += seconds


def main() -> int:
    fault, args = sys.argv[1], sys.argv[2:]
    spec = importlib.util.spec_from_file_location("fm_bridge_chat", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    if fault == "die-after-post":
        real_post = module.post

        def post(*a, **k):
            real_post(*a, **k)
            os._exit(9)

        module.post = post
    elif fault == "die-before-dequeue":

        def remember_key(_key):
            os._exit(9)

        module.remember_key = remember_key
    elif fault == "clock":
        clock = VirtualClock()
        module.time = clock
        atexit.register(lambda: print(f"virtual {round(clock.now - clock.start)}", file=sys.stderr))
    else:
        print(f"unknown fault {fault!r}", file=sys.stderr)
        return 2
    os.umask(0o077)
    return module.main(args)


if __name__ == "__main__":
    sys.exit(main())
