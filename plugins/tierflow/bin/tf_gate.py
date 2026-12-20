"""tf_gate: the one gate for test seams and owner actions. Python 3.9+, stdlib only. Load from bin/ (or hooks/) with
importlib (SourceFileLoader) or `import tf_gate` after putting its folder on sys.path. Not a command; not linked.

Shared API (every tool uses only these):
  test_mode()               True only when ALL hold: TF_TEST=1, $TF_STATE/.tf-test-marker exists, $TF_STATE/.tf-real does
                            not exist, and realpath(TF_STATE) is not the default state dir (~/.claude/tierflow).
  seam(name)                os.environ.get(name) in test_mode(), else None. The only way a tool may read a TEST seam.
  owner_ok(action, ...)     None when the owner may do `action`, else the plain reason. The one gate for owner actions.
  real_effects_allowed()    not test_mode(): real pushes, real model calls, the real HOME. Test mode forbids them.
Helpers: local_remote(url) (a remote that is a local path under a temp root), owner_dir(), has_passphrase(),
set_passphrase(pw), clear_passphrase(), tty_name().

Why the gate is in test mode only on throwaway state: an agent can export TF_TEST=1, but it cannot make
$TF_STATE/.tf-test-marker exist for the real state (the switch hook denies it), and `tf-install` writes $TF_STATE/.tf-real.
With a real state dir every seam reads None, so a seam can never redirect a real push, claude call or owner check.

Owner gate: no CLAUDECODE in the environment, stdin and stdout both a terminal, no ancestor process named claude, then ONE
proof typed on that terminal: the owner passphrase if $TF_STATE/owner/pass exists (stored only as an scrypt hash, 0600,
never printed), else a random nonce shown on the terminal. Residual risk, stated plainly: without a passphrase an agent that
drives a terminal AND reads its screen can read the nonce. The hook denies the known terminal drivers, but only a
passphrase the agent does not know stops a pane-reading agent. Every attempt is appended to $TF_STATE/owner/gate.jsonl
with the terminal name.
"""
import base64
import hashlib
import hmac
import json
import os
import re
import subprocess
import sys
import time

TEMP_ROOTS = ("/tmp", "/private/tmp", "/var/folders", "/private/var/folders", "/var/tmp", "/dev/shm")
SCRYPT = (2 ** 14, 8, 1)
MIN_PASS = 8
PBKDF2_ITERS = 600000  # fallback only when hashlib has no scrypt; the record carries its own count
PBKDF2_MIN, PBKDF2_MAX = 100000, 10000000


def _default_state():
    return os.path.realpath(os.path.expanduser("~/.claude/tierflow"))


def state_dir():
    return os.environ.get("TF_STATE") or os.path.expanduser("~/.claude/tierflow")


def _in_system_temp(path):
    """True when realpath `path` is under the system temp dir (tempfile.gettempdir(), /tmp or /private/tmp): a marker anywhere else never counts."""
    import tempfile
    path = os.path.realpath(path)  # macOS: /tmp is a symlink to /private/tmp, roots below are realpaths
    roots = {os.path.realpath(r) for r in ("/tmp", "/private/tmp")}
    try:
        roots.add(os.path.realpath(tempfile.gettempdir()))
    except Exception:  # noqa: BLE001
        pass
    try:  # macOS (_CS_DARWIN_USER_TEMP_DIR = 65537): `mktemp -d` with TMPDIR unset (env -i) lands in the per-user dir, not /tmp; gettempdir() then says /tmp
        roots.add(os.path.realpath(os.confstr(65537)))
    except (AttributeError, ValueError, OSError):
        pass
    return any(path == r or path.startswith(r.rstrip("/") + "/") for r in roots if r not in ("", "/"))


def test_mode():
    try:
        if os.environ.get("TF_TEST") != "1":
            return False
        st = state_dir()
        rst = os.path.realpath(st)
        if rst == _default_state():
            return False
        if not _in_system_temp(rst):
            return False
        if os.path.exists(os.path.join(st, ".tf-real")):
            return False
        return os.path.isfile(os.path.join(st, ".tf-test-marker"))
    except Exception:  # noqa: BLE001  any doubt is not test mode
        return False


def seam(name):
    return os.environ.get(name) if test_mode() else None


def real_effects_allowed():
    return not test_mode()


def local_remote(url):
    """True when `url` is a plain local path (or file://) under a temp root: the only remote a test-mode push may use."""
    try:
        u = str(url or "")
        if u.startswith("file://"):
            u = u[7:]
        if not u.startswith("/") or "://" in u or "@" in u.split("/")[0]:
            return False
        rp = os.path.realpath(u)
        return any(rp == r or rp.startswith(r + "/") for r in TEMP_ROOTS) or any(
            rp.startswith(os.path.realpath(r) + "/") for r in TEMP_ROOTS)
    except Exception:  # noqa: BLE001
        return False


# --------------------------------------------------------------------------------------------- passphrase
def owner_dir():
    return os.path.join(state_dir(), "owner")


def _pass_path():
    return os.path.join(owner_dir(), "pass")


def has_passphrase():
    return os.path.isfile(_pass_path())


def _hash(pw, salt, n, r, p):
    return hashlib.scrypt(pw.encode("utf-8"), salt=salt, n=n, r=r, p=p, dklen=32, maxmem=128 * 1024 * 1024)


def _pbkdf2(pw, salt, iters):
    return hashlib.pbkdf2_hmac("sha256", pw.encode("utf-8"), salt, iters, dklen=32)


def set_passphrase(pw):
    if not isinstance(pw, str) or len(pw) < MIN_PASS:
        raise ValueError("the passphrase needs at least %d characters" % MIN_PASS)
    salt = os.urandom(16)
    if hasattr(hashlib, "scrypt"):
        n, r, p = SCRYPT
        rec = "scrypt$%d$%d$%d$%s$%s" % (n, r, p, base64.b64encode(salt).decode(), base64.b64encode(_hash(pw, salt, n, r, p)).decode())
    else:  # Apple/CLT python (LibreSSL) has no hashlib.scrypt: tagged pbkdf2 record; the tag names the algorithm
        rec = "pbkdf2-sha256$%d$%s$%s" % (PBKDF2_ITERS, base64.b64encode(salt).decode(), base64.b64encode(_pbkdf2(pw, salt, PBKDF2_ITERS)).decode())
    os.makedirs(owner_dir(), mode=0o700, exist_ok=True)
    tmp = os.path.join(owner_dir(), ".pass.%d.tmp" % os.getpid())
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(rec + "\n")
    os.replace(tmp, _pass_path())
    os.chmod(_pass_path(), 0o600)


def clear_passphrase():
    try:
        os.remove(_pass_path())
    except FileNotFoundError:
        pass


def check_passphrase(pw):
    try:
        with open(_pass_path(), "r", encoding="utf-8") as f:
            fields = f.read().strip().split("$")
        if fields[0] == "scrypt" and len(fields) == 6:
            _kind, n, r, p, salt, want = fields
            got = _hash(pw, base64.b64decode(salt), int(n), int(r), int(p))  # no hashlib.scrypt here: AttributeError, nobody passes
        elif fields[0] == "pbkdf2-sha256" and len(fields) == 4:
            _kind, it, salt, want = fields
            it = int(it)
            if it < PBKDF2_MIN or it > PBKDF2_MAX:
                return False
            got = _pbkdf2(pw, base64.b64decode(salt), it)
        else:
            return False
        return hmac.compare_digest(got, base64.b64decode(want))
    except Exception:  # noqa: BLE001  unreadable or damaged hash: nobody passes
        return False


# --------------------------------------------------------------------------------------------- owner gate
def tty_name():
    try:
        return os.ttyname(0)
    except OSError:
        return ""


def ancestors(proc_seam="TF_SWITCH_PROC"):
    s = seam(proc_seam)
    if s is not None:
        return [x for x in re.split(r"[\s,]+", s) if x]
    names, pid = [], os.getppid()
    for _ in range(12):
        if pid <= 1:
            break
        try:
            out = subprocess.run(["ps", "-o", "ppid=,comm=", "-p", str(pid)], capture_output=True, text=True, timeout=3).stdout
        except Exception:  # noqa: BLE001
            break
        parts = out.strip().split(None, 1)
        if len(parts) != 2 or not parts[0].isdigit():
            break
        names.append(os.path.basename(parts[1].strip()))
        pid = int(parts[0])
    return names


def environment_problem(proc_seam="TF_SWITCH_PROC"):
    """The checks that need no typing. -> None or the plain reason."""
    if "CLAUDECODE" in os.environ:
        return "CLAUDECODE is set, so an agent is running this."
    try:
        if not (sys.stdin.isatty() and sys.stdout.isatty()):
            return "there is no real terminal (stdin and stdout must both be a terminal)."
    except (ValueError, OSError):
        return "there is no real terminal (stdin and stdout must both be a terminal)."
    for nm in ancestors(proc_seam):
        if nm.lower().startswith("claude"):
            return "a parent process is named %s, so an agent started this." % nm
    return None


def _log(action, ok, why=""):
    try:
        os.makedirs(owner_dir(), mode=0o700, exist_ok=True)
        rec = {"ts": round(time.time(), 3), "action": str(action)[:120], "ok": bool(ok), "tty": tty_name(), "why": why[:120],
               "proof": "passphrase" if has_passphrase() else "nonce"}
        fd = os.open(os.path.join(owner_dir(), "gate.jsonl"), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        try:
            os.write(fd, (json.dumps(rec, sort_keys=True) + "\n").encode("utf-8"))
        finally:
            os.close(fd)
    except Exception:  # noqa: BLE001  the log never decides
        pass


def _read_hidden():
    try:
        import termios
        fd = sys.stdin.fileno()
        old = termios.tcgetattr(fd)
        new = termios.tcgetattr(fd)
        new[3] = new[3] & ~termios.ECHO
        termios.tcsetattr(fd, termios.TCSADRAIN, new)
        try:
            return sys.stdin.readline().rstrip("\n")
        finally:
            termios.tcsetattr(fd, termios.TCSADRAIN, old)
            sys.stdout.write("\n")
    except Exception:  # noqa: BLE001
        return sys.stdin.readline().rstrip("\n")


_core_mod = []


def _core():
    """hooks/tf_switch_core.py (the lock root rules live there). None when it cannot load."""
    if not _core_mod:
        try:
            import importlib.machinery
            import importlib.util
            p = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "hooks", "tf_switch_core.py")
            ld = importlib.machinery.SourceFileLoader("tf_switch_core_gate", p)
            sp = importlib.util.spec_from_loader("tf_switch_core_gate", ld)
            m = importlib.util.module_from_spec(sp)
            ld.exec_module(m)
            _core_mod.append(m)
        except BaseException:  # noqa: BLE001
            _core_mod.append(None)
    return _core_mod[0]


def lock_root():
    c = _core()
    try:
        return c.lock_root() if c is not None else None
    except Exception:  # noqa: BLE001
        return None


def prove_token(action, now=None):
    """-> (nonce, None) for a valid owner prove token for `action`, else (None, why). The owner makes one with
    `sudo tf-lockctl prove "<action>"` (root-written file LOCK_ROOT/tokens/<nonce>.json, 60 s). A token is single use:
    the tool records `token <nonce>` in used.log. This check is a guard rail (this tool is user code), not the lock."""
    root = lock_root()
    c = _core()
    if not root or c is None:
        return None, "the lock is not installed"
    now = now if now is not None else time.time()
    d = os.path.join(root, "tokens")
    want_uid = 0 if not os.environ.get("TF_LOCK_ROOT") else os.getuid()
    try:
        names = sorted(os.listdir(d))
    except OSError:
        return None, "no owner token found"
    used = {w[1] for w in (ln.split() for ln in c.lock_log_lines("used.log")) if len(w) >= 2 and w[0] == "token"}
    for nm in names:
        if not nm.endswith(".json") or nm.startswith("."):
            continue
        nonce = nm[:-5]
        try:
            fp = os.path.join(d, nm)
            st = os.lstat(fp)
            if not os.path.isfile(fp) or os.path.islink(fp) or st.st_uid != want_uid or st.st_mode & 0o022:
                continue
            with open(fp, "r", encoding="utf-8") as f:
                t = json.load(f)
            exp = float(t.get("exp", t.get("expires", 0)))
            if isinstance(t, dict) and t.get("action") == action and exp > now and nonce not in used:
                return nonce, None
        except (OSError, ValueError, TypeError):
            continue
    return None, "no valid owner token for '%s'" % action


TOKEN_ACTIONS = {"tf-stop --resume": "stop-resume", "tf-fable leader": "fable-leader", "tf-fable clear": "fable-clear",
                 "tf-takeover apply": "takeover-apply", "tf-takeover restore": "takeover-restore", "tf-takeover remove": "takeover-other",
                 "tf-improve enable": "improve-enable", "tf-units rollback": "units-rollback"}


def owner_ok(action, what=None, proc_seam="TF_SWITCH_PROC"):
    """-> None when the owner may do `action` now, else the plain reason (the caller refuses with rc 6).
    `what` is the sentence shown to the owner ("turn merge-main off"). Test seams: TF_OWNER_NONCE (fixed nonce).
    Lock installed: a valid prove token from LOCK_ROOT/tokens is the proof (single use). Not installed: the terminal gate below."""
    if lock_root():
        tact = TOKEN_ACTIONS.get(action)
        if tact is None:
            _log(action, False, "no token action for this tool")
            return "The lock is installed and this action ('%s') has no owner token, so it is refused." % action
        nonce, why = prove_token(tact)
        if nonce is None:
            _log(action, False, why or "")
            return ("The lock is installed, so this needs an owner token: run `sudo tf-lockctl prove %s` in your own terminal, "
                    "then run this again within 60 seconds. (%s)" % (tact, why))
        c = _core()
        if c is None or not c.lock_log_append("used.log", "token %s %s" % (nonce, tact)):
            _log(action, False, "token use could not be recorded")
            return "The owner token could not be recorded as used, so it is refused."
        _log(action, True, "token")
        return None
    why = environment_problem(proc_seam)
    if why:
        _log(action, False, why)
        return "You do this, not an agent: " + why + " Run it in your own terminal."
    what = what or action
    nonce = ""
    try:
        if has_passphrase():
            sys.stdout.write("To %s, type your owner passphrase (nothing shows): " % what)
            sys.stdout.flush()
            got = _read_hidden()
            ok = check_passphrase(got)
            if not ok:
                time.sleep(1.0)
            _log(action, ok, "" if ok else "wrong passphrase")
            return None if ok else "The owner passphrase did not match."
        nonce = seam("TF_OWNER_NONCE") or os.urandom(3).hex()
        sys.stdout.write("To %s, type %s: " % (what, nonce))
        sys.stdout.flush()
        got = sys.stdin.readline().strip()
    except (OSError, KeyboardInterrupt):
        got = ""
    ok = bool(got) and hmac.compare_digest(got.encode(), nonce.encode())
    _log(action, ok, "" if ok else "nonce mismatch")
    return None if ok else "The typed code did not match."
