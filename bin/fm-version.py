#!/usr/bin/env python3
"""fm-version: give one firstmate home one exact version.

bin/fm-version.sh is the command and its header owns the operator contract
(commands, the record, the try-gate, what a killed command does). This file is
its implementation, kept in Python because the record is JSON and the moves
are a small state machine; it is only ever run through bin/fm-version.sh.

Everything a home could have broken is avoided: the command runs from a clone
of its own, and every helper it runs is that clone's (fm-mate-status.sh look,
fm-secondmate-restart.sh, fm-spawn.sh, fm-inbox.sh, fm-on.sh), with FM_HOME set
to main's home and FM_ROOT_OVERRIDE to main's code root. The one exception is
a home's own fm-procevent-when.sh, which owns that home's watches.
"""

import calendar
import json
import os
import shutil
import signal
import subprocess
import sys
import time

CLONE = os.path.realpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
BIN = os.path.join(CLONE, "bin")
RECORD_SCHEMA = "fm-versions.v1"
DAY = 86400
HOUR = 3600
GAP = 300  # a reading at least every five minutes

TEST = os.environ.get("FM_TEST_SEAM") == "1"


def seam(name, default):
    """A test-only override, read only under FM_TEST_SEAM=1."""
    if TEST and os.environ.get(name, "") != "":
        return os.environ[name]
    return default


POLL = float(seam("FM_VERSION_POLL", "15"))
CONFIRM_SECONDS = float(seam("FM_VERSION_CONFIRM_SECONDS", str(35 * 60)))
MAIN_ANSWER_SECONDS = float(seam("FM_VERSION_MAIN_ANSWER_SECONDS", str(30 * 60)))
KILL_AT = seam("FM_VERSION_KILL_AT", "")


def now():
    return int(float(seam("FM_VERSION_NOW", str(time.time()))))


class Refused(Exception):
    pass


def say(msg):
    print(msg, flush=True)


def run(argv, env=None, cwd=None, timeout=None, check=False):
    """Run argv; return (rc, stdout+stderr text)."""
    full_env = dict(os.environ)
    if env:
        full_env.update(env)
    try:
        p = subprocess.run(argv, env=full_env, cwd=cwd, stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           timeout=timeout, text=True, errors="replace")
    except subprocess.TimeoutExpired as e:
        out = e.stdout or ""
        if isinstance(out, bytes):
            out = out.decode("utf-8", "replace")
        return 124, out
    except OSError as e:
        return 127, str(e)
    if check and p.returncode != 0:
        raise Refused("%s failed: %s" % (" ".join(argv[:3]), first_line(p.stdout)))
    return p.returncode, p.stdout


def first_line(text):
    for line in (text or "").splitlines():
        if line.strip():
            return line.strip()
    return ""


def git(path, *args, timeout=120):
    return run(["git", "-C", path] + list(args), timeout=timeout)


def git_out(path, *args):
    rc, out = git(path, *args)
    return out.strip() if rc == 0 else None


def real(path):
    return os.path.realpath(path)


def inside(path, parent):
    path, parent = real(path), real(parent)
    return path == parent or path.startswith(parent.rstrip("/") + "/")


def pid_start(pid):
    """The process start time, or None when the process is gone."""
    try:
        pid = int(pid)
    except (TypeError, ValueError):
        return None
    rc, out = run(["ps", "-p", str(pid), "-o", "lstart="], env={"LC_ALL": "C", "TZ": "UTC0"})
    out = out.strip()
    return out if rc == 0 and out else None


def write_json(path, data):
    tmp = "%s.tmp.%d" % (path, os.getpid())
    with open(tmp, "w") as f:
        json.dump(data, f, indent=2, sort_keys=True)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def kill_point(step):
    """Test seam: end the command at once, as a kill would, after this step."""
    if KILL_AT and KILL_AT == step:
        say("test: killed after %s" % step)
        sys.stdout.flush()
        os._exit(137)


# --------------------------------------------------------------------------
# Main's home, its code root, the registry, and this command's own clone.


class Fleet:
    def __init__(self, home, root):
        if not home or not root:
            raise Refused("name main's home and its code root: --home <main-home> --root <main-code-root>")
        for p, what in ((home, "home"), (root, "code root")):
            if not os.path.isabs(p):
                raise Refused("the %s must be an absolute path: %s" % (what, p))
            if not os.path.isdir(p):
                raise Refused("the %s is not a directory: %s" % (what, p))
        self.home = real(home)
        self.root = real(root)
        top = git_out(self.root, "rev-parse", "--show-toplevel")
        if not top or real(top) != self.root:
            raise Refused("the code root is not the top of a git checkout: %s" % self.root)
        if not os.path.isfile(os.path.join(self.root, "bin", "fm-update.sh")):
            raise Refused("the code root is not a firstmate checkout (no bin/fm-update.sh): %s" % self.root)
        if os.path.exists(os.path.join(self.home, ".fm-secondmate-home")):
            raise Refused("the home is a second mate's home, not main's: %s" % self.home)
        if self.home != self.root and git_out(self.home, "rev-parse", "--show-toplevel") is not None:
            hc = git_out(self.home, "rev-parse", "--path-format=absolute", "--git-common-dir")
            rcd = git_out(self.root, "rev-parse", "--path-format=absolute", "--git-common-dir")
            if not hc or not rcd or real(hc) != real(rcd):
                raise Refused("the home and the code root do not belong together: %s is not a checkout of %s" % (self.home, self.root))
        self.state = os.path.join(self.home, "state")
        if not os.path.isdir(self.state):
            raise Refused("the home has no state/ folder: %s" % self.home)
        self.record_path = os.path.join(self.state, "versions.json")
        self.lock_path = os.path.join(self.state, "versions.lock")
        self.moves_dir = os.path.join(self.state, "versions-moves")
        self.mates = self.read_registry()
        self.check_clone()
        recorded = self.load()
        if recorded is not None and recorded.get("root") and real(recorded["root"]) != self.root:
            raise Refused("the home and the code root do not belong together: the record in %s names the code root %s"
                          % (self.home, recorded["root"]))

    def env(self, extra=None):
        e = {"FM_HOME": self.home, "FM_ROOT_OVERRIDE": self.root}
        e.pop("FM_STATE_OVERRIDE", None)
        if extra:
            e.update(extra)
        return e

    def read_registry(self):
        """Every second mate in main's registry, read with the clone's own parser."""
        reg = os.path.join(self.home, "data", "secondmates.md")
        mates = {}
        if not os.path.isfile(reg):
            return mates
        script = (
            '. "$1/fm-secondmate-registry-lib.sh"\n'
            'while IFS= read -r line || [ -n "$line" ]; do\n'
            '  case "$line" in "- "*) ;; *) continue ;; esac\n'
            '  secondmate_registry_parse_line "$line" || continue\n'
            '  printf "%s\\t%s\\t%s\\t%s\\t%s\\n" "$SECONDMATE_REGISTRY_ID" "$SECONDMATE_REGISTRY_REMOTE" '
            '"$SECONDMATE_REGISTRY_HOME" "$SECONDMATE_REGISTRY_HOST" "$SECONDMATE_REGISTRY_ROOT"\n'
            'done < "$2"\n')
        rc, out = run(["bash", "-c", script, "fm-version", BIN, reg])
        if rc != 0:
            raise Refused("main's registry cannot be read: %s" % first_line(out))
        for line in out.splitlines():
            parts = line.split("\t")
            if len(parts) != 5:
                continue
            mid, remote, mhome, host, mroot = parts
            if remote == "1":
                mates[mid] = {"kind": "remote", "path": mhome, "host": host, "root": mroot}
            else:
                mates[mid] = {"kind": "local", "path": real(mhome) if os.path.isdir(mhome) else mhome}
        return mates

    def check_clone(self):
        if CLONE == self.root or CLONE == self.home:
            raise Refused("run this command from a clone of its own, not from main's home or code root (%s)" % CLONE)
        homes = [self.home, self.root] + [m["path"] for m in self.mates.values() if m["kind"] == "local"]
        for h in homes:
            if os.path.isdir(h) and inside(CLONE, h):
                raise Refused("this command's clone %s is inside the home %s; run it from a clone of its own outside every home" % (CLONE, h))
            if os.path.isdir(h) and inside(h, CLONE):
                raise Refused("the home %s is inside this command's clone %s" % (h, CLONE))

    def ids(self):
        return ["main"] + sorted(m for m in self.mates if self.mates[m]["kind"] == "local") \
            + sorted(m for m in self.mates if self.mates[m]["kind"] == "remote")

    def path_of(self, mate):
        if mate == "main":
            return self.home
        return self.mates[mate]["path"]

    def kind_of(self, mate):
        if mate == "main":
            return "main"
        return self.mates[mate]["kind"]

    def trial_mate(self):
        cfg = os.path.join(self.home, "config", "version-trial-mate")
        if os.path.isfile(cfg):
            with open(cfg) as f:
                v = f.read().strip()
            if v:
                return v
        return "rz"

    # ---- the record -------------------------------------------------------

    def load(self):
        if not os.path.lexists(self.record_path):
            return None
        try:
            with open(self.record_path) as f:
                rec = json.load(f)
        except (OSError, ValueError) as e:
            raise Refused("the version record %s cannot be read (%s); nothing moves until it is fixed" % (self.record_path, e))
        if not isinstance(rec, dict) or rec.get("schema") != RECORD_SCHEMA or not isinstance(rec.get("homes"), dict):
            raise Refused("the version record %s is not a version record; nothing moves until it is fixed" % self.record_path)
        return rec

    def save(self, rec):
        rec["updated"] = now()
        write_json(self.record_path, rec)

    def fresh_record(self):
        """A record from what each home has checked out now."""
        rec = {"schema": RECORD_SCHEMA, "root": self.root, "homes": {}, "move": None, "created": now()}
        for mate in self.ids():
            kind = self.kind_of(mate)
            entry = {"kind": kind, "path": self.path_of(mate), "version": None, "before": None,
                     "history": [], "anyway": []}
            if kind == "remote":
                entry["host"] = self.mates[mate]["host"]
                entry["root"] = self.mates[mate]["root"]
            else:
                head = git_out(entry["path"], "rev-parse", "HEAD") if os.path.isdir(entry["path"]) else None
                if head:
                    entry["version"] = head
                    entry["history"].append({"commit": head, "from": now(), "to": None})
            rec["homes"][mate] = entry
        return rec

    def record_or_new(self):
        rec = self.load()
        if rec is None:
            rec = self.fresh_record()
            self.save(rec)
            say("record: started %s from what each home has checked out" % self.record_path)
        # A mate added to the registry after the record was started.
        changed = False
        for mate in self.ids():
            if mate not in rec["homes"]:
                kind = self.kind_of(mate)
                entry = {"kind": kind, "path": self.path_of(mate), "version": None, "before": None,
                         "history": [], "anyway": []}
                if kind == "remote":
                    entry["host"] = self.mates[mate]["host"]
                    entry["root"] = self.mates[mate]["root"]
                else:
                    head = git_out(entry["path"], "rev-parse", "HEAD") if os.path.isdir(entry["path"]) else None
                    if head:
                        entry["version"] = head
                        entry["history"].append({"commit": head, "from": now(), "to": None})
                rec["homes"][mate] = entry
                changed = True
        if changed:
            self.save(rec)
        return rec

    # ---- the lock ---------------------------------------------------------

    def lock(self):
        owner = "%d %s" % (os.getpid(), pid_start(os.getpid()) or "")
        for _ in range(3):
            try:
                os.mkdir(self.lock_path)
            except FileExistsError:
                held = ""
                try:
                    with open(os.path.join(self.lock_path, "owner")) as f:
                        held = f.read().strip()
                except OSError:
                    pass
                hpid, _, hstart = held.partition(" ")
                if held and pid_start(hpid) and pid_start(hpid) == hstart:
                    raise Refused("another fm-version command is running (pid %s); this one moves nothing" % hpid)
                if not held:
                    # A lock being taken right now has no owner file for a moment.
                    try:
                        age = time.time() - os.stat(self.lock_path).st_mtime
                    except OSError:
                        continue
                    if age < 5:
                        raise Refused("another fm-version command is taking the lock; this one moves nothing")
                stale = "%s.stale.%d" % (self.lock_path, os.getpid())
                try:
                    os.rename(self.lock_path, stale)
                    shutil.rmtree(stale, ignore_errors=True)
                except OSError:
                    pass
                say("lock: the command that held it (%s) is gone; taking it over" % (held or "unknown"))
                continue
            with open(os.path.join(self.lock_path, "owner"), "w") as f:
                f.write(owner + "\n")
            return
        raise Refused("the lock %s could not be taken" % self.lock_path)

    def unlock(self):
        try:
            with open(os.path.join(self.lock_path, "owner")) as f:
                held = f.read().split(" ", 1)[0]
            if held == str(os.getpid()):
                shutil.rmtree(self.lock_path, ignore_errors=True)
        except OSError:
            pass


# --------------------------------------------------------------------------
# Moving one checkout.


def tracked_changes(path):
    rc, out = git(path, "status", "--porcelain", "--untracked-files=no")
    if rc != 0:
        return "git status failed: %s" % first_line(out)
    return out.strip()


def ensure_commit(path, commit, sources):
    if git(path, "cat-file", "-e", commit + "^{commit}")[0] == 0:
        return True
    for src in sources:
        if not src:
            continue
        git(path, "fetch", "--quiet", "--no-tags", src, commit)
        if git(path, "cat-file", "-e", commit + "^{commit}")[0] == 0:
            return True
        git(path, "fetch", "--quiet", "--no-tags", src, "+refs/heads/*:refs/fm-version/import/*")
        if git(path, "cat-file", "-e", commit + "^{commit}")[0] == 0:
            return True
    return False


def held(path, commit, sources):
    """True when a remote branch holds commit: one of the home's own, or one of the
    first source's (main's code root, where a given commit is fetched from). A
    second mate cloned from main's home has main's home's branches as its remote
    branches, so while main's home is still on the old version only main's code
    root (its origin, GitHub) holds the new one."""
    if git_out(path, "branch", "-r", "--contains", commit):
        return True
    src = sources[0] if sources else ""
    return bool(src) and os.path.isdir(src) and bool(git_out(src, "branch", "-r", "--contains", commit))


def require_progress_reader(home, commit):
    """Keep both configured and already-bound builds off readerless versions."""
    config = os.path.join(home, "config", "spec-progress-projects")
    try:
        with open(config, "rb") as f:
            needed = any(line.strip() for line in f)
    except FileNotFoundError:
        needed = False
    except OSError as e:
        raise Refused("cannot read %s: %s" % (config, e)) from e
    if not needed:
        # Conservatively protect any binding in a live task's original brief,
        # even a damaged binding that a modern runner would refuse to read.
        for task in live_workers(home):
            brief = os.path.join(home, "data", task, "brief.md")
            try:
                with open(brief, "rb") as f:
                    needed = any(line.startswith(b"Progress notes:") for line in f)
            except FileNotFoundError:
                continue
            except OSError as e:
                raise Refused("cannot read %s: %s" % (brief, e)) from e
            if needed:
                break
    if needed and git(home, "grep", "-q", "^# fm-version-capability: scoped-progress-notes-v1$",
                      commit, "--", "bin/fm-session-runner-lib.sh")[0] != 0:
        raise Refused("%s lacks the scoped progress notes reader required by %s" % (commit[:12], home))


# The local homes of the fleet this command moves (main's and each local second
# mate's), set once the fleet is read; a reserved build in any of them can name
# the home being moved as its building home.
FLEET_HOMES = []


def reserved_build_reason(home):
    """Why home holds a reserved build (bin/fm-moves.sh "Reserved builds"), or None:
    a live reservation or an acceptance in its own state/moves.json, or a live
    reservation in another local home that names it as the building home. A
    record that cannot be read, in this home or another, counts as one, so
    nothing is assumed away: it is read as bin/fm-moves.sh's read_other reads
    another home's record (version 1, a moves list, and a reservations section
    that is absent or a map of well-formed entries; unknown fields allowed)."""
    def entry_ok(v):
        return (isinstance(v, dict) and num(v.get("rev")) and (v.get("seq") is None or num(v.get("seq")))
                and all(isinstance(v.get(k), str) for k in ("builder", "builder_key", "task", "repo", "state")))

    def num(x):
        return isinstance(x, (int, float)) and not isinstance(x, bool)

    def load(h):
        p = os.path.join(h, "state", "moves.json")
        try:
            with open(p, "rb") as f:
                raw = f.read()
        except FileNotFoundError:
            return {"reservations": {}}
        except OSError as e:
            raise Refused("cannot read %s: %s" % (p, e)) from e
        if not raw.strip():
            return None
        try:
            doc = json.loads(raw)
        except ValueError:
            return None
        if not isinstance(doc, dict) or doc.get("v") != 1 or not isinstance(doc.get("moves"), list):
            return None
        res = doc.get("reservations")
        if res is None:
            doc["reservations"] = {}
        elif not isinstance(res, dict) or not all(entry_ok(v) for v in res.values()):
            return None
        return doc

    def live(doc):
        return [k for k, v in doc["reservations"].items() if v["state"] != "retired"]

    own = load(home)
    if own is None:
        return "%s/state/moves.json cannot be read" % home
    if live(own):
        return "%s reserves %s for another home" % (home, ", ".join(sorted(live(own))))
    acc = own.get("accepts")
    if isinstance(acc, dict) and acc:
        return "%s has accepted %s" % (home, ", ".join(sorted(acc)))
    me = real(os.path.join(home, "state")) if os.path.isdir(os.path.join(home, "state")) else None
    for other in FLEET_HOMES:
        if not os.path.isdir(other) or (me and real(os.path.join(other, "state")) == me) or real(other) == real(home):
            continue
        doc = load(other)
        if doc is None:
            return "%s/state/moves.json cannot be read" % other
        for k, v in doc["reservations"].items():
            if v["state"] == "retired":
                continue
            b = os.path.join(v["builder"], "state")
            if me and os.path.isdir(b) and real(b) == me:
                return "%s reserves %s for %s" % (other, k, home)
    return None


def require_reserved_build_reader(home, commit):
    """Keep a home that holds a reserved build off a version without reserved
    builds: that version would launch the spec without its delivered choices,
    after a Hold, or as a second builder. Retire the reservation (unreserve) or
    drop the acceptance (unaccept) first."""
    if git(home, "grep", "-q", "^# fm-version-capability: reserved-builds-v1$",
           commit, "--", "bin/fm-moves.sh")[0] == 0:
        return
    why = reserved_build_reason(home)
    if why:
        raise Refused("%s lacks reserved builds, and %s; retire the reservation (fm-moves.sh unreserve) or drop the "
                      "acceptance (fm-moves.sh unaccept) first" % (commit[:12], why))


def move_checkout(path, commit, sources):
    """Move one checkout to commit, forward or back, losing nothing; raise Refused otherwise."""
    if not os.path.isdir(path):
        raise Refused("%s is not a directory" % path)
    head = git_out(path, "rev-parse", "HEAD")
    if head is None:
        raise Refused("%s is not a git checkout" % path)
    if head == commit:
        return head
    dirty = tracked_changes(path)
    if dirty:
        raise Refused("%s has a changed tracked file; nothing was moved:\n%s" % (path, dirty))
    if not ensure_commit(path, commit, sources):
        raise Refused("%s cannot get commit %s" % (path, commit))
    require_progress_reader(path, commit)
    require_reserved_build_reader(path, commit)
    branch = git_out(path, "symbolic-ref", "--quiet", "--short", "HEAD")
    if not branch:
        rc, out = git(path, "checkout", "--quiet", "--detach", commit)
        if rc != 0:
            raise Refused("%s could not check out %s: %s" % (path, commit, first_line(out)))
        return head
    if git(path, "merge-base", "--is-ancestor", head, commit)[0] == 0:
        rc, out = git(path, "merge", "--quiet", "--ff-only", commit)
    else:
        if not held(path, head, sources):
            raise Refused("%s is on %s at %s, which no remote branch holds; moving it back would lose that commit"
                          % (path, branch, head[:12]))
        rc, out = git(path, "reset", "--quiet", "--keep", commit)
    if rc != 0:
        raise Refused("%s could not move %s to %s: %s" % (path, branch, commit, first_line(out)))
    return head


# --------------------------------------------------------------------------
# Reading and starting a mate, always with this clone's own helpers.


def look(fleet, home):
    cmd = seam("FM_VERSION_LOOK", "")
    argv = [cmd, home] if cmd else [os.path.join(BIN, "fm-mate-status.sh"), "look", home]
    rc, out = run(argv, env=fleet.env(), timeout=60)
    r = {"state": "unknown", "session": "", "commit": "", "reason": first_line(out)}
    if rc != 0:
        return r
    for line in out.splitlines():
        k, sep, v = line.partition("=")
        if sep:
            r[k] = v
    return r


def restart_mate(fleet, mate):
    cmd = seam("FM_VERSION_RESTART", "")
    argv = [cmd, mate] if cmd else [os.path.join(BIN, "fm-secondmate-restart.sh"), mate]
    return run(argv, env=fleet.env(), timeout=3600)


def start_mate(fleet, mate):
    cmd = seam("FM_VERSION_START", "")
    argv = [cmd, mate] if cmd else [os.path.join(BIN, "fm-spawn.sh"), mate, "--secondmate"]
    return run(argv, env=fleet.env({"FM_SPAWN_NO_GUARD": "1"}), timeout=1800)


def live_workers(home):
    """Task ids with a worker record in a home (state/<id>.meta, not a second mate)."""
    out = []
    state = os.path.join(home, "state")
    try:
        names = sorted(os.listdir(state))
    except OSError:
        return out
    for n in names:
        if not n.endswith(".meta") or n.startswith("."):
            continue
        try:
            with open(os.path.join(state, n)) as f:
                text = f.read()
        except OSError:
            continue
        if "kind=secondmate" in text.splitlines():
            continue
        out.append(n[:-5])
    return out


# --------------------------------------------------------------------------
# Watches: every watch armed before a move is armed after it.


def parse_when_spec(path):
    try:
        with open(path) as f:
            lines = f.read().split("\n")
    except OSError:
        return None
    if not lines or lines[0] != "fm-when-spec-v1":
        return None
    meta, i = {}, 1
    while i < len(lines) and lines[i] != "argv:":
        k, _, v = lines[i].partition("=")
        meta[k] = v
        i += 1
    try:
        cc, ac = int(meta["condition_argc"]), int(meta["action_argc"])
    except (KeyError, ValueError):
        return None
    argv = lines[i + 1:i + 1 + cc + ac]
    if len(argv) != cc + ac:
        return None
    meta["condition"] = argv[:cc]
    meta["action"] = argv[cc:]
    return meta


def snapshot_watches(home, folder):
    src = os.path.join(home, "state", "when")
    dst = os.path.join(folder, "when")
    os.makedirs(dst, exist_ok=True)
    taken = []
    if os.path.isdir(src):
        for n in sorted(os.listdir(src)):
            if n.startswith("when-") and n.endswith(".spec"):
                shutil.copy2(os.path.join(src, n), os.path.join(dst, n))
                taken.append(n[:-5])
    return taken


def result_status(home, sid, since):
    """The status of a captured result for sid written at or after since, or None."""
    inbox = os.path.join(home, "state", "procevent-inbox")
    found = None
    try:
        names = sorted(os.listdir(inbox))
    except OSError:
        return None
    for n in names:
        if not (n.startswith(sid + ".") and n.endswith(".result")):
            continue
        p = os.path.join(inbox, n)
        try:
            if os.stat(p).st_mtime < since - 1:
                continue
            with open(p) as f:
                for line in f:
                    if line.startswith("status:"):
                        found = line.split(":", 1)[1].strip()
                        break
        except OSError:
            continue
    return found


def after_checkout(home):
    """Test seam: run a command between the checkout and the rebind (a watch coming due)."""
    hook = seam("FM_VERSION_AFTER_CHECKOUT", "")
    if hook:
        run([hook, home], timeout=120)


def restore_watches(fleet, mate, home, folder, since):
    """Rebind with the home's own copy, then arm again any watch the move broke."""
    when = os.path.join(home, "bin", "fm-procevent-when.sh")
    env = {"FM_HOME": home, "FM_ROOT_OVERRIDE": home}
    if os.access(when, os.X_OK):
        rc, out = run([when, "rebind-all"], env=env, timeout=300)
        if rc != 0:
            say("watches: %s rebind-all said: %s" % (mate, first_line(out)))
    snap = os.path.join(folder, "when")
    if not os.path.isdir(snap):
        return
    for n in sorted(os.listdir(snap)):
        if not n.endswith(".spec"):
            continue
        sid = n[:-5]
        live = os.path.join(home, "state", "when", n)
        if os.path.exists(live):
            now_spec = parse_when_spec(live)
            act = (now_spec or {}).get("action") or [""]
            if now_spec is None or os.access(act[0], os.X_OK):
                continue
            hand_over(mate, home, sid, now_spec, "its action %s is not in this version" % act[0])
            continue
        status = result_status(home, sid, since)
        if status and status != "rejected":
            continue  # it came due and its action ran, or ended on its own
        spec = parse_when_spec(os.path.join(snap, n))
        if status is None and spec is None:
            continue
        again = False
        if spec is not None and os.access(when, os.X_OK):
            name = sid[len("when-"):]
            left = int(spec.get("deadline", "604800")) - (now() - int(spec.get("armed", now())))
            argv = [when, "arm", name + "-again" if status == "rejected" else name]
            if len(argv[2]) > 59:
                argv[2] = name[:53] + "-again"
            argv += ["--interval", spec.get("interval", "60"), "--stable", spec.get("stable", "2"),
                     "--deadline", str(max(1, left)),
                     "--condition-timeout", spec.get("condition_timeout", "60"),
                     "--action-timeout", spec.get("action_timeout", "1800"),
                     "--error-budget", spec.get("error_budget", "3"),
                     "--condition"] + spec["condition"] + ["--action"] + spec["action"]
            rc, out = run(argv, env=env, timeout=120)
            if rc == 0:
                again = True
                say("watches: %s armed again on %s after the move (%s)" % (sid, mate, argv[2]))
            else:
                say("watches: %s could not be armed again on %s: %s" % (sid, mate, first_line(out)))
        if not again:
            hand_over(mate, home, sid, spec, "it could not be armed again")


def hand_over(mate, home, sid, spec, why):
    """Give the mate a watch firstmate cannot keep, as a note through the home's own inbox."""
    body = ("Firstmate moved this home to a new version and the watch %s could not be armed again: %s. "
            "Arm it again by hand if it is still wanted." % (sid, why))
    if spec is not None:
        body += " Condition: %s. Action: %s." % (" ".join(spec["condition"]), " ".join(spec["action"]))
    inbox = os.path.join(home, "bin", "fm-inbox.sh")
    rc, out = run([inbox, "note", "--", body], env={"FM_HOME": home, "FM_ROOT_OVERRIDE": home}, timeout=60)
    say("watches: %s handed to %s as a note%s" % (sid, mate, "" if rc == 0 else " (the note failed: %s)" % first_line(out)))


# --------------------------------------------------------------------------
# check: has a version worked on the trial mate for an hour?


def read_readings(home):
    path = os.path.join(home, "state", "mate-status", "readings.log")
    rows = []
    try:
        with open(path) as f:
            for line in f:
                p = line.rstrip("\n").split("\t")
                if len(p) < 5:
                    continue
                try:
                    t = int(p[0])
                except ValueError:
                    continue
                rows.append({"t": t, "state": p[1], "session": p[2], "commit": p[3],
                             "away": p[4] == "away=1", "ready": p[5][6:] if len(p) > 5 else ""})
    except OSError:
        return None
    rows.sort(key=lambda r: r["t"])
    return rows


def iso_epoch(v):
    if v is None:
        return None
    if isinstance(v, (int, float)):
        return int(v)
    s = str(v)
    if s.isdigit():
        return int(s)
    try:
        return calendar.timegm(time.strptime(s, "%Y-%m-%dT%H:%M:%SZ"))
    except ValueError:
        return None


def bridge_note_answered(fleet, home, start, end):
    argv = [os.path.join(BIN, "fm-inbox.sh"), "receipts", "--all-pending", "--all-handled", "--all-replies"]
    rc, out = run(argv, env={"FM_HOME": home}, timeout=60)
    if rc != 0:
        return None
    try:
        data = json.loads(out.strip().splitlines()[-1])
    except (ValueError, IndexError):
        return None
    for group in ("pending", "handled"):
        for n in data.get(group, []):
            if not str(n.get("request_id") or "").startswith("bridge-"):
                continue
            at = iso_epoch(n.get("at"))
            rep = n.get("reply") or {}
            rat = iso_epoch(rep.get("at"))
            if at is not None and rat is not None and start <= at <= end and start <= rat <= end:
                return n.get("id")
    return False


def ledger_rows(home):
    rows = []
    try:
        with open(os.path.join(home, "state", "fleet-ledger.jsonl")) as f:
            for line in f:
                try:
                    r = json.loads(line)
                except ValueError:
                    continue
                if isinstance(r, dict):
                    rows.append(r)
    except OSError:
        return None
    return rows


def status_lines(home, task):
    try:
        with open(os.path.join(home, "state", task + ".status")) as f:
            return f.read().splitlines()
    except OSError:
        return []


def stamp(line):
    i = line.find("[at=")
    if i < 0:
        return None
    j = line.find("]", i)
    v = line[i + 4:j]
    return int(v) if v.isdigit() else None


def worker_events(home):
    """{task: {"start": t, "done": t}} from the fleet ledger and live status logs."""
    tasks = {}
    rows = ledger_rows(home) or []
    for r in rows:
        task, ev = r.get("task"), r.get("event")
        at = r.get("at") if r.get("at") is not None else r.get("ts")
        if not task or not isinstance(at, (int, float)):
            continue
        if ev == "task.dispatched":
            if r.get("kind") == "secondmate":
                continue
            tasks.setdefault(task, {}).setdefault("start", int(at))
        elif (ev == "task.status" and r.get("state") == "done") or ev == "task.cleaned_up":
            tasks.setdefault(task, {}).setdefault("done", int(at))
    state = os.path.join(home, "state")
    try:
        names = os.listdir(state)
    except OSError:
        names = []
    for n in names:
        if not n.endswith(".status") or n.startswith("."):
            continue
        task = n[:-7]
        lines = status_lines(home, task)
        if not lines:
            continue
        t0 = stamp(lines[0])
        if t0 is not None:
            tasks.setdefault(task, {}).setdefault("start", t0)
        for line in lines:
            if line.startswith("done"):
                t = stamp(line)
                if t is not None:
                    tasks.setdefault(task, {}).setdefault("done", t)
    return tasks


def allowance_spent(home, start, end):
    for r in ledger_rows(home) or []:
        at = r.get("at") if r.get("at") is not None else r.get("ts")
        if not isinstance(at, (int, float)) or not start <= at <= end:
            continue
        text = " ".join(str(r.get(k) or "") for k in ("text", "on", "key")).lower()
        if "usage limit" in text or "allowance" in text or "rate limit" in text:
            return True
    return False


def check(fleet, rec, mate, commit):
    """passed, failed or cant-tell, and why."""
    home = fleet.path_of(mate)
    entry = rec["homes"].get(mate) if rec else None
    given_at = None
    if entry:
        for h in entry.get("history", []):
            if h.get("commit") == commit:
                given_at = h.get("from")
    rows = read_readings(home)
    if rows is None:
        return "cant-tell", "%s has no readings log (is its status job installed?)" % mate
    rows = [r for r in rows if r["commit"] == commit and (given_at is None or r["t"] >= given_at - 60)]
    if not rows:
        return "cant-tell", "%s has no readings on %s" % (mate, commit[:12])
    bad = [r for r in rows if r["state"] in ("down", "not-listening")]
    if bad:
        return "failed", "%s read %s on %s at %s" % (mate, bad[0]["state"], commit[:12], bad[0]["t"])
    # The latest run of working readings in one session with no gap over five minutes.
    best, run_rows, why = None, [], []
    for r in rows:
        ok = r["state"] == "working" and not r["away"]
        if run_rows and (not ok or r["session"] != run_rows[-1]["session"] or r["t"] - run_rows[-1]["t"] > GAP):
            if r["away"]:
                why.append("away mode at %s" % r["t"])
            elif ok and r["t"] - run_rows[-1]["t"] > GAP:
                why.append("a gap in the readings from %s to %s" % (run_rows[-1]["t"], r["t"]))
            if run_rows[-1]["t"] - run_rows[0]["t"] >= HOUR:
                best = list(run_rows)
            run_rows = []
        if ok:
            run_rows.append(r)
        elif r["away"]:
            if "away mode at %s" % r["t"] not in why:
                why.append("away mode at %s" % r["t"])
    if run_rows and run_rows[-1]["t"] - run_rows[0]["t"] >= HOUR:
        best = list(run_rows)
    if best is None:
        longest = max((r["t"] for r in rows), default=0)
        msg = "no hour of working readings in one session on %s yet" % commit[:12]
        if why:
            msg += " (%s)" % "; ".join(why[-3:])
        return "cant-tell", msg + "; last reading at %s" % longest
    start, end = best[0]["t"], best[-1]["t"]
    if allowance_spent(home, start, end):
        return "cant-tell", "%s's usage allowance ran out in that hour" % mate
    answered = bridge_note_answered(fleet, home, start, end)
    if answered is None:
        return "cant-tell", "%s's inbox could not be read" % mate
    if answered is False:
        return "cant-tell", "no note main sent through the Bridge was answered between %s and %s" % (start, end)
    events = worker_events(home)
    done_in = [t for t, e in events.items() if e.get("start") is not None and e.get("done") is not None
               and start <= e["start"] <= end and start <= e["done"] <= end]
    if not done_in:
        return "cant-tell", ("no worker started and finished between %s and %s; where no build is due, "
                             "ask %s for one small read-only job" % (start, end, mate))
    move = (entry or {}).get("last_move") or {}
    if move.get("to") == commit:
        lost = []
        for t in move.get("workers", []):
            if os.path.exists(os.path.join(home, "state", t + ".meta")):
                continue
            if events.get(t, {}).get("done") is not None:
                continue
            lost.append(t)
        if lost:
            return "failed", "worker(s) from before the move neither there nor finished: %s" % ", ".join(lost)
    return "passed", ("one hour working in session %s from %s to %s; note %s answered; worker %s started and finished"
                      % (best[0]["session"], start, end, answered, done_in[0]))


# --------------------------------------------------------------------------
# The try-gate.


def ran_before(entry, commit):
    return any(h.get("commit") == commit for h in entry.get("history", []))


def try_gate(fleet, rec, mate, commit):
    """None when allowed, else why not."""
    entry = rec["homes"][mate]
    trial = fleet.trial_mate()
    if ran_before(entry, commit):
        return None
    if mate == trial:
        return None
    if mate != "main":
        if trial not in rec["homes"]:
            return "%s needs check on %s first, and %s is not in main's registry" % (mate, trial, trial)
        result, why = check(fleet, rec, trial, commit)
        if result != "passed":
            return "%s needs check %s %s to pass first: %s (%s)" % (mate, trial, commit[:12], result, why)
        return None
    missing = []
    for m in fleet.ids():
        if fleet.kind_of(m) != "local":
            continue
        e = rec["homes"].get(m, {})
        head = git_out(fleet.path_of(m), "rev-parse", "HEAD")
        if e.get("version") != commit or head != commit:
            missing.append("%s is not on it" % m)
            continue
        st = look(fleet, fleet.path_of(m))
        if st.get("state") != "working":
            missing.append("%s is %s" % (m, st.get("state")))
    if missing:
        return "main needs every local second mate on %s and working first: %s" % (commit[:12], "; ".join(missing))
    return None


# --------------------------------------------------------------------------
# give and back.


def full_commit(fleet, commit):
    c = git_out(fleet.root, "rev-parse", "--verify", "--quiet", commit + "^{commit}")
    if c is None:
        git(fleet.root, "fetch", "--quiet", "--no-tags", "origin")
        c = git_out(fleet.root, "rev-parse", "--verify", "--quiet", commit + "^{commit}")
    if c is None:
        raise Refused("%s is not a commit main's code root has" % commit)
    if len(commit) != 40 or c != commit:
        raise Refused("name the exact commit by its full id (%s is %s)" % (commit, c))
    return c


def set_step(fleet, rec, step):
    rec["move"]["step"] = step
    rec["move"]["steps"].append([step, now()])
    fleet.save(rec)
    kill_point(step)


def confirm(fleet, mate, home, commit, before_session):
    """Wait for a fresh session on commit that is working; True, or (False, why)."""
    deadline = time.time() + CONFIRM_SECONDS
    last = None
    while True:
        st = look(fleet, home)
        last = st
        s = st.get("state")
        if s == "working" and st.get("commit") == commit and st.get("session") \
                and st.get("session") != before_session and st.get("owner_changed", "0") != "1":
            return True, "%s is working on %s in session %s" % (mate, commit[:12], st.get("session"))
        if s in ("down", "not-listening") and st.get("commit") == commit:
            return False, "%s is %s on %s: %s" % (mate, s, commit[:12], st.get("reason", ""))
        if time.time() >= deadline:
            return False, "%s was not seen working on %s within %ds (last read %s)" % (
                mate, commit[:12], CONFIRM_SECONDS, (last or {}).get("state"))
        time.sleep(POLL)


def bring_up(fleet, mate, was_down):
    if was_down:
        rc, out = start_mate(fleet, mate)
        say("start: %s %s" % (mate, "started" if rc == 0 else "start failed: %s" % first_line(out)))
    else:
        rc, out = restart_mate(fleet, mate)
        say("restart: %s %s" % (mate, "restarted" if rc == 0 else "restart said: %s" % first_line(out)))
        if rc != 0:
            st = look(fleet, fleet.path_of(mate))
            if st.get("state") == "down":
                rc2, out2 = start_mate(fleet, mate)
                say("start: %s %s" % (mate, "started" if rc2 == 0 else "start failed: %s" % first_line(out2)))
    return rc


def write_no_mate(fleet, mate, home, frm, to, why, refused=None):
    """Tell main and the Bridge there is no running mate, through the status file."""
    if refused:
        reason = ("No %s is running: firstmate tried version %s, which did not come up (%s), and %s. "
                  "It is left on %s; main must start it by hand." % (mate, to[:12], why, refused, to[:12]))
    else:
        reason = ("No %s is running: firstmate tried version %s, then put back %s, and neither came up (%s). "
                  "Main must start it by hand." % (mate, to[:12], frm[:12], why))
    path = os.path.join(home, "state", "bridge-status.json")
    data = {"version": 1, "mate": mate, "written_at": now(), "commit": to if refused else frm,
            "start": {"state": "down", "since": now(), "reason": reason}, "conversation": None}
    try:
        if os.path.isfile(path) and not os.path.islink(path):
            with open(path) as f:
                old = json.load(f)
            if isinstance(old, dict) and isinstance(old.get("start"), dict):
                old["start"].update({"state": "down", "since": now(), "reason": reason})
                old["written_at"] = now()
                data = old
        write_json(path, data)
    except (OSError, ValueError):
        pass
    say("no mate: " + reason)


def drop_move(fleet, rec):
    """A move refused before anything moved is no move: clear it, so it holds nothing up."""
    mv = rec["move"]
    say("record: the move of %s to %s is cleared; nothing was moved" % (mv["mate"], mv["to"][:12]))
    rec["move"] = None
    fleet.save(rec)


def finish(fleet, rec, mate, commit, frm):
    entry = rec["homes"][mate]
    t = now()
    for h in entry["history"]:
        if h.get("to") is None:
            h["to"] = t
    entry["history"].append({"commit": commit, "from": t, "to": None})
    if frm != commit:
        entry["before"] = frm
    entry["version"] = commit
    mv = rec["move"]
    if mv.get("anyway"):
        entry.setdefault("anyway", []).append({"commit": commit, "reason": mv["anyway"], "at": t})
    entry["last_move"] = {"to": commit, "from": frm, "at": t, "workers": mv.get("workers", [])}
    rec["move"] = None
    fleet.save(rec)


def give(fleet, mate, commit, anyway=None, is_back=False):
    rec = fleet.record_or_new()
    if mate not in rec["homes"]:
        raise Refused("%s is not main or a second mate in main's registry" % mate)
    kind = fleet.kind_of(mate)
    if kind == "remote":
        raise Refused("%s is a remote mate; it gets a version through `pass`" % mate)
    mv = rec.get("move")
    if mv:
        if mv["mate"] == mate and mv["to"] == commit:
            say("resume: a move of %s to %s was under way (step %s); going on from what is really there"
                % (mate, commit[:12], mv["step"]))
            return resume(fleet, rec)
        raise Refused("a move of %s to %s is under way (step %s); run `fm-version.sh resume` to finish it first"
                      % (mv["mate"], mv["to"][:12], mv["step"]))
    commit = full_commit(fleet, commit)
    entry = rec["homes"][mate]
    home = fleet.path_of(mate)
    head = git_out(home, "rev-parse", "HEAD")
    if head is None:
        raise Refused("%s's home %s is not a git checkout" % (mate, home))
    dirty = tracked_changes(home)
    if dirty:
        raise Refused("%s has a changed tracked file; nothing was moved:\n%s" % (home, dirty))
    if not anyway:
        why = try_gate(fleet, rec, mate, commit)
        if why:
            raise Refused("%s; or pass --anyway \"<reason>\"" % why)
    elif ran_before(entry, commit) is False:
        say("anyway: %s gets %s without the check: %s" % (mate, commit[:12], anyway))
    before = look(fleet, home) if kind != "main" else {}
    folder = os.path.join(fleet.moves_dir, "%d-%s" % (now(), mate))
    os.makedirs(folder, exist_ok=True)
    rec["move"] = {"mate": mate, "from": head, "to": commit, "step": "checked", "steps": [["checked", now()]],
                   "started": now(), "pid": os.getpid(), "anyway": anyway, "back": is_back,
                   "session": before.get("session", ""), "was_down": before.get("state") == "down",
                   "workers": live_workers(home), "folder": folder}
    fleet.save(rec)
    kill_point("checked")
    snapshot_watches(home, folder)
    set_step(fleet, rec, "snapshotted")
    return resume(fleet, rec)


def resume(fleet, rec):
    mv = rec["move"]
    mate, frm, to = mv["mate"], mv["from"], mv["to"]
    home = fleet.path_of(mate)
    sources = [fleet.root, fleet.home]
    if fleet.kind_of(mate) == "main":
        return resume_main(fleet, rec)
    putting_back = mv["step"].startswith("put-back")
    target = frm if putting_back else to
    head = git_out(home, "rev-parse", "HEAD")
    if head not in (frm, to):
        raise Refused("%s is at %s, which is neither %s nor %s; nothing was done, and the move stays recorded for main"
                      % (mate, head, frm[:12], to[:12]))
    if mv["step"] in ("checked",):
        snapshot_watches(home, mv["folder"])
        set_step(fleet, rec, "snapshotted")
    if head != target:
        try:
            move_checkout(home, target, sources)
        except Refused as e:
            if git_out(home, "rev-parse", "HEAD") != head:
                raise
            if not putting_back:
                drop_move(fleet, rec)
                raise
            why = "putting it back on %s was refused: %s" % (frm[:12], e)
            say("refused: " + why)
            write_no_mate(fleet, mate, home, frm, to, mv.get("why", ""), refused=why)
            rec["move"]["step"] = "no-mate"
            fleet.save(rec)
            return 4
        say("moved: %s %s..%s" % (mate, head[:12], target[:12]))
        after_checkout(home)
        restore_watches(fleet, mate, home, mv["folder"], mv["started"])
        set_step(fleet, rec, "put-back-moved" if putting_back else "moved")
    elif mv["step"] in ("snapshotted",):
        restore_watches(fleet, mate, home, mv["folder"], mv["started"])
        set_step(fleet, rec, "moved")
    elif mv["step"] in ("put-back",):
        restore_watches(fleet, mate, home, mv["folder"], mv["started"])
        set_step(fleet, rec, "put-back-moved")
    started_steps = ("restarted", "put-back-restarted")
    if mv["step"] not in started_steps:
        st = look(fleet, home)
        fresh = st.get("state") == "working" and st.get("commit") == target and st.get("session") \
            and st.get("session") != mv.get("session")
        if not fresh:
            bring_up(fleet, mate, mv.get("was_down") or st.get("state") == "down")
        set_step(fleet, rec, "put-back-restarted" if putting_back else "restarted")
    ok, why = confirm(fleet, mate, home, target, mv.get("session"))
    if putting_back:
        if ok:
            msg = "put back: %s is running %s again; %s did not come up (%s)" % (
                mate, frm[:12], to[:12], mv.get("why", ""))
            say(msg)
            mv["why"] = mv.get("why", "")
            finish(fleet, rec, mate, frm, frm)
            return 3
        write_no_mate(fleet, mate, home, frm, to, why)
        rec["move"]["step"] = "no-mate"
        fleet.save(rec)
        return 4
    if ok:
        say("given: " + why)
        finish(fleet, rec, mate, to, frm)
        return 0
    say("not up: %s; putting %s back on %s" % (why, mate, frm[:12]))
    mv["why"] = why
    mv["session"] = look(fleet, home).get("session", mv.get("session"))
    set_step(fleet, rec, "put-back")
    return resume(fleet, rec)


# --------------------------------------------------------------------------
# Main's home: moved, never restarted; main must read its instructions again
# and answer a note sent through the Bridge.


LAUNCH_PATHS = ["bin/fm-claude-main.sh", ".claude/settings.json", ".claude/hooks"]


def main_answered(fleet, since):
    argv = [os.path.join(BIN, "fm-inbox.sh"), "receipts", "--all-pending", "--all-handled", "--all-replies"]
    rc, out = run(argv, env={"FM_HOME": fleet.home}, timeout=60)
    if rc != 0:
        return None
    try:
        data = json.loads(out.strip().splitlines()[-1])
    except (ValueError, IndexError):
        return None
    for group in ("pending", "handled"):
        for n in data.get(group, []):
            if not str(n.get("request_id") or "").startswith("bridge-"):
                continue
            at = iso_epoch(n.get("at"))
            rep = n.get("reply") or {}
            if at is not None and at >= since and iso_epoch(rep.get("at")) is not None:
                return n.get("id")
    return None


def resume_main(fleet, rec):
    mv = rec["move"]
    frm, to = mv["from"], mv["to"]
    home = fleet.home
    putting_back = mv["step"].startswith("put-back")
    target = frm if putting_back else to
    head = git_out(home, "rev-parse", "HEAD")
    if head not in (frm, to):
        raise Refused("main's home is at %s, which is neither %s nor %s; nothing was done" % (head, frm[:12], to[:12]))
    if head != target:
        if not putting_back:
            rc, changed = git(home, "diff", "--name-only", frm, to, "--", *LAUNCH_PATHS)
            if rc == 0 and changed.strip():
                say("note: this version changes how main is launched (%s); that takes effect when main is next "
                    "started by hand" % ", ".join(changed.split()))
        try:
            move_checkout(home, target, [fleet.root])
        except Refused:
            if not putting_back and git_out(home, "rev-parse", "HEAD") == head:
                drop_move(fleet, rec)
            raise
        say("moved: main %s..%s" % (head[:12], target[:12]))
        after_checkout(home)
        restore_watches(fleet, "main", home, mv["folder"], mv["started"])
        set_step(fleet, rec, "put-back-moved" if putting_back else "moved")
    if putting_back:
        say("put back: main's home is on %s again; main must read its instructions again" % frm[:12])
        finish(fleet, rec, "main", frm, frm)
        return 3
    if mv["step"] != "waiting-for-main":
        mv["asked"] = now()
        set_step(fleet, rec, "waiting-for-main")
    say("main: read your instructions again (AGENTS.md) now, then answer a note sent through the Bridge; "
        "this command waits up to %ds for that answer" % MAIN_ANSWER_SECONDS)
    deadline = time.time() + MAIN_ANSWER_SECONDS
    while True:
        nid = main_answered(fleet, mv.get("asked", mv["started"]))
        if nid:
            say("given: main answered the Bridge note %s on %s" % (nid, to[:12]))
            finish(fleet, rec, "main", to, frm)
            return 0
        if time.time() >= deadline:
            break
        time.sleep(POLL)
    mv["why"] = "main did not answer a Bridge note within %ds" % MAIN_ANSWER_SECONDS
    say("not up: %s; putting main's home back on %s" % (mv["why"], frm[:12]))
    set_step(fleet, rec, "put-back")
    return resume_main(fleet, rec)


# --------------------------------------------------------------------------
# status, pass, advance-self.


def status(fleet):
    rec = fleet.load()
    if rec is None:
        say("no version record in %s: every home moves as before this command (fm-update.sh)" % fleet.home)
        return 0
    trial = fleet.trial_mate()
    for mate in fleet.ids():
        e = rec["homes"].get(mate)
        if not e:
            say("%s: not in the record yet" % mate)
            continue
        line = "%s (%s): version %s, before %s" % (mate, e["kind"], (e.get("version") or "unknown")[:12],
                                                    (e.get("before") or "none")[:12])
        if e["kind"] != "remote" and os.path.isdir(e["path"]):
            head = git_out(e["path"], "rev-parse", "HEAD")
            if head and head != e.get("version"):
                line += "; checked out %s, not the recorded version" % head[:12]
        say(line)
    mv = rec.get("move")
    if mv:
        say("move under way: %s %s..%s, step %s since %s" % (mv["mate"], mv["from"][:12], mv["to"][:12],
                                                             mv["step"], mv["steps"][-1][1]))
    else:
        say("move under way: none")
    te = rec["homes"].get(trial)
    if te and te.get("version"):
        result, why = check(fleet, rec, trial, te["version"])
        say("check %s %s: %s - %s" % (trial, te["version"][:12], result, why))
    head = git_out(CLONE, "rev-parse", "HEAD")
    say("this command's clone: %s at %s, %s" % (CLONE, (head or "unknown")[:12],
                                               "run by every home for a day" if head and day_everywhere(fleet, rec, head)
                                               else "not yet run by every home for a day"))
    return 0


def day_everywhere(fleet, rec, commit):
    for mate in fleet.ids():
        if fleet.kind_of(mate) == "remote":
            continue
        e = rec["homes"].get(mate, {})
        ok = False
        for h in e.get("history", []):
            if h.get("commit") == commit and ((h.get("to") or now()) - h.get("from", now())) >= DAY:
                ok = True
        if not ok:
            return False
    return True


def advance_self(fleet, commit):
    rec = fleet.load()
    commit = full_commit(fleet, commit)
    if rec is not None and not day_everywhere(fleet, rec, commit):
        raise Refused("this command's clone moves to %s only after every local home has run it for a day" % commit[:12])
    move_checkout(CLONE, commit, [fleet.root])
    say("this command's clone is on %s" % commit[:12])
    return 0


def remote_on(fleet, mate, *args):
    cmd = seam("FM_VERSION_ON", "")
    argv = ([cmd] if cmd else [os.path.join(BIN, "fm-on.sh")]) + [mate] + list(args)
    return run(argv, env=fleet.env(), timeout=1800)


def do_pass(fleet, commit):
    rec = fleet.record_or_new()
    if rec.get("move"):
        raise Refused("a move of %s is under way; finish it first" % rec["move"]["mate"])
    commit = full_commit(fleet, commit)
    missing = []
    for mate in fleet.ids():
        if fleet.kind_of(mate) == "remote":
            continue
        e = rec["homes"][mate]
        head = git_out(fleet.path_of(mate), "rev-parse", "HEAD")
        if e.get("version") != commit or head != commit:
            missing.append(mate)
    if missing:
        raise Refused("pass needs every local home on %s first; not yet: %s" % (commit[:12], ", ".join(missing)))
    rc, out = git(fleet.root, "push", "--quiet", "origin", "%s:refs/heads/live" % commit)
    if rc != 0:
        raise Refused("live could not be moved to %s (it only moves forward): %s" % (commit[:12], first_line(out)))
    say("live: moved to %s" % commit[:12])
    worst = 0
    for mate in fleet.ids():
        if fleet.kind_of(mate) != "remote":
            continue
        rc, out = remote_on(fleet, mate, "fm-remote-secondmate-control.sh", "give-version", mate, commit)
        last = (out.strip().splitlines() or [""])[-1]
        via = "give-version"
        if rc != 0 and "unknown command" in out:
            via = "update (an older copy on the host)"
            rc, out = remote_on(fleet, mate, "fm-remote-secondmate-control.sh", "update", mate)
            last = (out.strip().splitlines() or [""])[-1]
        got = None
        for word in ("given:", "synced:", "current:"):
            if last.startswith(word):
                got = last[len(word):].strip().split()[0] if last[len(word):].strip() else ""
        if rc != 0 or got != commit:
            say("bliss: %s not given %s through %s: %s" % (mate, commit[:12], via, first_line(out) or last))
            worst = 3
            continue
        rcr, outr = restart_mate(fleet, mate)
        say("given: %s on %s through %s; restart %s" % (mate, commit[:12], via,
                                                        "done" if rcr == 0 else "said: %s" % first_line(outr)))
        e = rec["homes"][mate]
        t = now()
        for h in e["history"]:
            if h.get("to") is None:
                h["to"] = t
        if e.get("version") and e["version"] != commit:
            e["before"] = e["version"]
        e["version"] = commit
        e["history"].append({"commit": commit, "from": t, "to": None})
        fleet.save(rec)
        if rcr != 0:
            worst = 3
    return worst


def init(fleet):
    rec = fleet.load()
    if rec is not None:
        say("record: already present at %s" % fleet.record_path)
        return 0
    fleet.record_or_new()
    return status(fleet)


# --------------------------------------------------------------------------


def main(argv):
    if argv[:1] == ["_move"] and len(argv) >= 3:
        # Internal: one checkout moved with this command's move rule, for a
        # remote host's give-version (bin/fm-remote-secondmate-control.sh).
        try:
            frm = move_checkout(argv[1], argv[2], argv[3:])
        except Refused as e:
            print("refused: %s" % e, file=sys.stderr)
            return 1
        say("moved: %s %s..%s" % (argv[1], (frm or "")[:12], argv[2][:12]))
        return 0
    home = root = None
    args = []
    i = 0
    while i < len(argv):
        a = argv[i]
        if a in ("--home", "--root") and i + 1 < len(argv):
            if a == "--home":
                home = argv[i + 1]
            else:
                root = argv[i + 1]
            i += 2
            continue
        args.append(a)
        i += 1
    if not args:
        print("usage: fm-version.sh --home <main-home> --root <main-code-root> <command> ...", file=sys.stderr)
        return 2
    cmd, rest = args[0], args[1:]
    anyway = None
    if "--anyway" in rest:
        j = rest.index("--anyway")
        if j + 1 >= len(rest) or not rest[j + 1].strip():
            print("error: --anyway needs a reason", file=sys.stderr)
            return 2
        anyway = rest[j + 1]
        rest = rest[:j] + rest[j + 2:]
    try:
        fleet = Fleet(home, root)
        FLEET_HOMES[:] = [fleet.home] + [m["path"] for m in fleet.mates.values() if m["kind"] == "local"]
        if cmd == "status" and not rest:
            return status(fleet)
        locked = cmd in ("init", "give", "back", "resume", "pass", "advance-self")
        if not locked and cmd != "check":
            print("error: unknown command or arguments: %s" % " ".join(args), file=sys.stderr)
            return 2
        if cmd == "check":
            if len(rest) != 2:
                print("usage: fm-version.sh ... check <mate> <commit>", file=sys.stderr)
                return 2
            rec = fleet.load()
            c = full_commit(fleet, rest[1])
            result, why = check(fleet, rec, rest[0], c)
            say("%s: %s" % (result.replace("cant-tell", "can't tell"), why))
            return {"passed": 0, "failed": 1}.get(result, 3)
        fleet.lock()
        signal.signal(signal.SIGTERM, lambda *_: (_ for _ in ()).throw(KeyboardInterrupt()))
        try:
            if cmd == "init" and not rest:
                return init(fleet)
            if cmd == "give" and len(rest) == 2:
                return give(fleet, rest[0], rest[1], anyway)
            if cmd == "back" and len(rest) == 1:
                rec = fleet.record_or_new()
                e = rec["homes"].get(rest[0])
                if not e:
                    raise Refused("%s is not in the record" % rest[0])
                if rec.get("move") and rec["move"]["mate"] == rest[0]:
                    return resume(fleet, rec)
                if not e.get("before"):
                    raise Refused("%s has no version before %s in the record" % (rest[0], (e.get("version") or "")[:12]))
                return give(fleet, rest[0], e["before"], anyway, is_back=True)
            if cmd == "resume" and not rest:
                rec = fleet.load()
                if not rec or not rec.get("move"):
                    say("resume: no move is under way")
                    return 0
                return resume(fleet, rec)
            if cmd == "pass" and len(rest) == 1:
                return do_pass(fleet, rest[0])
            if cmd == "advance-self" and len(rest) == 1:
                return advance_self(fleet, rest[0])
            print("error: unknown command or arguments: %s" % " ".join(args), file=sys.stderr)
            return 2
        finally:
            fleet.unlock()
    except Refused as e:
        print("refused: %s" % e, file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print("stopped: the move stays recorded; run the same command again to finish it", file=sys.stderr)
        return 130


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
