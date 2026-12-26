#!/usr/bin/env python3
"""Read one direct report's latest conversation usage without contacting a model.

fm-context-size.sh owns invocation. Only the newest log's last TAIL_BYTES are
read. Account roots come from recorded launch pins, not current configuration;
unpinned agents use vendor defaults (ambient launch overrides are not recorded).
Remote reads use fm-on's existing selected-home transport with a hard deadline.
No transcript text, log paths, or transport diagnostics enter the observation.
With --compaction (local tasks only) a read observation also carries
compacted_after_usage, true when a compaction marker follows the last usage
record (that record still shows the old size after a compaction),
compaction_age_seconds, the age of the newest compaction marker in the tail
or null, and log_signature, an opaque identity of the log that changes
whenever it is written; bin/fm-warm-compact-lib.sh's idle worker compaction
reads them.
With --usage <meta> <start-epoch> <end-epoch> [<archive-dir>] (local Claude
and Pi tasks) it instead sums the token usage of every model call made in that
window by the task's conversations in its working directory, as {status,
input, output, cache_read, cache_write, requests}; each call counts once
however many log lines repeat it. Claude's logs include its subagents'. Pi's
are its own session records under the recorded account root (or ~/.pi/agent),
plus the conversations a fresh-conversation relaunch moved to <archive-dir>.
bin/fm-session-runner-lib.sh records each session of a session-by-session
build with it.
"""
import datetime
import json
import math
import os
from pathlib import Path
import re
import subprocess
import sys
import time

TAIL_BYTES = 4_000_000
CONTEXT_THRESHOLD_PERCENT = 20
CLAUDE_CONTEXT_WINDOWS = {
    "claude-opus-5-6": 1_000_000,
    "claude-sonnet-5-6": 1_000_000,
    "claude-opus-5-5": 1_000_000,
    "claude-sonnet-5-5": 1_000_000,
    "claude-fable-5-1": 1_000_000,
}


def unknown(reason, status="unknown"):
    return dict(status=status, tokens=None, context_window=None, percentage=None,
                over_threshold=None, age_seconds=None, model=None, reason=reason)


def read_meta(path):
    with open(path, encoding="utf-8") as stream:
        return dict(line.rstrip("\n").split("=", 1) for line in stream if "=" in line)


def positive_number(value):
    return (isinstance(value, (int, float)) and not isinstance(value, bool)
            and math.isfinite(value) and value > 0)


def call_age(event, message):
    # Pi supplies a millisecond message timestamp; both formats also have an
    # ISO event timestamp. File mtime can advance for non-model events.
    for stamp in (message.get("timestamp"), event.get("timestamp")):
        try:
            if positive_number(stamp):
                epoch = stamp / 1000
            elif isinstance(stamp, str):
                parsed = datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00"))
                if parsed.tzinfo is None:
                    continue
                epoch = parsed.timestamp()
            else:
                continue
            age = time.time() - epoch
            return int(age) if age >= 0 else None
        except (ValueError, OverflowError, OSError):
            continue
    return None


def pi_window(root, model, provider):
    try:
        with (root / "models-store.json").open(encoding="utf-8") as stream:
            store = json.load(stream)
        windows = []
        for name, body in store.items():
            if provider and name != provider:
                continue
            if not isinstance(body, dict):
                continue
            for item in body.get("models", []):
                if (isinstance(item, dict) and item.get("id") == model
                        and positive_number(item.get("contextWindow"))):
                    windows.append(item["contextWindow"])
        # A bare id shared by providers with different windows is ambiguous.
        return windows[0] if windows and len(set(windows)) == 1 else None
    except (OSError, ValueError, AttributeError, TypeError):
        return None


def compaction_marker(line):
    if b'"compact_boundary"' not in line:
        return None
    try:
        event = json.loads(line)
    except ValueError:
        return None
    if (isinstance(event, dict) and event.get("type") == "system"
            and event.get("subtype") == "compact_boundary"):
        return event
    return None


def local_observation(meta, compaction=False):
    harness = meta.get("harness")
    if harness not in ("claude", "pi", "pi-signed"):
        return unknown("unsupported harness", "not_read")
    cwd = meta.get("home") if meta.get("kind") == "secondmate" else meta.get("worktree")
    if not cwd or not os.path.isabs(cwd):
        return unknown("missing working directory")
    account = meta.get("account")
    op_account = harness == "claude" and bool(account) and account.startswith("op://")
    if account and account != "ordinary" and not os.path.isabs(account) and not op_account:
        return unknown("invalid recorded account root")
    root = Path(account) if account and account != "ordinary" and not op_account else (
        Path.home() / (".claude" if harness == "claude" else ".pi/agent"))
    if harness == "claude":
        directory = root / "projects" / re.sub(r"[^A-Za-z0-9]", "-", cwd)
        keys = ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens")
    else:
        directory = root / "sessions" / ("--" + cwd.lstrip("/").replace("/", "-") + "--")
        keys = ("input", "cacheRead", "cacheWrite")
    try:
        newest = max(directory.glob("*.jsonl"), key=lambda path: path.stat().st_mtime)
    except ValueError:
        return unknown("no session log")
    with newest.open("rb") as stream:
        stat = os.fstat(stream.fileno())
        size = stream.seek(0, os.SEEK_END)
        start = max(0, size - TAIL_BYTES)
        stream.seek(start)
        tail = stream.read(TAIL_BYTES)
    if start:
        # The first fragment may be a truncated JSON object.
        tail = tail.partition(b"\n")[2]
    lines = tail.splitlines()
    compacted_after = False
    marker_age = None
    if compaction:
        for line in reversed(lines):
            marker = compaction_marker(line)
            if marker is not None:
                marker_age = call_age(marker, {})
                break
    for line in reversed(lines):
        if compaction and not compacted_after and compaction_marker(line) is not None:
            compacted_after = True
            continue
        if b'"usage"' not in line:
            continue
        try:
            event = json.loads(line)
            message = event.get("message")
            if not isinstance(message, dict) or message.get("role") != "assistant":
                continue
            usage = message.get("usage")
            if not isinstance(usage, dict) or keys[0] not in usage:
                continue
            values = [usage.get(key, 0) for key in keys]
            if not all((not isinstance(value, bool) and value == 0) or positive_number(value)
                       for value in values):
                continue
            tokens = sum(values)
            model = message.get("model") or meta.get("model") or None
            if not isinstance(model, str):
                model = None
            if harness == "claude":
                window = CLAUDE_CONTEXT_WINDOWS.get(model)
            else:
                provider = message.get("provider")
                model_id = model
                if model and "/" in model:
                    provider, model_id = model.split("/", 1)
                elif not provider and meta.get("model", "").endswith("/" + (model or "")):
                    provider = meta["model"].split("/", 1)[0]
                window = pi_window(root, model_id, provider)
            percent = tokens * 100 / window if window else None
            row = dict(status="read", tokens=tokens, context_window=window,
                       percentage=percent,
                       over_threshold=percent > CONTEXT_THRESHOLD_PERCENT if window else None,
                       age_seconds=call_age(event, message), model=model,
                       reason=None if window else "unknown model window")
            if compaction:
                row["compacted_after_usage"] = compacted_after
                row["compaction_age_seconds"] = marker_age
                row["log_signature"] = "%d:%d:%d" % (stat.st_ino, size, stat.st_mtime_ns)
            return row
        except (ValueError, AttributeError, TypeError):
            continue
    return unknown("no assistant usage in bounded tail")


def event_epoch(event):
    stamp = event.get("timestamp")
    try:
        if isinstance(stamp, str):
            parsed = datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00"))
            if parsed.tzinfo is not None:
                return parsed.timestamp()
    except (ValueError, OverflowError):
        pass
    return None


USAGE_KEYS = (("input", "input_tokens", "input"), ("output", "output_tokens", "output"),
              ("cache_read", "cache_read_input_tokens", "cacheRead"),
              ("cache_write", "cache_creation_input_tokens", "cacheWrite"))


def usage_totals(calls):
    totals = dict(status="read", requests=len(calls))
    for name, _, _ in USAGE_KEYS:
        totals[name] = sum(row[name] or 0 for row in calls.values())
    return totals


def usage_add(calls, ident, usage, index):
    row = calls.setdefault(ident, dict.fromkeys(name for name, _, _ in USAGE_KEYS))
    for keys in USAGE_KEYS:
        value = usage.get(keys[index], 0)
        if isinstance(value, bool) or not isinstance(value, (int, float)) \
                or not math.isfinite(value) or value < 0:
            continue
        row[keys[0]] = max(row[keys[0]] or 0, int(value))


def pi_usage_window(meta, start, end, archive):
    cwd = meta.get("worktree")
    if not cwd or not os.path.isabs(cwd):
        return dict(status="unknown", reason="missing working directory")
    account = meta.get("account")
    if account and account != "ordinary" and not os.path.isabs(account):
        return dict(status="unknown", reason="invalid recorded account root")
    root = Path(account) if account and account != "ordinary" else Path.home() / ".pi" / "agent"
    # Pi's own session directory for a working directory.
    encoded = "--" + re.sub(r"[/\\:]", "-", re.sub(r"^[/\\]", "", cwd)) + "--"
    logs = list((root / "sessions" / encoded).glob("*.jsonl"))
    if archive and os.path.isabs(archive):
        logs += list(Path(archive).glob("*.jsonl"))
    calls = {}
    for log in logs:
        try:
            if log.stat().st_mtime < start:
                continue
            stream = log.open("rb")
        except OSError:
            continue
        with stream:
            for number, line in enumerate(stream):
                if b'"usage"' not in line:
                    continue
                try:
                    event = json.loads(line)
                    message = event.get("message")
                    if event.get("type") != "message" or not isinstance(message, dict) \
                            or message.get("role") != "assistant":
                        continue
                    usage = message.get("usage")
                    if not isinstance(usage, dict):
                        continue
                    epoch = event_epoch(event)
                    if epoch is None or epoch < start or epoch > end:
                        continue
                    ident = message.get("responseId") or "%s:%s" % (log.name, event.get("id") or number)
                    usage_add(calls, ident, usage, 2)
                except (ValueError, AttributeError, TypeError):
                    continue
    return usage_totals(calls)


def usage_window(meta, start, end, archive=None):
    if meta.get("remote_host") and meta.get("harness") in ("pi", "pi-signed"):
        return dict(status="unknown", reason="unsupported remote task")
    if meta.get("harness") in ("pi", "pi-signed"):
        return pi_usage_window(meta, start, end, archive)
    if meta.get("harness") != "claude":
        return dict(status="not_read", reason="unsupported harness")
    if meta.get("remote_host"):
        return dict(status="unknown", reason="unsupported remote task")
    cwd = meta.get("worktree")
    if not cwd or not os.path.isabs(cwd):
        return dict(status="unknown", reason="missing working directory")
    account = meta.get("account")
    if account and account != "ordinary" and not os.path.isabs(account):
        return dict(status="unknown", reason="invalid recorded account root")
    root = Path(account) if account and account != "ordinary" else Path.home() / ".claude"
    directory = root / "projects" / re.sub(r"[^A-Za-z0-9]", "-", cwd)
    calls = {}
    for log in directory.rglob("*.jsonl"):
        try:
            if log.stat().st_mtime < start:
                continue
            stream = log.open("rb")
        except OSError:
            continue
        with stream:
            for number, line in enumerate(stream):
                if b'"usage"' not in line:
                    continue
                try:
                    event = json.loads(line)
                    message = event.get("message")
                    if not isinstance(message, dict) or message.get("role") != "assistant":
                        continue
                    usage = message.get("usage")
                    if not isinstance(usage, dict):
                        continue
                    epoch = event_epoch(event)
                    if epoch is None or epoch < start or epoch > end:
                        continue
                    # Claude Code writes one line per content block, each
                    # repeating the call's usage, so a call counts once.
                    ident = message.get("id") or event.get("requestId") or "%s:%d" % (log, number)
                    usage_add(calls, ident, usage, 1)
                except (ValueError, AttributeError, TypeError):
                    continue
    return usage_totals(calls)


def observe(args):
    if len(args) in (4, 5) and args[0] == "--usage":
        try:
            start, end = int(args[2]), int(args[3])
        except ValueError:
            return dict(status="unknown", reason="invalid usage window")
        return usage_window(read_meta(args[1]), start, end, args[4] if len(args) == 5 else None)
    if len(args) == 2 and args[0] == "--compaction":
        meta = read_meta(args[1])
        if meta.get("harness") != "claude":
            return unknown("unsupported harness", "not_read")
        if meta.get("remote_host"):
            return unknown("unsupported remote task")
        return local_observation(meta, compaction=True)
    if len(args) == 2 and args[0] == "--remote-self":
        task_id = args[1]
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", task_id):
            return unknown("invalid secondmate id")
        home = Path(os.environ["FM_HOME"])
        if (home / ".fm-secondmate-home").read_text().strip() != task_id:
            return unknown("secondmate identity mismatch")
        meta = read_meta(home / "state" / "parent-route" / (task_id + ".meta"))
        if meta.get("kind") != "secondmate" or meta.get("home") != str(home):
            return unknown("secondmate metadata mismatch")
        return local_observation(meta)
    if len(args) != 1:
        return unknown("expected task metadata")
    meta = read_meta(args[0])
    if meta.get("harness") not in ("claude", "pi", "pi-signed"):
        return unknown("unsupported harness", "not_read")
    if not meta.get("remote_host"):
        return local_observation(meta)
    if meta.get("kind") != "secondmate":
        return unknown("unsupported remote task")
    task_id = Path(args[0]).stem
    command = str(Path(__file__).with_name("fm-on.sh"))
    try:
        result = subprocess.run([command, task_id, "fm-context-size.sh", "--remote-self", task_id],
                                capture_output=True, text=True, check=True)
        row = json.loads(result.stdout)
        if not isinstance(row, dict) or row.get("status") not in ("read", "unknown", "not_read"):
            return unknown("invalid remote conversation observation")
        return row
    except (subprocess.CalledProcessError, ValueError):
        return unknown("remote conversation read unavailable")


if __name__ == "__main__":
    try:
        observation = observe(sys.argv[1:])
    except (OSError, ValueError, KeyError):
        observation = unknown("conversation read unavailable")
    print(json.dumps(observation, allow_nan=False))
