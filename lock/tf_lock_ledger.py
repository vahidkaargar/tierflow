"""tierflow real lock: root-owned ledger and state (chain, replay, locked append, atomic state). Python 3.9+, stdlib only.

Installed as /usr/local/libexec/tierflow/tf_lock_ledger.py (root 0644). Imported by tf-lockctl (the writer) and by the lock
hook (the reader). Nothing here reads the environment or argv; every function takes the lock root explicitly.

STABLE READ API (the hook imports these; do not change signatures)
  read_state(root, expect_uid) -> dict
      keys: v, seq, switches{name: "on"|"off"}, protected[list], spend_cap(int), by, ts, chain, problem(None|str).
      FAIL CLOSED: any doubt (file missing while ledger has lines, not owned by expect_uid, group/other writable, symlink,
      hand edit, chain break, state differs from the replayed ledger) returns every switch ON and a non-empty `problem`.
      Never raises. A lock root with no ledger and no state reads as the all-on default with problem None.
  verify_chain(root, expect_uid=None) -> (records, problem|None)
      Walks ledger.jsonl and checks every link. With expect_uid given it also checks ownership and mode of the file.
  replay(records) -> (switches, spend_cap, protected)
  ledger_hash(prev, rec) -> hex sha256 of prev + canonical json of rec without its "hash" key. EQUAL to
      hooks/tf_switch_core.ledger_hash (copied, never imported).
  item_key(item) -> 12 hex (same formula as tf_switch_core.item_key)
  permit_ok(root, item, expect_uid, now=None) -> bool        permits/<item_key>.json, exact fields, not used, not expired
  token_ok(root, nonce, action, expect_uid, now=None) -> bool   tokens/<nonce>.json written by `tf-lockctl prove <action>`
WRITE API (root only; used by tf-lockctl): append_locked/commit_change/write_state/repair/locked.
FILES under root: state.json, ledger.jsonl, .lock (flock), permits/, tokens/, secret/, gate.jsonl, preset.json.
Record format: {"ts","seq","switch","from","to","by","prev","hash"}; switch is one of SW, "spend-cap", "protected", "repair",
"init". Ledger lines whose switch is not replayed (init, repair) still count in seq and chain.
"""
import contextlib
import fcntl
import hashlib
import json
import os
import stat
import time

SW = ("merge-main", "merge-integration", "deploy", "delete", "force-push", "wipe-logs", "spend")
PERMIT_ONLY = ("plugin-code",)
TOP_KEYS = {"v", "seq", "switches", "protected", "spend_cap", "by", "ts", "chain"}
ITEM_FIELDS = ("switch", "repo", "remote_url", "ref", "sha")
MAX_FILE = 16 * 1024 * 1024


def default_state(problem=None):
    return {"v": 1, "seq": 0, "switches": {k: "on" for k in SW}, "protected": [], "spend_cap": 0, "by": "", "ts": 0,
            "chain": "", "problem": problem}


def ledger_hash(prev, rec):
    """sha256(prev + canonical line of the record without its hash field)."""
    canon = json.dumps({k: v for k, v in rec.items() if k != "hash"}, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256((prev + canon).encode("utf-8")).hexdigest()


def item_key(it):
    raw = "|".join(str(it.get(k, "")) for k in ITEM_FIELDS)
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()[:12]


# --------------------------------------------------------------------------------------------- checked reads
def _check_fd(fd, expect_uid, want_dir=False):
    st = os.fstat(fd)
    if want_dir:
        if not stat.S_ISDIR(st.st_mode):
            raise PermissionError("not a directory")
    elif not stat.S_ISREG(st.st_mode):
        raise PermissionError("not a regular file")
    if expect_uid is not None and st.st_uid != expect_uid:
        raise PermissionError("wrong owner")
    if st.st_mode & 0o022:
        raise PermissionError("group or other writable")
    return st


def read_checked(path, expect_uid):
    """Read a whole file: O_NOFOLLOW, regular, owner == expect_uid (None = skip), not group/other writable. Raises OSError."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0))
    try:
        st = _check_fd(fd, expect_uid)
        if st.st_size > MAX_FILE:
            raise PermissionError("file too large")
        chunks = []
        while True:
            b = os.read(fd, 1 << 20)
            if not b:
                break
            chunks.append(b)
        return b"".join(chunks).decode("utf-8")
    finally:
        os.close(fd)


def _check_root(root, expect_uid):
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        _check_fd(fd, expect_uid, want_dir=True)
    finally:
        os.close(fd)


def verify_chain(root, expect_uid=None):
    """-> (records, problem). Verifies every link of the hash chain (and ownership when expect_uid is given)."""
    p = os.path.join(root, "ledger.jsonl")
    recs = []
    try:
        text = read_checked(p, expect_uid)
    except FileNotFoundError:
        return recs, None
    except (OSError, UnicodeDecodeError) as e:
        return recs, "ledger not trusted (%s)" % (e.args[-1] if e.args else type(e).__name__)
    prev = ""
    for line in text.split("\n"):
        if not line.strip():
            continue
        try:
            rec = json.loads(line)
        except ValueError:
            return recs, "ledger line is not json"
        if isinstance(rec, dict) and not recs and rec.get("switch") == "repair" and rec.get("seq") == 1 and isinstance(rec.get("prev"), str):
            prev = rec["prev"]  # a repair genesis line links to the archived old chain
        if not isinstance(rec, dict) or rec.get("prev") != prev or rec.get("hash") != ledger_hash(prev, rec):
            return recs, "ledger chain broken at seq %s" % (rec.get("seq") if isinstance(rec, dict) else "?")
        if rec.get("seq") != len(recs) + 1:
            return recs, "ledger seq gap"
        prev = rec["hash"]
        recs.append(rec)
    return recs, None


def replay(recs):
    """-> (switches, spend_cap, protected). Raises ValueError on a spend-cap line that is not a whole number."""
    want, cap, prot = {k: "on" for k in SW}, 0, []
    for r in recs:
        if r.get("switch") in SW and r.get("to") in ("on", "off"):
            want[r["switch"]] = r["to"]
        elif r.get("switch") == "spend-cap":
            try:
                cap = int(r.get("to"))
            except (TypeError, ValueError):
                raise ValueError("ledger has a spend cap line that is not a number")
        elif r.get("switch") == "protected":
            prot = [x for x in str(r.get("to", "")).split(",") if x]
    return want, cap, prot


def read_state(root, expect_uid):
    """Fail closed: any doubt returns every switch on and a non-empty `problem`. Never raises."""
    try:
        try:
            _check_root(root, expect_uid)
        except OSError as e:
            return default_state("lock root not trusted (%s)" % (e.args[-1] if e.args else type(e).__name__))
        recs, prob = verify_chain(root, expect_uid)
        if prob:
            return default_state(prob)
        sp = os.path.join(root, "state.json")
        try:
            st = json.loads(read_checked(sp, expect_uid))
        except FileNotFoundError:
            return default_state("state.json missing but the ledger has lines") if recs else default_state()
        except (OSError, UnicodeDecodeError) as e:
            return default_state("state.json not trusted (%s)" % (e.args[-1] if e.args else type(e).__name__))
        if not isinstance(st, dict) or set(st) - TOP_KEYS or st.get("v") != 1:
            return default_state("state.json has unknown or missing keys")
        sws = st.get("switches")
        if not isinstance(sws, dict) or set(sws) != set(SW) or any(v not in ("on", "off") for v in sws.values()):
            return default_state("state.json switches are not the seven known ones")
        if not isinstance(st.get("seq"), int) or isinstance(st.get("seq"), bool) or st["seq"] < 0:
            return default_state("state.json seq is not a number")
        if not isinstance(st.get("protected", []), list) or any(not isinstance(x, str) for x in st.get("protected", [])):
            return default_state("state.json protected is not a list of names")
        tail_seq = recs[-1]["seq"] if recs else 0
        tail_hash = recs[-1]["hash"] if recs else ""
        if st["seq"] != tail_seq or st.get("chain", "") != tail_hash:
            return default_state("state.json does not match the ledger tail")
        try:
            want, want_cap, want_prot = replay(recs)
        except ValueError as e:
            return default_state(str(e))
        if want != sws:
            return default_state("state.json differs from what the ledger says")
        if isinstance(st.get("spend_cap", 0), bool) or st.get("spend_cap", 0) != want_cap:
            return default_state("state.json spend cap differs from what the ledger says")
        if list(st.get("protected", [])) != want_prot:
            return default_state("state.json protected list differs from what the ledger says")
        out = default_state()
        out.update({k: st[k] for k in st if k in TOP_KEYS})
        out.setdefault("protected", [])
        out["problem"] = None
        return out
    except Exception as e:  # noqa: BLE001  fail closed
        return default_state("state unreadable: %s" % type(e).__name__)


def permit_ok(root, it, expect_uid, now=None):
    """True only for an exact, unused, unexpired permit for this item. Items naming no exact branch and commit never pass."""
    try:
        if it.get("sha") in ("unknown", "all") or it.get("ref") == "unresolved" or "*" in it.get("ref", ""):
            return False
        d = json.loads(read_checked(os.path.join(root, "permits", item_key(it) + ".json"), expect_uid))
        if float(d.get("expires", 0)) <= (now if now is not None else time.time()):
            return False  # use is recorded in used.log (the hook checks it); the root file is never edited
        return all(d.get(k) == it.get(k, "") for k in ITEM_FIELDS)
    except Exception:  # noqa: BLE001
        return False


def token_ok(root, nonce, action, expect_uid, now=None):
    """True when tokens/<nonce>.json exists, is root-trusted, names exactly this action and has not expired."""
    try:
        if not isinstance(nonce, str) or len(nonce) != 32 or any(c not in "0123456789abcdef" for c in nonce):
            return False
        d = json.loads(read_checked(os.path.join(root, "tokens", nonce + ".json"), expect_uid))
        return d.get("nonce") == nonce and d.get("action") == action and float(d.get("exp", 0)) > (now if now is not None else time.time())
    except Exception:  # noqa: BLE001
        return False


# --------------------------------------------------------------------------------------------- writes (root)
@contextlib.contextmanager
def locked(root):
    """Exclusive flock on root/.lock for a whole read-verify-append-write cycle."""
    fd = os.open(os.path.join(root, ".lock"), os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o644)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        try:
            fcntl.flock(fd, fcntl.LOCK_UN)
        finally:
            os.close(fd)


def _fsync_dir(root):
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def _line(rec):
    return (json.dumps(rec, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8")


def _append_line(root, rec):
    fd = os.open(os.path.join(root, "ledger.jsonl"), os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o644)
    try:
        os.write(fd, _line(rec))
        os.fsync(fd)
    finally:
        os.close(fd)


def append_locked(root, switch, frm, to, by, ts=None):
    """Caller holds locked(root). Verifies the chain, appends one record, returns it. Raises ValueError on a broken chain."""
    recs, prob = verify_chain(root)
    if prob:
        raise ValueError(prob)
    prev = recs[-1]["hash"] if recs else ""
    rec = {"ts": ts if ts is not None else round(time.time(), 3), "seq": len(recs) + 1, "switch": switch, "from": frm,
           "to": to, "by": by, "prev": prev}
    rec["hash"] = ledger_hash(prev, rec)
    _append_line(root, rec)
    return rec


def write_state(root, st):
    """Atomic write of state.json: tmp (0644, O_EXCL), fsync, rename, fsync dir. Keys outside the format are dropped."""
    out = {k: st[k] for k in TOP_KEYS if k in st}
    tmp = os.path.join(root, ".state.%d.tmp" % os.getpid())
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644)
    try:
        os.fchmod(fd, 0o644)
        os.write(fd, json.dumps(out, sort_keys=True, separators=(",", ":")).encode("utf-8"))
        os.fsync(fd)
    except BaseException:
        os.close(fd)
        os.unlink(tmp)
        raise
    os.close(fd)
    os.rename(tmp, os.path.join(root, "state.json"))
    _fsync_dir(root)


def commit_change(root, expect_uid, label, frm, to, by, apply):
    """Ledger line first, then state.json, all under flock. `apply(state)` edits the new state in place.
    Raises ValueError when the current state has a problem (use repair)."""
    with locked(root):
        st = read_state(root, expect_uid)
        if st["problem"]:
            raise ValueError(st["problem"])
        rec = append_locked(root, label, frm, to, by)
        new = {k: st[k] for k in TOP_KEYS if k in st}
        apply(new)
        new.update({"v": 1, "seq": rec["seq"], "chain": rec["hash"], "by": by, "ts": rec["ts"]})
        write_state(root, new)
        return new


def init_state(root, by):
    """First ledger line and an all-on state. Raises ValueError when the ledger already has lines."""
    with locked(root):
        recs, prob = verify_chain(root)
        if recs or prob:
            raise ValueError("already initialised; use repair")
        rec = append_locked(root, "init", "", "ok", by)
        write_state(root, {"v": 1, "seq": rec["seq"], "switches": {k: "on" for k in SW}, "protected": [], "spend_cap": 0,
                           "by": by, "ts": rec["ts"], "chain": rec["hash"]})
        return rec


def repair(root, by):
    """Chain intact: rebuild state.json from the ledger and add one `repair` line. Chain broken: move ledger and state to
    broken-<ts>/ and start a new ledger whose first line is `repair` (all on, cap 0) linked to the old tail hash. The
    ledger is never rebuilt from state.json and nothing is deleted. -> ("rebuilt"|"reset", detail)."""
    with locked(root):
        recs, prob = verify_chain(root)
        if not prob:
            want, cap, prot = replay(recs)
            rec = append_locked(root, "repair", "", "ok", by)
            write_state(root, {"v": 1, "seq": rec["seq"], "switches": want, "protected": prot, "spend_cap": cap, "by": by,
                               "ts": rec["ts"], "chain": rec["hash"]})
            return "rebuilt", "state.json rebuilt from %d ledger line(s)" % len(recs)
        tail = recs[-1]["hash"] if recs else ""
        dest = os.path.join(root, "broken-%d" % int(time.time()))
        n, cand = 0, dest
        while os.path.exists(cand):
            n += 1
            cand = "%s-%d" % (dest, n)
        os.mkdir(cand, 0o755)
        for nm in ("ledger.jsonl", "state.json"):
            if os.path.exists(os.path.join(root, nm)):
                os.rename(os.path.join(root, nm), os.path.join(cand, nm))
        rec = {"ts": round(time.time(), 3), "seq": 1, "switch": "repair", "from": "", "to": "reset", "by": by, "prev": tail}
        rec["hash"] = ledger_hash(tail, rec)
        _append_line(root, rec)
        write_state(root, {"v": 1, "seq": 1, "switches": {k: "on" for k in SW}, "protected": [], "spend_cap": 0, "by": by,
                           "ts": rec["ts"], "chain": rec["hash"]})
        return "reset", "problem was: %s. Old files are in %s. Every switch is on, spend cap 0." % (prob, cand)


def write_json_atomic(path, obj, mode=0o644):
    """tmp (O_EXCL), fsync, rename. Used for permits, tokens, preset.json."""
    d = os.path.dirname(path)
    tmp = os.path.join(d, ".%s.%d.tmp" % (os.path.basename(path), os.getpid()))
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode)
    try:
        os.fchmod(fd, mode)
        os.write(fd, json.dumps(obj, sort_keys=True, separators=(",", ":")).encode("utf-8"))
        os.fsync(fd)
    except BaseException:
        os.close(fd)
        os.unlink(tmp)
        raise
    os.close(fd)
    os.rename(tmp, path)
