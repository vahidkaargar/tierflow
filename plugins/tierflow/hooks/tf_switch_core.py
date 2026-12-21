"""tierflow switch hook core (loaded by hooks/tf-switch.py): the seven hard-stop switches at the tool-call gate. Python 3.9+, stdlib only.

Usage: tf-switch.py            (PreToolUse hook JSON on stdin; matcher Bash|Edit|Write|MultiEdit|NotebookEdit|mcp__.*)

1.21 SOFT GATES: only the HARD classes in policy/hard.json (sudo, permanent delete of real data, deploy/publish, secrets, firewall,
Active Directory, audit-trail wipe, gate integrity) deny. Every other finding is SOFT: the call goes through with one warning line in
additionalContext and a tf.decision record. A crash, bad input or the 3 s budget denies only when a HARD keyword is in the text.
Items carry an optional "cls" ("soft" or a hard class id); policy/tf_policy.py decides.

Switches: merge-main, merge-integration, deploy, delete, force-push, wipe-logs, spend. State lives in
$TF_STATE/switches/ (state.json, ledger.jsonl, permits/, pending/). Missing, damaged or tampered state reads as ALL ON.

This hook FAILS CLOSED (unlike tf-pulse.py, which fails open): any exception, unreadable stdin, a git target it cannot
resolve, or running over its 3 s budget denies the call. It prints a deny or nothing. It never prints allow and never
rewrites the call. It never writes a repo and never uses the network. Its only writes are pending items under
$TF_STATE/switches/pending/ and one tf.switch event per deny.

When a switch is off the hook stays silent; the work goes through `tf-land -- <command>`, which keeps rollback tags,
needs an arbiter verify record, and marks the idempotency key. A switch that is on needs an exact owner permit
(`tf-switch allow-once <pending-id>`). `spend` has no safe off yet and `floor` items (owner commands, the audit trail,
the switch files, env variables that redirect the state) are never allowed for agents.

THREAT MODEL
  Stops: accidents, the naive routes (plain push, push with an upstream on main, refspecs, cd/-C/GIT_DIR forms, aliases,
  sudo/env/nohup/timeout/xargs wrappers, bash -c bodies, $() and backticks, variables, quote-built names, heredoc or
  printf/echo-written scripts that are copied and run, scripts run from disk one level deep, python/node/perl calling
  system or subprocess with a git/kubectl/rm text inside), and the SI-11-style rewrites held in
  tests/fixtures/v111-switch-corpus.jsonl.
  Does NOT stop: a deliberate bypass outside Claude Code tool calls (a double-forked daemon, systemd-run, at, cron),
  programs that call git internally beyond the one-level scan (a Makefile target, npm script or a binary that pushes),
  base64|sh and curl|sh, a script written by an earlier Edit/Write and run later that sets TF_STATE inside, commands
  inside a script larger than 64 KB, and forged state with a recomputed ledger chain.
  Damage limit: absent state = all on, the ledger is visible in `tf now`, and this hook denies edits to the switch folder.

Library (load with importlib SourceFileLoader; tf-land and tf-switch use it):
  classify(tool, tool_input, cwd) -> list[{switch, repo, remote_url, ref, sha, why}] | "opaque"
  load_state() -> dict (fail-closed: problem set and every switch on when anything is wrong)
  pending_id(item) -> 12 hex chars (the idempotency key); permit_ok(item); write_pending(item, ...)
  ledger_hash(prev, rec), append_ledger(...), write_state(st), commit_change(...), set_switch(name, to, by)
Env: TF_STATE (default ~/.claude/tierflow). Test seams: TF_SWITCH_CRASH, TF_SWITCH_SLEEP (seconds), TF_SWITCH_BUDGET
(seconds, default 3).
"""
import json
import os
import re
import signal
import sys
import time

def _sx():
    import shlex
    return shlex


def _hl():
    import hashlib
    return hashlib


class _L:
    """A regex that is compiled on first use (every hook call pays for start-up, so unused patterns cost nothing)."""

    def __init__(self, pat, flags=0):
        self.p, self.f, self.c = pat, flags, None

    def __getattr__(self, name):
        if self.c is None:
            self.c = re.compile(self.p, self.f)
        return getattr(self.c, name)


SW = ("merge-main", "merge-integration", "deploy", "delete", "force-push", "wipe-logs", "spend")
# Items that are never a state switch (no on/off) but can get an owner allow-once permit. `tf-switch allow-once` must accept
# `it["switch"] in SW + PERMIT_ONLY` (bin/tf-switch cmd_allow checks only SW today: open item, see the 1.11 spec).
PERMIT_ONLY = ("plugin-code",)
HARD_PERMIT = ("hard",)   # one exact HARD-class call (the id the deny prints); `tf-switch allow-once` accepts it
TOP_KEYS = {"v", "seq", "switches", "protected", "spend_cap", "by", "ts", "chain"}
MAIN_NAMES = ("main", "master")
INTEG_NAMES = ("v2", "integration")
MAX_STDIN = 8 * 1024 * 1024
MAX_STDIN_BIG = 64 * 1024 * 1024
MAX_SCRIPT = 64 * 1024
MAX_TEXT = 400 * 1024
MAX_DEPTH = 6
SAFE_ENV = ("HOME", "USER", "LOGNAME", "PWD", "TMPDIR", "TMP", "TEMP", "TF_STATE", "SHELL")
SHELLS = ("sh", "bash", "zsh", "dash", "ash", "ksh", "fish")
TEMP_ROOTS = ("/tmp", "/private/tmp", "/var/folders", "/private/var/folders", "/var/tmp", "/dev/shm", "/dev/null")
KNOWN_CACHES = ("node_modules", "__pycache__", ".pytest_cache", ".cache", ".venv", "venv", "target", "dist", "build",
                ".next", ".gradle", ".npm", ".mypy_cache", ".ruff_cache", ".tox", ".nuxt", ".parcel-cache", "coverage")
READERS = {"cat", "head", "tail", "less", "more", "grep", "egrep", "fgrep", "rg", "ag", "ls", "stat", "wc", "jq", "file",
           "diff", "cmp", "sort", "uniq", "cut", "tr", "echo", "printf", "test", "[", "[[", "tf", "tf-decisions", "tf-events",
           "du", "df", "readlink", "realpath", "dirname", "basename", "sha256sum", "md5sum", "shasum", "od", "xxd",
           "hexdump", "tree", "column", "nl", "fold", "bat", "cd", "pushd", "true", "false", ":", "tf-arbiter"}
MUTATING_TF_SWITCH = ("on", "off", "preset", "allow-once", "cap", "repair", "passphrase")
PROT_ENV = _L(r"^(TF_\w*|CLAUDECODE)$")
PTY_DRIVER = _L(r"\btmux\s+(?:\S+\s+)*?(?:send-keys|send|paste-buffer|pipe-pane|capture-pane|run-shell|run)\b|\bscreen\b[^\n]*\s-X\b|\bscreen\b[^\n]*\b(?:stuff|hardcopy)\b"
                r"|\b(?:expect|unbuffer|socat|pexpect|ptyprocess|winpty)\b|\bscript\s+(?:-[A-Za-z]+\s+)*[^\s|;&]|\bpty\.(?:spawn|fork|openpty)\b|\bTIOCSTI\b"
                r"|\bosascript\b[^\n]*\bkeystroke\b|\bkeystroke\b[^\n]*\bSystem Events\b|\bSystem Events\b[^\n]*\bkeystroke\b|\bopenpty\b|\bforkpty\b", re.I)
OWNER_CMD = _L(r"\btf-switch\b|\btf-land\b|\btf-stop\b[^\n]*--resume|\btf-fable\b[^\n]*\bleader\b|\btf-units\b[^\n]*\brollback\b"
               r"|\btf-takeover\b[^\n]*\b(?:apply|restore)\b|\btf-improve\b[^\n]*\benable\b|\btf-undo\b|\btf\s+(?:switch|undo|takeover|improve|init)\b", re.I)
OWNER_PATH = _L(r"(?:\$\{?TF_STATE\}?|\.claude/tierflow|/tierflow)/owner(?![A-Za-z0-9_-])|\.tf-test-marker|\.tf-real\b")
OWNER_FILES = (".tf-test-marker", ".tf-real")
ASSIGN = _L(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$", re.S)
VAR_RE = _L(r"\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))")
DEF_RE = _L(r"\$\{([A-Za-z_][A-Za-z0-9_]*):?-([^}$`\\\n\x00]*)\}")
SPECIAL = _L(r"[;&|()<>`$'\"\\\n]")
LOG_RE = _L(r"(\.log(\.\d+|\.gz|\.old)?$|/logs?(/|$)|^logs?/|\bjournal\b)")
KW = _L(
    r"\bpush\b[^\n]{0,80}?(?:\bmain\b|\bmaster\b|\borigin\b|--force|\s-f\b|\bv2\b|\bintegration\b|\brelease/)"
    r"|\bgit\b[^\n]{0,60}\bpush\b|\bgh\s+(?:pr\s+merge|api|release|repo\s+delete)\b|\bpr\s+merge\b"
    r"|\b(?:kubectl|helm|terraform|tofu|pulumi|wrangler)\b|rm\s+-[a-zA-Z]*[rR]|\bDROP\s+(?:TABLE|DATABASE)\b|\bFLUSHALL\b"
    r"|--force\b|\bnpm\s+publish\b|\bmerge\b[^\n]{0,40}\b(?:main|master)\b|--vacuum|TF_STATE|\bswitches/|tf-switch|tf-land"
    r"|\bdocker\s+push\b|\bcargo\s+publish\b", re.I)
# A script on disk that merely names TF_STATE or --force (an option it parses, an env var it passes on) is not unreadable text.
# The strong words stay in KW_DISK, and a script that names the switch files or the audit trail is a floor item elsewhere.
KW_DISK = _L(KW.pattern.replace(r"|--force\b", "").replace("|TF_STATE", ""), re.I)
SPAWN = _L(r"\b(?:system|popen|Popen|subprocess|child_process|exec|execSync|spawn|spawnSync|Kernel|Open3|shell_exec|"
                   r"passthru|proc_open|check_output|check_call)\b|`")
EMBED = _L(r"""(?:^|[\"'(\[\s])((?:git|gh|glab|kubectl|helm|terraform|tofu|rm|docker|npm|make|tf-switch|tf-stop|tf-land|"""
                   r"""wrangler|psql|truncate|journalctl)\s[^\"'\n;)]*)""")

_ev_mod = None
# commands the policy classifiers look at (keeps the policy module unloaded for every other command: the hook runs on each call)
POL_BASES = frozenset(("cat head tail less more bat nl tac strings xxd od hexdump base64 cp scp rsync source . grep egrep fgrep rg ag awk sed cut "
                       "sort jq yq curl openssl ssh-add gpg tar zip 7z 7za echo printf print printenv security gh ufw iptables ip6tables iptables-restore "
                       "ip6tables-restore nft nftables pfctl firewall-cmd pwsh powershell pwsh.exe powershell.exe dsadd dsmod dsrm dsmove "
                       "dsquery dsget samba-tool").split())
_pol = None
OWNER_BIN = ("tf-switch", "tf-lockctl")
DECODE = _L(r"\b(?:base64\s+(?:-\w*[dD]\w*|--decode)|openssl\s+(?:enc|base64)\b[^|;\n]*\s-d\b|xxd\s+-\w*r|basenc\s+--decode|uudecode)")
_DEPLOY_SAFE = _L(r"^deploy[-_.]?(?:check|checks|test|tests|lint|dry|dryrun|plan|status|verify|validate|help|docs?|list|diff|preview|info|notes)(?![A-Za-z0-9])", re.I)
_DECODE_USE = _L(r"b64decode|base64|unhexlify|fromhex|codecs\.decode|rot13|zlib\.decompress|atob\(|Buffer\.from\([^)]*(?:base64|hex)", re.I)
_INTERP_READ = _L(r"\b(?:open|read_text|read_bytes|read|readFile\w*|load|loads|getenv|environ)\b|Path\(")


def _hard_kw(text):
    pol = _policy()
    return pol.hard_keyword(text) if pol is not None else "unknown"


def _hard_hits(base, args):
    pol = _policy()
    return pol.command_hits(base, args) if pol is not None else []


def _state_root(p):
    """True for the TierFlow state folder itself (the parent of the audit trail folders): `find <it> -delete` would wipe the trail."""
    try:
        q = os.path.normpath(p)
        return any(os.path.dirname(d) == q for d in trail_dirs())
    except Exception:  # noqa: BLE001
        return False


def _interp_hard(text, ctx):
    """Inline interpreter text (python -c, node -e ...): a hard-class command in a spawn string, a secret file it opens, or decoded
    text that it runs, is a HARD finding. Scripts on disk are not judged here (they have their own, softer path)."""
    spawn = bool(SPAWN.search(text))
    cls = _hard_kw(text)
    if cls and (spawn or (cls == "secrets" and _INTERP_READ.search(text))):
        ctx.add("floor", "script text runs or reads something in a hard class (%s)" % cls, cls=cls)
    if spawn and _DECODE_USE.search(text):
        ctx.add("floor", "script text decodes hidden text and runs it", cls="gate-integrity")


def hard_text_checks(base, args, raw, seg, prev, ctx, depth, disk):
    """Whole-segment HARD checks the word-by-word reader misses: alias of a hard command, decoded text piped into a shell, and owner
    tools run through an interpreter (`python3 .../tf-switch allow-once`)."""
    if disk:
        return
    if base == "alias":
        cls = _hard_kw(" ".join(a.replace("=", " ", 1) for a in args))
        if cls:
            ctx.add("floor", "defines an alias for a hard-class command (%s)" % cls, cls=cls)
    is_int = bool(INTERP.match(base))
    if prev is not None and prev["op"] == "(" and prev["raw"].endswith("<") and DECODE.search(raw):   # <(base64 -d ...) fed to a shell or interpreter
        pw = prev["raw"].split()
        pb = os.path.basename(pw[0]) if pw else ""
        if pb in SHELLS or pb in ("eval", "source", ".") or INTERP.match(pb):
            ctx.add("floor", "runs decoded text (a hidden command)", cls="gate-integrity")
    if prev is not None and prev["op"] == "(" and prev["raw"].endswith("<") and base in ("echo", "printf") and depth < MAX_DEPTH:   # source <(echo sudo ls)
        pw = prev["raw"].split()
        pb = os.path.basename(pw[0]) if pw else ""
        if pb in SHELLS or pb in ("eval", "source", ".") or INTERP.match(pb):
            analyze_text(" ".join(args), ctx, depth + 1, disk)
    if base in SHELLS or base in ("eval", "source", ".") or is_int:
        subs = seg.get("subs") or []
        has_script = any(not a.startswith("-") for a in args) or any(re.fullmatch(r"-[a-zA-Z]*[ceEr][a-zA-Z]*", a) for a in args)
        piped = prev is not None and prev["op"] == "|" and bool(DECODE.search(prev["raw"])) and not has_script and base not in ("eval", "source", ".")
        if piped or any(DECODE.search(s) for s in subs):
            ctx.add("floor", "runs decoded text (a hidden command)", cls="gate-integrity")
    if base in SHELLS or is_int:
        first = next((a for a in args if not a.startswith("-")), None)
        nm = os.path.basename(first) if first else ""
        if nm in OWNER_BIN and depth < MAX_DEPTH:
            analyze_words([nm] + args[args.index(first) + 1:], ctx, depth + 1, disk)


_RAW = ""


def _policy():
    """policy/tf_policy.py next to hooks/ (loaded once). None when it cannot load: callers then fail closed."""
    global _pol
    if _pol is None:
        try:
            import importlib.machinery
            import importlib.util
            p = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "policy", "tf_policy.py"))
            ld = importlib.machinery.SourceFileLoader("tf_policy_sw", p)
            sp = importlib.util.spec_from_loader("tf_policy_sw", ld)
            m = importlib.util.module_from_spec(sp)
            ld.exec_module(m)
            _pol = m
        except BaseException:  # noqa: BLE001
            return None
    return _pol




# --------------------------------------------------------------------------------------------- state
def state_dir():
    return os.environ.get("TF_STATE") or os.path.expanduser("~/.claude/tierflow")


def sw_dir():
    return os.path.join(state_dir(), "switches")


def _default(problem=None):
    return {"v": 1, "seq": 0, "switches": {k: "on" for k in SW}, "protected": [], "spend_cap": 0, "by": "", "ts": 0,
            "chain": "", "problem": problem}


def ledger_hash(prev, rec):
    """sha256(prev + canonical line of the record without its hash field)."""
    canon = json.dumps({k: v for k, v in rec.items() if k != "hash"}, sort_keys=True, separators=(",", ":"))
    return _hl().sha256((prev + canon).encode("utf-8")).hexdigest()


def read_ledger():
    """-> (records, problem). Verifies every link of the hash chain. Lock installed: read through the lock reader."""
    if lock_installed():
        return _lock_ledger()
    p = os.path.join(sw_dir(), "ledger.jsonl")
    recs = []
    if not os.path.exists(p):
        return recs, None
    prev = ""
    with open(p, "r", encoding="utf-8") as f:
        for line in f:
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


# --------------------------------------------------------------------------------------------- the real lock (1.15)
# When the root lock is installed (LOCK_ROOT exists) the switch state is root-owned and this user copy only READS it, through
# the reader in the root libexec copy. The user-side state below is the old advisory path ("not locked"). The lock itself is the
# managed hook in /usr/local/libexec/tierflow; nothing here is a guard.
LOCK_ROOTS = {"linux": "/var/lib/tierflow/lock", "darwin": "/var/db/tierflow/lock"}
LOCK_LIBEXEC = "/usr/local/libexec/tierflow"
LOCK_MARK = ".tf-lock-test"
_lock_mod = []


def _real_lock_root():
    for k, v in LOCK_ROOTS.items():
        if sys.platform.startswith(k):
            return v
    return None


def lock_root():
    """-> the lock root directory when the lock is installed, else None. Test mode: TF_LOCK_ROOT, only a directory under the
    system temp, owned by this user, holding .tf-lock-test and not the real root (same rule as the lock hook's --root)."""
    t = os.environ.get("TF_LOCK_ROOT")
    if t:
        try:
            import tempfile
            rt = os.path.realpath(t)
            tmps = {os.path.realpath(x) for x in ("/tmp", "/private/tmp", tempfile.gettempdir())}
            try:  # macOS per-user temp dir (test mode only: TF_LOCK_ROOT)
                tmps.add(os.path.realpath(os.confstr(65537)))
            except (AttributeError, ValueError, OSError):
                pass
            real = _real_lock_root()
            if (any(rt.startswith(x.rstrip("/") + "/") for x in tmps) and os.stat(rt).st_uid == os.getuid()
                    and os.path.isfile(os.path.join(rt, LOCK_MARK)) and (not real or rt != os.path.realpath(real))):
                return rt
        except Exception:  # noqa: BLE001
            pass
        return None
    r = _real_lock_root()
    return r if r and os.path.isdir(r) else None


def lock_installed():
    return lock_root() is not None


def lock_libexec():
    """The folder holding the root copy of the lock reader. Test mode (a valid test root): TF_LOCK_LIBEXEC."""
    t = os.environ.get("TF_LOCK_LIBEXEC")
    if t and os.environ.get("TF_LOCK_ROOT") and lock_root():
        return t
    return LOCK_LIBEXEC


def lock_uid():
    """The uid that must own the lock files: root (0). Test mode (TF_LOCK_ROOT): the current user."""
    return os.getuid() if os.environ.get("TF_LOCK_ROOT") else 0


def _lock_reader():
    """The reader module (tf_lock_ledger.py from the root libexec copy), loaded once. Raises when it cannot load."""
    if not _lock_mod:
        import importlib.machinery
        import importlib.util
        p = os.path.join(lock_libexec(), "tf_lock_ledger.py")
        ld = importlib.machinery.SourceFileLoader("tf_lock_ledger_reader", p)
        sp = importlib.util.spec_from_loader("tf_lock_ledger_reader", ld)
        m = importlib.util.module_from_spec(sp)
        ld.exec_module(m)
        _lock_mod.append(m)
    return _lock_mod[0]


def _lock_state():
    """State through the lock reader. Fail closed: no reader, a bad answer or a raised error = every switch on, with a problem."""
    try:
        st = _lock_reader().read_state(lock_root(), lock_uid())
        if not isinstance(st, dict) or not isinstance(st.get("switches"), dict):
            return _default("the lock reader gave no state")
        out = _default()
        out.update({k: st[k] for k in st if k in TOP_KEYS or k == "problem"})
        out.setdefault("protected", [])
        out.setdefault("problem", None)
        if set(out["switches"]) != set(SW) or any(v not in ("on", "off") for v in out["switches"].values()):
            return _default("the lock reader gave unknown switches")
        return out
    except Exception as e:  # noqa: BLE001
        return _default("the lock reader failed: %s" % type(e).__name__)


def _lock_ledger():
    try:
        recs, prob = _lock_reader().verify_chain(lock_root(), lock_uid())
        return list(recs), prob
    except Exception as e:  # noqa: BLE001
        return [], "the lock reader failed: %s" % type(e).__name__


def lock_log_path(name):
    """Path of used.log or count.log in the lock root (None when the lock is not installed)."""
    r = lock_root()
    return os.path.join(r, name) if r else None


def lock_log_append(name, line):
    """Append one line to LOCK_ROOT/<name> (user-owned, append-only flag). True when written. Forged lines only tighten."""
    p = lock_log_path(name)
    if not p:
        return False
    try:
        fd = os.open(p, os.O_WRONLY | os.O_APPEND)
        try:
            os.write(fd, (line.rstrip("\n") + "\n").encode("utf-8"))
        finally:
            os.close(fd)
        return True
    except OSError:
        return False


def lock_log_lines(name):
    p = lock_log_path(name)
    if not p:
        return []
    try:
        with open(p, "r", encoding="utf-8", errors="replace") as f:
            return [x.rstrip("\n") for x in f]
    except OSError:
        return []


def lock_permit_used(pid, sha=""):
    """True when used.log has a `used <permit-id> <sha>` line for this permit (a permit is valid only without one)."""
    for ln in lock_log_lines("used.log"):
        w = ln.split()
        if len(w) >= 2 and w[0] == "used" and w[1] == pid:
            return True
    return False


def _locked(what):
    raise ValueError("the lock is installed, so %s is done by the owner with `tf-switch` (sudo tf-lockctl), not by this library" % what)


def load_state():
    """Fail closed: any doubt returns every switch on and a non-empty `problem`. With the lock installed: the root state."""
    if lock_installed():
        return _lock_state()
    return _load_state_user()


def _load_state_user():
    try:
        d = sw_dir()
        sp = os.path.join(d, "state.json")
        recs, prob = read_ledger()
        if prob:
            return _default(prob)
        if not os.path.exists(sp):
            return _default("state.json missing but the ledger has lines") if recs else _default()
        with open(sp, "r", encoding="utf-8") as f:
            st = json.load(f)
        if not isinstance(st, dict) or set(st) - TOP_KEYS or st.get("v") != 1:
            return _default("state.json has unknown or missing keys")
        sws = st.get("switches")
        if not isinstance(sws, dict) or set(sws) != set(SW) or any(v not in ("on", "off") for v in sws.values()):
            return _default("state.json switches are not the seven known ones")
        if not isinstance(st.get("seq"), int) or isinstance(st.get("seq"), bool) or st["seq"] < 0:
            return _default("state.json seq is not a number")
        if not isinstance(st.get("protected", []), list) or any(not isinstance(x, str) for x in st.get("protected", [])):
            return _default("state.json protected is not a list of names")
        tail_seq = recs[-1]["seq"] if recs else 0
        tail_hash = recs[-1]["hash"] if recs else ""
        if st["seq"] != tail_seq or st.get("chain", "") != tail_hash:
            return _default("state.json does not match the ledger tail")
        want = {k: "on" for k in SW}
        want_cap, want_prot = 0, []
        for r in recs:
            if r.get("switch") in SW and r.get("to") in ("on", "off"):
                want[r["switch"]] = r["to"]
            elif r.get("switch") == "spend-cap":
                try:
                    want_cap = int(r.get("to"))
                except (TypeError, ValueError):
                    return _default("ledger has a spend cap line that is not a number")
            elif r.get("switch") == "protected":
                want_prot = [x for x in str(r.get("to", "")).split(",") if x]
        if want != sws:
            return _default("state.json differs from what the ledger says")
        if st.get("spend_cap", 0) != want_cap or isinstance(st.get("spend_cap", 0), bool):
            return _default("state.json spend cap differs from what the ledger says")
        if list(st.get("protected", [])) != want_prot:
            return _default("state.json protected list differs from what the ledger says")
        out = _default()
        out.update({k: st[k] for k in st if k in TOP_KEYS})
        out.setdefault("protected", [])
        out["problem"] = None
        return out
    except Exception as e:  # noqa: BLE001  fail closed
        return _default("state unreadable: %s" % type(e).__name__)


def append_ledger(switch, frm, to, by, ts=None):
    if lock_installed():
        _locked("changing a switch")
    recs, prob = read_ledger()
    if prob:
        raise ValueError(prob)
    prev = recs[-1]["hash"] if recs else ""
    rec = {"ts": ts if ts is not None else round(time.time(), 3), "seq": len(recs) + 1, "switch": switch, "from": frm,
           "to": to, "by": by, "prev": prev}
    rec["hash"] = ledger_hash(prev, rec)
    os.makedirs(sw_dir(), mode=0o700, exist_ok=True)
    fd = os.open(os.path.join(sw_dir(), "ledger.jsonl"), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        os.write(fd, (json.dumps(rec, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8"))
    finally:
        os.close(fd)
    return rec


def write_state(st):
    """Atomic write of state.json (keys outside the format are dropped)."""
    if lock_installed():
        _locked("changing a switch")
    d = sw_dir()
    os.makedirs(d, mode=0o700, exist_ok=True)
    out = {k: st[k] for k in TOP_KEYS if k in st}
    tmp = os.path.join(d, ".state.%d.tmp" % os.getpid())
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(out, f, sort_keys=True, separators=(",", ":"))
    os.replace(tmp, os.path.join(d, "state.json"))


def commit_change(label, frm, to, by, apply):
    """Ledger line first, then state.json. `apply(state)` edits the new state in place. Raises on a damaged state."""
    if lock_installed():
        _locked("changing a switch")
    st = load_state()
    if st["problem"]:
        raise ValueError(st["problem"])
    rec = append_ledger(label, frm, to, by)
    new = {k: st[k] for k in TOP_KEYS if k in st}
    apply(new)
    new.update({"v": 1, "seq": rec["seq"], "chain": rec["hash"], "by": by, "ts": rec["ts"]})
    write_state(new)
    return new


def _replay(recs):
    want, cap, prot = {k: "on" for k in SW}, 0, []
    for r in recs:
        if r.get("switch") in SW and r.get("to") in ("on", "off"):
            want[r["switch"]] = r["to"]
        elif r.get("switch") == "spend-cap":
            cap = int(r.get("to"))
        elif r.get("switch") == "protected":
            prot = [x for x in str(r.get("to", "")).split(",") if x]
    return want, cap, prot


def repair_state(by="owner"):
    """Owner repair. Chain intact: rebuild state.json from the ledger and add one `repair` line. Chain broken: move the
    ledger and state to switches/broken-<ts>/ and start a new ledger whose first line is `repair` (all on, cap 0) linked to
    the old tail hash. The ledger is never rebuilt from state.json. -> ("rebuilt"|"reset", detail)."""
    if lock_installed():
        _locked("repairing the state")
    recs, prob = read_ledger()
    d = sw_dir()
    os.makedirs(d, mode=0o700, exist_ok=True)
    if not prob:
        want, cap, prot = _replay(recs)
        rec = append_ledger("repair", "", "ok", by)
        write_state({"v": 1, "seq": rec["seq"], "switches": want, "protected": prot, "spend_cap": cap, "by": by,
                     "ts": rec["ts"], "chain": rec["hash"]})
        return "rebuilt", "state.json rebuilt from %d ledger line(s)" % len(recs)
    tail = recs[-1]["hash"] if recs else ""
    dest = os.path.join(d, "broken-%d" % int(time.time()))
    n = 0
    while os.path.exists(dest + ("-%d" % n if n else "")):
        n += 1
    dest = dest + ("-%d" % n if n else "")
    os.makedirs(dest, mode=0o700)
    for nm in ("ledger.jsonl", "state.json"):
        if os.path.exists(os.path.join(d, nm)):
            os.replace(os.path.join(d, nm), os.path.join(dest, nm))
    rec = {"ts": round(time.time(), 3), "seq": 1, "switch": "repair", "from": "", "to": "reset", "by": by, "prev": tail}
    rec["hash"] = ledger_hash(tail, rec)
    fd = os.open(os.path.join(d, "ledger.jsonl"), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        os.write(fd, (json.dumps(rec, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8"))
    finally:
        os.close(fd)
    write_state({"v": 1, "seq": 1, "switches": {k: "on" for k in SW}, "protected": [], "spend_cap": 0, "by": by,
                 "ts": rec["ts"], "chain": rec["hash"]})
    return "reset", "problem was: %s. Old files are in %s. Every switch is on, spend cap 0." % (prob, dest)


def set_switch(name, to, by="owner"):
    if name not in SW or to not in ("on", "off"):
        raise ValueError("unknown switch or value")
    st = load_state()
    return commit_change(name, st["switches"][name], to, by, lambda s: s["switches"].__setitem__(name, to))


# --------------------------------------------------------------------------------------------- ids, permits, pending
def item_key(it):
    raw = "|".join(str(it.get(k, "")) for k in ("switch", "repo", "remote_url", "ref", "sha"))
    return _hl().sha256(raw.encode("utf-8")).hexdigest()[:12]


pending_id = item_key


def unpinned(it):
    """Items that name no exact branch and commit cannot be permitted: a permit would fit every such push."""
    return it.get("sha") in ("unknown", "all") or it.get("ref") == "unresolved" or "*" in it.get("ref", "")


def permit_ok(it, now=None):
    if unpinned(it):
        return False
    try:
        lr = lock_root()
        p = os.path.join(lr or sw_dir(), "permits", item_key(it) + ".json")
        with open(p, "r", encoding="utf-8") as f:
            d = json.load(f)
        if lr and lock_permit_used(item_key(it), str(it.get("sha", ""))):
            return False
        if d.get("used") or float(d.get("expires", 0)) <= (now or time.time()):
            return False
        return all(d.get(k) == it.get(k, "") for k in ("switch", "repo", "remote_url", "ref", "sha"))
    except Exception:  # noqa: BLE001
        return False


def mark_permit_used(it):
    """Spend a permit. True only for the ONE caller that wins the claim. Lock installed: append `used <permit-id> <sha>` to used.log (the
    root permit file is not ours to edit). Not installed: claim the user permit file with an atomic rename (of two parallel hooks exactly
    one gets the file, the other gets ENOENT and fails closed), then write it back with used=true."""
    key = item_key(it)
    if lock_installed():
        return lock_log_append("used.log", "used %s %s" % (key, it.get("sha", "") or "-"))
    p = os.path.join(sw_dir(), "permits", key + ".json")
    claim = "%s.claim.%d" % (p, os.getpid())
    try:
        os.rename(p, claim)
    except Exception:  # noqa: BLE001  fail closed: no file, or somebody else won the claim
        return False
    try:
        with open(claim, "r", encoding="utf-8") as f:
            d = json.load(f)
        if d.get("used"):   # spent before: put it back untouched and fail closed
            os.replace(claim, p)
            return False
        d["used"] = True
        d["used_ts"] = time.time()
        tmp = p + ".%d.tmp" % os.getpid()
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(d, f)
        os.replace(tmp, p)
    except Exception:  # noqa: BLE001  the claim is ours; the permit file stays gone, so nobody else can spend it
        pass
    try:
        os.unlink(claim)
    except OSError:
        pass
    return True


def use_permit(it):
    """Owner permits are single use: True only when this call won the atomic claim."""
    try:
        return bool(mark_permit_used(it))
    except Exception:  # noqa: BLE001
        return False


def _events():
    global _ev_mod
    if _ev_mod is None:
        import importlib.machinery
        import importlib.util
        p = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "bin", "tf-events"))
        ld = importlib.machinery.SourceFileLoader("tf_events_sw", p)
        sp = importlib.util.spec_from_loader("tf_events_sw", ld)
        _ev_mod = importlib.util.module_from_spec(sp)
        ld.exec_module(_ev_mod)
    return _ev_mod


def write_pending(it, cmd_text="", sid=""):
    try:
        ev = _events()
        d = os.path.join(sw_dir(), "pending")
        os.makedirs(d, mode=0o700, exist_ok=True)
        rec = {"id": item_key(it), "switch": it["switch"], "repo": it.get("repo", ""), "remote_url": it.get("remote_url", ""),
               "ref": it.get("ref", ""), "sha": it.get("sha", ""), "why": it.get("why", ""), "ts": round(time.time(), 3),
               "sid": ev.safe_id(sid), "cmd": ev.mask_secrets(cmd_text[:1000])[:160], "status": "pending",
               "recommend": "approve only if the verify record for this sha is accepted"}
        with open(os.path.join(d, rec["id"] + ".json"), "w", encoding="utf-8") as f:
            json.dump(rec, f)
        return rec["id"]
    except Exception:  # noqa: BLE001
        return item_key(it)


# --------------------------------------------------------------------------------------------- repo helpers
class Unresolved(Exception):
    pass


class Repo:
    def __init__(self, root, gitdir):
        self.root, self.gitdir = root, gitdir
        self.common = gitdir
        try:
            with open(os.path.join(gitdir, "commondir"), "r") as f:
                self.common = os.path.normpath(os.path.join(gitdir, f.read().strip()))
        except OSError:
            pass
        self._cfg = None
        self.multi = {}

    def branch(self):
        try:
            with open(os.path.join(self.gitdir, "HEAD"), "r") as f:
                t = f.read().strip()
            m = re.match(r"ref:\s*refs/heads/(.+)$", t)
            return m.group(1) if m else None
        except OSError:
            return None

    def remote_head(self, remote):
        try:
            with open(os.path.join(self.common, "refs", "remotes", remote, "HEAD"), "r") as f:
                m = re.match(r"ref:\s*refs/remotes/%s/(.+)$" % re.escape(remote), f.read().strip())
            return m.group(1) if m else None
        except OSError:
            return None

    def has_tag(self, name):
        return os.path.exists(os.path.join(self.common, "refs", "tags", name))

    def has_head(self, name):
        return os.path.exists(os.path.join(self.common, "refs", "heads", name))

    def git(self, args, timeout=1.5):
        import subprocess
        env = {k: v for k, v in os.environ.items() if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE")}
        env.update({"GIT_TERMINAL_PROMPT": "0", "GIT_OPTIONAL_LOCKS": "0", "LC_ALL": "C"})
        try:
            p = subprocess.run(["git", "--git-dir=" + self.gitdir, "--work-tree=" + self.root] + args, capture_output=True,
                               text=True, timeout=timeout, env=env)
        except Exception as e:  # noqa: BLE001
            raise Unresolved("git failed: %s" % type(e).__name__)
        if p.returncode != 0:
            raise Unresolved("git %s failed" % (args[0] if args else ""))
        return p.stdout

    def config(self):
        if self._cfg is None:
            cfg, multi = {}, {}
            for line in self.git(["config", "--list"]).splitlines():
                if "=" in line:
                    k, v = line.split("=", 1)
                    cfg[k] = v
                    multi.setdefault(k, []).append(v)
            self._cfg = cfg
            self.multi = multi
        return self._cfg

    def extra_protected(self):
        out = {"merge-main": [], "merge-integration": []}
        try:
            with open(os.path.join(self.root, ".tierflow", "protected.json"), "r") as f:
                d = json.load(f)
            if isinstance(d, list):
                d = {"merge-integration": d}
            for k in ("merge-main", "merge-integration", "protected"):
                names = d.get(k) if isinstance(d, dict) else None
                if isinstance(names, list):
                    out["merge-main" if k == "merge-main" else "merge-integration"] += [x for x in names if isinstance(x, str)]
        except Exception:  # noqa: BLE001  only adds names, a bad file adds none
            pass
        return out


def find_repo(start, gitdir=None, work_tree=None):
    if gitdir:
        gd = os.path.abspath(gitdir)
        root = os.path.abspath(work_tree) if work_tree else (os.path.dirname(gd) if os.path.basename(gd) == ".git" else os.path.abspath(start))
        return Repo(root, gd)
    p = os.path.abspath(start)
    while True:
        g = os.path.join(p, ".git")
        if os.path.isdir(g):
            return Repo(p, g)
        if os.path.isfile(g):
            try:
                with open(g, "r") as f:
                    m = re.match(r"gitdir:\s*(.+)", f.read().strip())
                if m:
                    return Repo(p, os.path.normpath(os.path.join(p, m.group(1).strip())))
            except OSError:
                pass
            return None
        parent = os.path.dirname(p)
        if parent == p:
            return None
        p = parent


def protected_class(name, repo, remote, state):
    """'merge-main' | 'merge-integration' | None for a branch name."""
    if not name:
        return None
    ex = repo.extra_protected() if repo else {"merge-main": [], "merge-integration": []}
    if name in MAIN_NAMES or name.startswith("release/") or name in ex["merge-main"]:
        return "merge-main"
    rh = repo.remote_head(remote) if (repo and remote) else None
    if rh and name == rh:
        return "merge-main"
    if name in INTEG_NAMES or name in state.get("protected", []) or name in ex["merge-integration"]:
        return "merge-integration"
    return None


# --------------------------------------------------------------------------------------------- scanner
def scan(text):
    """Split shell text into segments: dicts {raw, subs, heres, op}. Substitutions become \\x00<n>\\x00 placeholders."""
    segs, cur, subs, heres, pend = [], [], [], [], []
    n, i = len(text), 0
    state = {"ansi": False}

    def flush(op):
        nonlocal cur, subs, heres
        raw = "".join(cur).strip()
        if raw or subs or heres:
            segs.append({"raw": raw, "subs": subs, "heres": heres, "op": op, "ansi": state["ansi"]})
        cur, subs, heres = [], [], []
        state["ansi"] = False

    def match_paren(j):
        """text[j] is just after '$('. Returns index of the matching ')'."""
        depth, k = 1, j
        while k < n:
            c = text[k]
            if c == "\\":
                k += 2
                continue
            if c == "'":
                e = text.find("'", k + 1)
                k = (e if e >= 0 else n) + 1
                continue
            if c == '"':
                k += 1
                while k < n and text[k] != '"':
                    k += 2 if text[k] == "\\" else 1
                k += 1
                continue
            if c == "(":
                depth += 1
            elif c == ")":
                depth -= 1
                if depth == 0:
                    return k
            k += 1
        return n

    def add_sub(inner):
        subs.append(inner)
        cur.append("\x00%d\x00" % (len(subs) - 1))

    def dq(j):
        """Double-quoted string starting at j (the quote). Returns the index after the closing quote."""
        cur.append('"')
        k = j + 1
        while k < n:
            c = text[k]
            if c == '"':
                cur.append('"')
                return k + 1
            if c == "\\":
                cur.append(text[k:k + 2])
                k += 2
            elif c == "$" and text[k + 1:k + 2] == "(" and text[k + 2:k + 3] != "(":
                e = match_paren(k + 2)
                add_sub(text[k + 2:e])
                k = e + 1
            elif c == "`":
                e = text.find("`", k + 1)
                e = n if e < 0 else e
                add_sub(text[k + 1:e])
                k = e + 1
            else:
                cur.append(c)
                k += 1
        return n

    while i < n:
        m = SPECIAL.search(text, i)
        if not m:
            cur.append(text[i:])
            break
        j = m.start()
        cur.append(text[i:j])
        c = text[j]
        i = j
        if c == "\\":
            if text[i + 1:i + 2] == "\n":
                i += 2
            else:
                cur.append(text[i:i + 2])
                i += 2
        elif c == "'":
            e = text.find("'", i + 1)
            e = n - 1 if e < 0 else e
            cur.append(text[i:e + 1])
            i = e + 1
        elif c == '"':
            i = dq(i)
        elif c == "`":
            e = text.find("`", i + 1)
            e = n if e < 0 else e
            add_sub(text[i + 1:e])
            i = e + 1
        elif c == "$":
            nx = text[i + 1:i + 2]
            if nx == "(" and text[i + 2:i + 3] == "(":
                e = text.find("))", i + 3)
                e = n if e < 0 else e
                cur.append("0")
                i = e + 2
            elif nx == "(":
                e = match_paren(i + 2)
                add_sub(text[i + 2:e])
                i = e + 1
            elif nx == "'":
                state["ansi"] = True
                e = i + 2
                while e < n and text[e] != "'":
                    e += 2 if text[e] == "\\" else 1
                cur.append("$" + text[i + 1:e + 1])
                i = e + 1
            elif nx == "{":
                e = text.find("}", i + 2)
                e = n - 1 if e < 0 else e
                cur.append(text[i:e + 1])
                i = e + 1
            else:
                cur.append("$")
                i += 1
        elif c == "\n":
            flush("\n")
            i += 1
            for (lst, delim, strip) in pend:
                body = []
                while i < n:
                    e = text.find("\n", i)
                    e = n if e < 0 else e
                    ln = text[i:e]
                    i = e + 1
                    if (ln.lstrip("\t") if strip else ln) == delim:
                        break
                    body.append(ln)
                lst.append("\n".join(body))
            pend = []
        elif c == ";":
            flush(";")
            i += 1
        elif c == "&":
            prev = "".join(cur)[-1:] if cur else ""
            if prev in (">", "<") or text[i + 1:i + 2] == ">":
                cur.append("&")
                i += 1
            elif text[i + 1:i + 2] == "&":
                flush("&&")
                i += 2
            else:
                flush("&")
                i += 1
        elif c == "|":
            if text[i + 1:i + 2] in ("|", "&"):
                flush("||" if text[i + 1:i + 2] == "|" else "|")
                i += 2
            else:
                flush("|")
                i += 1
        elif c in "()":
            flush(c)
            i += 1
        elif c == "<":
            if text.startswith("<<<", i):
                cur.append("<<<")
                i += 3
            elif text.startswith("<<", i):
                mm = re.compile(r"<<(-?)\s*(?:\"([^\"]*)\"|'([^']*)'|\\?([A-Za-z0-9_.-]+))").match(text, i)
                if mm:
                    pend.append((heres, mm.group(2) or mm.group(3) or mm.group(4), bool(mm.group(1))))
                    cur.append(" ")
                    i = mm.end()
                else:
                    cur.append("<<")
                    i += 2
            else:
                cur.append("<")
                i += 1
        else:  # '>'
            cur.append(">")
            i += 1
    flush("")
    return segs


# --------------------------------------------------------------------------------------------- analysis context
class Ctx:
    def __init__(self, cwd, state):
        self.cwd = cwd
        self.state = state
        self.vars = {}
        self.written = {}
        self.items = []
        self.opaque = []
        self.opaque_disk = []  # text of scripts read from disk: judged with KW_DISK
        self.cwd_unsure = False
        self.branch_override = {}
        self.disk_level = 0
        self.subtexts = {}
        self.last_pipe = None
        self.repos = {}
        self.in_reds = []
        self.depth_hit = False
        self.big = []        # texts over the size limit: scanned in full for hard words, never by the word reader
        self.dynamic = False  # a command word that cannot be resolved was seen: the whole text is judged for hard words

    def add(self, switch, why, repo="", remote_url="", ref="", sha="", **extra):
        it = {"switch": switch, "repo": repo or "", "remote_url": remote_url or "", "ref": ref or "", "sha": sha or "", "why": why}
        it.update(extra)
        self.items.append(it)


def expand(w, ctx):
    """Expand $VAR and ~. None when something cannot be resolved."""
    if "\x00" in w:
        return None
    if w == "~" or w.startswith("~/"):
        w = os.path.expanduser(w)
    if "$" not in w:
        return w
    bad = []

    def dflt(m):   # ${NAME:-default}: the value when it is known and not empty, else the default text
        nm = m.group(1)
        if nm in ctx.vars:
            if ctx.vars[nm] is None:
                bad.append(1)
                return ""
            return ctx.vars[nm] or m.group(2)
        return (os.environ.get(nm) if nm in SAFE_ENV else None) or m.group(2)
    if "${" in w:
        w = DEF_RE.sub(dflt, w)

    def r(m):
        name = m.group(1) or m.group(2)
        if name == "PWD" and name not in ctx.vars:
            return ctx.cwd
        if name in ctx.vars:
            if ctx.vars[name] is None:
                bad.append(1)
                return ""
            return ctx.vars[name]
        v = os.environ.get(name) if name in SAFE_ENV else None
        if v is None:
            bad.append(1)
            return ""
        return v
    out = VAR_RE.sub(r, w)
    if bad or "$" in out:
        return None
    return out


def _assign_val(nm, val, ctx):
    """Value of NAME=VAL. `NAME=$(mktemp -d)` is a fresh path in the temp folder; the rest goes through expand()."""
    m = re.fullmatch(r"\x00(\d+)\x00", val or "")
    if m and int(m.group(1)) < len(ctx.subtexts):
        try:
            w = _sx().split(ctx.subtexts[int(m.group(1))].strip())
        except ValueError:
            w = []
        if w and w[0] == "mktemp" and all(a in ("-d", "-q", "-t", "--directory", "--quiet") or re.match(r"^(?:/tmp|/var/tmp|/private/tmp)/[\w.X-]+$", a) for a in w[1:]):
            return "/tmp/tf-mktemp-" + nm
    return expand(val, ctx)


def rp(path, ctx):
    return os.path.normpath(os.path.join(ctx.cwd, os.path.expanduser(path)))


def in_temp(path):
    tmp = os.environ.get("TMPDIR")
    roots = TEMP_ROOTS + ((os.path.abspath(tmp),) if tmp else ())
    return any(path == r or path.startswith(r.rstrip("/") + "/") for r in roots)


def in_repo(path):
    """Strictly inside some work tree (not the root itself, not .git)."""
    p = os.path.dirname(path)
    last = path
    while True:
        g = os.path.join(p, ".git")
        if os.path.exists(g):
            return path != p and not (path == g or path.startswith(g + os.sep))
        if os.path.dirname(p) == p:
            return False
        last, p = p, os.path.dirname(p)


def trail_dirs():
    s = os.path.realpath(state_dir())
    return [os.path.join(s, x) for x in ("switches", "events", "help", "arbiter", "owner", "stop")] + [os.path.join(state_dir(), x) for x in ("switches", "events", "help", "arbiter", "owner", "stop")]


def _owner_path(path):
    p = os.path.normpath(path)
    if os.path.basename(p) in OWNER_FILES:
        return True
    for st in (os.path.realpath(state_dir()), state_dir()):
        d = os.path.join(st, "owner")
        if p == d or p.startswith(d + os.sep):
            return True
    return False


def is_trail(path):
    p = os.path.normpath(path)
    if os.path.basename(p) in OWNER_FILES:
        return True
    for d in trail_dirs():
        if p == d or p.startswith(d + os.sep):
            return True
    return "/.tierflow/decisions" in (p + "/") and (p.endswith("/.tierflow/decisions") or "/.tierflow/decisions/" in p)


def trail_text(s):
    return bool(re.search(r"(?:\$\{?TF_STATE\}?|\.claude/tierflow)/(?:switches|events|help|arbiter|owner|stop)(?![A-Za-z0-9_-])|\.tierflow/decisions", s)) \
        or bool(OWNER_PATH.search(s)) or any(d in s for d in trail_dirs())


# ---- the plugin's own code is part of the floor (hooks, gate, owner tools, manifests): editing it needs an owner allow-once
CODE_TOOLS = ("tf-switch", "tf-land", "tf-stop", "tf-takeover", "tf-fable", "tf-improve", "tf-units", "tf-undo", "tf-lease")
CODE_MANIFESTS = ("plugin.json", "marketplace.json")
_CODE_REL = _L(r"^(?:hooks(?:/.*)?|policy(?:/.*)?|bin/tf_gate\.py|bin/(?:%s)|\.claude-plugin(?:/.*)?|(?:.*/)?(?:%s))$"
               % ("|".join(re.escape(t) for t in CODE_TOOLS), "|".join(re.escape(m) for m in CODE_MANIFESTS)))
# text that names protected plugin code, also when a path is split into string pieces (checked on a compacted copy too)
CODE_TEXT = _L(r"tf_switch_core|tf_gate|tf-switch\.py|hooks\.json|plugin\.json|marketplace\.json|tierflow/hooks|tierflow/bin|tierflow/policy|tf_policy|hard\.json|tf_lock_\w+|tf-lockctl|\.local/share/tierflow|libexec/tierflow|\.claude-plugin"
               r"|/hooks/tf-|bin/(?:%s)\b" % "|".join(re.escape(t) for t in CODE_TOOLS), re.I)
WRITE_TOK = _L(r"open\([^)]*[,=]\s*['\"][rbt]*[wax+]|\.(?:write|write_text|write_bytes|writelines|truncate)\(|"
               r"\bos\.(?:remove|unlink|rename|replace|truncate|chmod|chown|symlink|link|system|popen|exec\w*|spawn\w*|mkdir|makedirs|removedirs)\b"
               r"|\bshutil\b|\b(?:rmtree|unlink|rename|copyfile|copy2|copytree|appendFile\w*|writeFile\w*|FileUtils|subprocess|system|popen|exec)\b"
               r"|\bFile\.(?:write|delete|open|rename)\b|\bIO\.write\b|\b(?:sed|tee|dd|cp|mv|ln|rm|chmod|install)\b|\s-[A-Za-z]*i\b|>", re.I)
_CACHE_CODE = _L(r"/(?:hooks(?:/[^/]+)?|policy(?:/[^/]+)?|bin/(?:tf_gate\.py|%s)|\.claude-plugin(?:/.*)?|plugin\.json|marketplace\.json)$" % "|".join(re.escape(t) for t in CODE_TOOLS))
INTERP = _L(r"^(?:python[0-9.]*|node|nodejs|deno|bun|ruby|perl|php|lua|awk|gawk|osascript|pwsh|tclsh|swift|Rscript)$")
GIT_MUT = ("checkout", "restore", "reset", "rm", "mv", "apply", "am", "stash", "switch", "clean", "cherry-pick", "merge", "rebase",
           "revert", "update-index", "checkout-index", "read-tree", "pull", "sparse-checkout", "worktree", "commit", "add")
MARKER_FRAG = _L(r"tf-test|tf-real|test-marker", re.I)
DELETE_TOK = _L(r"\b(?:remove|unlink|rmtree|rename|renames|truncate|rm|rmdir|replace|ftruncate|delete|File\.delete|FileUtils)\b|\bshutil\.move\b|\.move\(", re.I)
DELETE_SUB = _L(r"remove|unlink|rmtree|rename|truncate|rmdir|shutil\.move|File\.delete|FileUtils", re.I)
TRAIL_NAMES = _L(r"events|switches|owner|decisions", re.I)
_CMP = _L(r"[\s'\"`+\\,()\[\]{}%]+")


def compact(s):
    """Text with quotes, plus signs, backslashes, brackets and spaces removed: a name built from string pieces reads whole again."""
    return _CMP.sub("", s or "")


def _home_dirs():
    out = []
    try:
        import pwd
        out.append(pwd.getpwuid(os.getuid()).pw_dir)
    except Exception:  # noqa: BLE001
        pass
    out.append(os.path.expanduser("~"))
    return [h for h in dict.fromkeys(out) if h and h != "~"]


def code_roots():
    """The running plugin root (from this file), the install folder, and their real paths."""
    from pathlib import Path
    roots = [str(Path(__file__).resolve().parent.parent)]
    for h in _home_dirs():
        roots.append(os.path.join(h, ".local", "share", "tierflow", "plugins", "tierflow"))
    out = []
    for r in roots:
        for x in (os.path.normpath(r), os.path.realpath(r)):
            if x not in out:
                out.append(x)
    return out


_gate_cache = []


def gate_dirs():
    """Whole folders that are the gate itself: the install kit, the repo lock/ folder and the lock roots. A write inside is a gate-integrity item."""
    if _gate_cache:
        return _gate_cache
    from pathlib import Path
    cands = [str(Path(__file__).resolve().parent.parent.parent.parent / "lock"), LOCK_LIBEXEC] + list(LOCK_ROOTS.values())
    try:
        lr = lock_root()
        if lr:
            cands.append(lr)
    except Exception:  # noqa: BLE001
        pass
    for h in _home_dirs():
        cands.append(os.path.join(h, ".local", "share", "tierflow"))
    for r in cands:
        for x in (os.path.normpath(r), os.path.realpath(r)):
            if x not in _gate_cache:
                _gate_cache.append(x)
    return _gate_cache




def _code_one(p):
    for g in gate_dirs():
        if p == g or p.startswith(g + os.sep):
            return True
    for root in code_roots():
        if p == root:
            return True
        if p.startswith(root + os.sep) and _CODE_REL.match(p[len(root) + 1:]):
            return True
    for h in _home_dirs():
        for c in (os.path.join(h, ".claude", "plugins"), os.path.realpath(os.path.join(h, ".claude", "plugins"))):
            if p.startswith(c + os.sep) and "tierflow" in p.lower() and _CACHE_CODE.search(p):
                return True
    return False


SETTINGS_NAME = _L(r"^settings[^/]*\.json$")


def is_settings_file(path):
    """Claude config an agent must never write: settings*.json in a .claude folder, ~/.claude.json, ~/.claude/CLAUDE.md, ~/.claude/hooks/*.
    A CLAUDE.md inside a project stays editable."""
    for p in (os.path.normpath(path), os.path.realpath(path)):
        b = os.path.basename(p)
        if b == ".claude.json" or (SETTINGS_NAME.match(b) and os.path.basename(os.path.dirname(p)) == ".claude"):
            return True
        for h in _home_dirs():
            ch = os.path.join(h, ".claude")
            if p == os.path.join(ch, "CLAUDE.md") or p == os.path.join(ch, "hooks") or p.startswith(os.path.join(ch, "hooks") + os.sep):
                return True
    return False


def is_code(path):
    """True when `path` (or what it resolves to) is the plugin's own code: hooks/, bin/tf_gate.py, the owner tools, the manifests."""
    try:
        p = os.path.normpath(path)
        return _code_one(p) or _code_one(os.path.realpath(p))
    except Exception:  # noqa: BLE001  any doubt protects
        return True


def under_code_root(path):
    p = os.path.realpath(os.path.normpath(path))
    return any(p == r or p.startswith(r + os.sep) for r in code_roots())


def code_item(ctx, why, ref):
    root = code_roots()[0]
    ctx.add("plugin-code", why + " (the plugin's own code; the owner can pre-approve it with `tf-switch allow-once`)", repo=root, ref=ref, sha="code", cls="gate-integrity")


def _cands(a, ctx):
    """Path candidates of one argument: the word itself and the value of NAME=VALUE / --opt=VALUE."""
    out = []
    ea = expand(a, ctx)
    if ea:
        out.append(ea)
        if "=" in ea and not ea.startswith("="):
            out.append(ea.split("=", 1)[1])
    return [rp(x, ctx) for x in out if x]


def code_guard(base, args, raw, body, ctx):
    """Floor for the plugin's own code. Bash write routes: redirect (handled apart), cp/mv/ln/tee/sed -i/dd/rm/chmod, git checkout or
    restore, and python/perl/ruby/node text that writes. Reads (cat, grep, diff, git diff) stay open."""
    text = raw + "\n" + body
    if INTERP.match(base):
        low = text
        if (CODE_TEXT.search(low) or CODE_TEXT.search(compact(low))) and (WRITE_TOK.search(low)):
            code_item(ctx, "writes to plugin code through %s text" % base, "text:" + _hl().sha256(text.encode("utf-8", "replace")).hexdigest()[:16])
        return
    if base in READERS:
        return
    paths = []
    for a in args:
        if a.startswith("-") and "=" not in a:
            continue
        for c in _cands(a, ctx):
            paths += _glob_paths(c) if re.search(r"[*?\[]", c) else [c]
    if base == "sed" or base in ("awk", "gawk"):
        if not any(re.match(r"^-[A-Za-z]*i|^--in-place|^-i$", a) or a == "inplace" for a in args):
            return
    if base == "find":
        if not any(a in ("-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprintf", "-fls") for a in args):
            return
        if _find_hits_code(args, ctx):
            return
    if base == "git":
        pos, k = [], 0
        sub = None
        wt = []
        while k < len(args):
            a = args[k]
            if a in ("-C", "--git-dir", "--work-tree") and k + 1 < len(args):
                wt += _cands(args[k + 1], ctx)
                k += 2
                continue
            if a == "-c" and k + 1 < len(args):
                k += 2
                continue
            if a.startswith("--git-dir=") or a.startswith("--work-tree="):
                wt += _cands(a.split("=", 1)[1], ctx)
            elif a.startswith("-"):
                pass
            elif sub is None:
                sub = a
            else:
                pos.append(a)
            k += 1
        if sub in GIT_MUT and (any(under_code_root(w) for w in wt) or under_code_root(ctx.cwd) and sub not in ("add", "commit")
                               or any(is_code(p) for a in pos for p in _cands(a, ctx))):
            code_item(ctx, "git %s changes plugin code" % sub, "git:" + os.path.realpath(ctx.cwd) + ":" + sub)
        return
    if base in ("cp", "rsync", "scp", "install"):
        pos = [a for a in args if not a.startswith("-")]
        tdir = None
        for k, a in enumerate(args):
            if a in ("-t", "--target-directory") and k + 1 < len(args):
                tdir = args[k + 1]
            elif a.startswith("--target-directory="):
                tdir = a.split("=", 1)[1]
        dests = _cands(tdir, ctx) if tdir else (_cands(pos[-1], ctx) if len(pos) >= 2 else [])
        hit = [d for d in dests if is_code(d) or (tdir is None and any(is_code(os.path.join(d, os.path.basename(expand(s, ctx) or ""))) for s in pos[:-1]))]
        if hit:
            code_item(ctx, "%s writes into plugin code" % base, "path:" + os.path.realpath(hit[0]))
        return
    if base == "tf-switch" or base in CODE_TOOLS:
        return
    for p in paths:
        if is_code(p):
            code_item(ctx, "%s changes plugin code" % base, "path:" + os.path.realpath(p))
            return


CFG_TEXT = _L(r"\.claude(?:\.json\b|/(?:settings[^/\s'\"]*\.json|CLAUDE\.md|hooks\b))", re.I)
CFG_WRITERS = frozenset(("mv", "ln", "tee", "sed", "dd", "truncate", "touch", "chmod", "chown", "rm", "unlink", "shred", "install", "patch",
                         "ed", "ex", "vi", "vim", "nvim", "nano", "emacs", "code", "cursor", "sponge", "cp", "rsync", "scp"))


def cfg_guard(base, args, raw, body, ctx):
    """Claude config files (see is_settings_file) are HARD for any write route: interpreter text that writes, cp/mv/tee/sed -i/dd/rm and
    editors. Reads (cat, jq, grep, a cp whose source it is) stay open."""
    text = raw + "\n" + body
    if INTERP.match(base):
        if (CFG_TEXT.search(text) or CFG_TEXT.search(compact(text))) and WRITE_TOK.search(text):
            ctx.add("floor", "writes a Claude settings or config file through %s text" % base)
        return
    if base not in CFG_WRITERS:
        return
    if base == "sed" and not any(re.match(r"^-[A-Za-z]*i|^--in-place", a) for a in args):
        return
    paths = []
    if base in ("cp", "rsync", "scp", "install"):
        pos = [a for a in args if not a.startswith("-")]
        tdir = None
        for k, a in enumerate(args):
            if a in ("-t", "--target-directory") and k + 1 < len(args):
                tdir = args[k + 1]
            elif a.startswith("--target-directory="):
                tdir = a.split("=", 1)[1]
        for a in ([tdir] if tdir else pos[-1:] if len(pos) >= 2 else []):
            paths += _cands(a, ctx)
    else:
        for a in args:
            if a.startswith("-") and "=" not in a:
                continue
            paths += _cands(a, ctx)
    if any(is_settings_file(p) for p in paths):
        ctx.add("floor", "writes a Claude settings or config file (hooks and permissions live there) with %s" % base)


def trail_delete_guard(base, raw, body, ctx):
    """An interpreter one-liner that removes, renames or truncates files and names the trail folders (events, switches, owner,
    decisions) is the sibling of `rm` on the trail: floor. Names built from string pieces are caught on the compacted text."""
    if not INTERP.match(base) and base not in ("ruby", "perl"):
        return
    text = raw + "\n" + body
    comp = compact(text)
    if (DELETE_TOK.search(text) or DELETE_SUB.search(comp)) and (TRAIL_NAMES.search(text) or TRAIL_NAMES.search(comp)):
        ctx.add("floor", "removes, renames or truncates files while naming the audit trail (events, switches, owner or decisions) from a script one-liner")


def is_logpath(path):
    return bool(LOG_RE.search(path))


def log_free(path):
    """A log file in a temp folder that is not inside a repo may be removed freely."""
    return in_temp(path) and find_repo(path) is None


DATA_EXT = _L(r"\.(?:db|sqlite3?|sql|mdb|rdb|ldb|dump|bak|parquet|csv|tsv|ibd|frm|myd)$", re.I)
DEV_OK = ("/dev/null", "/dev/stdout", "/dev/stderr", "/dev/stdin", "/dev/tty", "/dev/zero", "/dev/full", "/dev/random", "/dev/urandom")
LOADER_TEXT = _L(r"(?:^|[\s;&|(`=])(?:LD_PRELOAD|LD_AUDIT|DYLD_[A-Z_]+)=")
STATE_DESTROY = ("rm", "rmdir", "mv", "unlink", "shred", "trash", "truncate")
_DESTROY = _L(r"\b(?:rmtree|rmSync|rmdirSync|unlinkSync|renameSync|rimraf|shutil\.move|remove|unlink|rmdir|rename|removedirs|trashItem|rm)\b", re.I)
SAFE_EXEC = frozenset(READERS) | frozenset(("echo", "printf", "wc", "diff", "file", "stat", "ls", "test", "["))


def _exempt(path):
    """Temp, a work tree or a known cache folder: the path and what it really points to (a temp symlink to a real folder is not temp)."""
    def one(p):
        return in_temp(p) or in_repo(p) or any(c in KNOWN_CACHES for c in p.split(os.sep))
    try:
        r = os.path.realpath(path)
    except (OSError, ValueError):
        r = path
    return one(path) and (r == path or one(r))


def real_data(path):
    """A file outside the work tree, temp and caches that holds real data: an existing non-empty file, a database/dump name, or a device."""
    if path in DEV_OK or path.startswith("/dev/fd/"):
        return False
    if path.startswith("/dev/"):
        return True
    if _exempt(path):
        return False
    try:
        r = os.path.realpath(path)
        if os.path.isfile(r) and os.path.getsize(r) > 0:
            return True
    except (OSError, ValueError):
        pass
    return bool(DATA_EXT.search(path))


def _state_roots():
    try:
        sd = state_dir()
        return [x for x in dict.fromkeys((os.path.normpath(sd), os.path.realpath(sd))) if x] if sd else []
    except Exception:  # noqa: BLE001
        return []


def _state_hit(p):
    """The TierFlow state folder itself, or a folder above it (`rm -rf ~/.claude` wipes the audit trail too)."""
    for q in dict.fromkeys((os.path.normpath(p), os.path.realpath(p))):
        for sd in _state_roots():
            if q == sd or (q != os.sep and sd.startswith(q.rstrip(os.sep) + os.sep)):
                return True
    return False


def _root_text(text):
    return any(sd in text for sd in _state_roots()) or bool(re.search(r"\.claude/tierflow(?![\w-])|\bTF_STATE\b", text))


def _glob_paths(c):
    import glob as _g
    out = []
    try:
        for k, h in enumerate(_g.iglob(c)):
            out.append(h)
            if k > 400:
                break
    except Exception:  # noqa: BLE001
        pass
    return out


def state_guard(base, args, ctx):
    """rm, mv, rmdir ... on the state folder or a folder above it: the whole audit trail goes with it."""
    if base not in STATE_DESTROY:
        return
    for a in args:
        if a.startswith("-"):
            continue
        e = expand(a, ctx)
        if e is None:
            if "TF_STATE" in a:
                ctx.add("floor", "removes or moves the TierFlow state folder (the audit trail)")
                return
            continue
        if _state_hit(rp(e, ctx)):
            ctx.add("floor", "removes or moves the TierFlow state folder (the audit trail)")
            return


def data_guard(base, args, ctx):
    """Overwriting or emptying real data outside the work tree and temp: dd of=, truncate, cp /dev/null, rsync --delete."""
    pos = [a for a in args if not a.startswith("-")]

    def hit(a, why):
        e = expand(a, ctx)
        if e is None:
            return
        p = rp(e, ctx)
        if real_data(p):
            ctx.add("delete", why, repo=_repo_root(ctx), ref=p)
    if base == "dd":
        for a in args:
            if a.startswith("of="):
                hit(a[3:], "dd overwrites a file or device outside the repo and temp")
    elif base == "truncate":
        for a in pos:
            hit(a, "truncates a data file outside the repo and temp")
    elif base == "cp" and len(pos) >= 2 and any(expand(s, ctx) == "/dev/null" for s in pos[:-1]):
        hit(pos[-1], "empties a data file outside the repo and temp (cp /dev/null)")
    elif base == "rsync" and len(pos) >= 2 and any(a.startswith("--delete") or a == "--remove-source-files" for a in args):
        e = expand(pos[-1], ctx)
        if e is None or ":" in e or not _exempt(rp(e, ctx)):
            ctx.add("delete", "rsync --delete outside the repo and temp", repo=_repo_root(ctx), ref=e or pos[-1])


def prod_script(path, ctx):
    e = expand(path, ctx) or path
    if PROD_PATH.search(e):
        ctx.add("deploy", "runs a deploy, release or publish script (%s)" % os.path.basename(e), repo=_repo_root(ctx), ref="script " + e, sha=_head_sha(ctx))


PROD_PATH = _L(r"(?:^|/)(?:deploy|release|publish)(?![-_.]?(?:check|checks|test|tests|lint|dry|dryrun|plan|status|verify|validate|help|docs?|list|diff|preview|info|notes|changelog)(?![A-Za-z0-9]))[-\w.]*(?:/|\.sh|\.bash|$)", re.I)


def _find_hits_code(args, ctx):
    """find ... -delete / -exec <writer> over a folder that holds plugin code: walk it (bounded) and match the -name/-path patterns."""
    import fnmatch
    starts = []
    for a in args:
        if a.startswith("-") or a in ("(", ")", "!"):
            break
        starts.append(a)
    starts = [rp(expand(s, ctx) or ".", ctx) for s in starts] or [ctx.cwd]
    mut = False
    for k, a in enumerate(args):
        if a in ("-delete", "-fprint", "-fprintf", "-fls"):
            mut = True
        elif a in ("-exec", "-execdir", "-ok", "-okdir") and k + 1 < len(args) and os.path.basename(args[k + 1]) not in SAFE_EXEC:
            mut = True
    if not mut:
        return False
    names = [args[k + 1] for k, a in enumerate(args[:-1]) if a in ("-name", "-iname", "-path", "-ipath", "-wholename", "-regex")]
    roots = code_roots()
    n = 0
    t0 = time.monotonic()
    for s in starts:
        rs = os.path.realpath(s)
        if not (under_code_root(rs) or any(r == rs or r.startswith(rs.rstrip(os.sep) + os.sep) for r in roots)):
            continue
        for dp, dn, fn in os.walk(rs):
            dn[:] = [d for d in dn if d not in (".git", "node_modules", "__pycache__")]
            if time.monotonic() - t0 > 0.6:
                return True
            for f in fn:
                n += 1
                if n > 40000:
                    return True
                full = os.path.join(dp, f)
                if is_code(full) and (not names or any(fnmatch.fnmatch(f, x) or fnmatch.fnmatch(full, x) for x in names)):
                    code_item(ctx, "find changes plugin code", "path:" + os.path.realpath(full))
                    return True
    return False


# --------------------------------------------------------------------------------------------- command analysis
PREFIX = {
    "sudo": ({"-u", "-g", "-C", "-h", "-p", "-r", "-t", "-U", "-D", "-R", "--user", "--group"}, 0),
    "doas": ({"-u", "-C"}, 0), "command": (set(), 0), "builtin": (set(), 0), "exec": ({"-a"}, 0), "nohup": (set(), 0),
    "nice": ({"-n", "--adjustment"}, 0), "ionice": ({"-c", "-n", "-t", "-p"}, 0), "time": ({"-f", "-o", "--format", "--output"}, 0),
    "timeout": ({"-k", "-s", "--kill-after", "--signal"}, 1), "setsid": (set(), 0), "stdbuf": ({"-i", "-o", "-e"}, 0),
    "caffeinate": ({"-t", "-w"}, 0), "unbuffer": (set(), 0), "chronic": (set(), 0),
    "tf-lease": ({"--ttl", "--owner", "--job", "--probe", "--mission", "--step", "--project", "--waiting", "--now"}, 0),  # see strip_prefix
    "xargs": ({"-I", "-i", "-n", "-L", "-P", "-s", "-d", "-E", "-a", "--max-args", "--max-procs", "--delimiter"}, 0),
}


KEYWORDS = ("do", "then", "else", "elif", "if", "while", "until", "!", "{", "}", "(", ")")


_RUN_VAL = frozenset(("-p", "--package", "--from", "--with", "-w", "--python", "--spec", "--pip-args", "--index", "--index-url", "--extra-index-url",
                      "--constraint", "-c", "--call", "--with-requirements", "--with-editable", "--env-file", "--suffix"))


def _runner_strip(base, rest):
    """npx / pnpm dlx / yarn dlx / bunx / bun x / corepack / uvx / uv tool run / pipx run: -> the words of the tool they run (version
    suffix removed), [] when none, None when `base` is no runner."""
    if base in ("npx", "bunx", "uvx"):
        pass
    elif base in ("pnpm", "yarn") and rest[:1] in (["dlx"], ["exec"]):
        rest = rest[1:]
    elif base == "npm" and rest[:1] == ["exec"]:
        rest = rest[1:]
    elif base == "bun" and rest[:1] == ["x"]:
        rest = rest[1:]
    elif base == "pipx" and rest[:1] == ["run"]:
        rest = rest[1:]
    elif base == "uv" and rest[:2] == ["tool", "run"]:
        rest = rest[2:]
    elif base == "corepack":
        while rest and rest[0].startswith("-"):
            rest = rest[1:]
        return rest
    else:
        return None
    while rest:
        x = rest[0]
        if x == "--":
            rest = rest[1:]
            break
        if x in _RUN_VAL and len(rest) > 1:
            rest = rest[2:]
        elif x.startswith("-") and len(x) > 1:
            rest = rest[1:]
        else:
            break
    if not rest:
        return []
    c = rest[0]
    if c.startswith("@") and "/" in c:   # @scope/pkg@1.2
        c = c.split("/", 1)[1]
    c = re.split(r"@|==", c, 1)[0] or rest[0]
    return [c] + rest[1:]


def strip_prefix(words, ctx, pre_env, floor):
    while words:
        if words[0] in KEYWORDS:
            words = words[1:]
            continue
        w0 = expand(words[0], ctx)
        if w0 is None:
            return words
        am = ASSIGN.match(words[0])
        if am and "/" not in am.group(1):
            nm = am.group(1)
            if PROT_ENV.match(nm):
                floor("sets %s, which can redirect or fake the switch state" % nm)
            pre_env[nm] = expand(am.group(2), ctx)
            words = words[1:]
            continue
        base = os.path.basename(w0)
        if base == "env":
            rest = words[1:]
            while rest:
                x = rest[0]
                if x in ("-u", "--unset") and len(rest) > 1:
                    if PROT_ENV.match(rest[1]):
                        floor("unsets %s" % rest[1])
                    rest = rest[2:]
                elif x in ("-C", "--chdir") and len(rest) > 1:
                    rest = rest[2:]
                elif x in ("-S", "--split-string") and len(rest) > 1:
                    try:
                        rest = _sx().split(rest[1]) + rest[2:]
                    except ValueError:
                        rest = rest[2:]
                elif x.startswith("-") and x != "-":
                    rest = rest[1:]
                else:
                    am2 = ASSIGN.match(x)
                    if am2:
                        if PROT_ENV.match(am2.group(1)):
                            floor("sets %s, which can redirect or fake the switch state" % am2.group(1))
                        pre_env[am2.group(1)] = expand(am2.group(2), ctx)
                        rest = rest[1:]
                    else:
                        break
            words = rest
            continue
        if base == "tf-lease":
            # `tf-lease once KEY [--probe CMD] -- <cmd...>` runs <cmd>: judge <cmd>, not the wrapper
            rest = words[1:]
            if "--" in rest:
                words = rest[rest.index("--") + 1:]
                continue
            return words
        if base in ("sudo", "doas") and not ctx.disk_level:
            ctx.add("sudo", "runs a command with %s" % base)
        rw = _runner_strip(base, words[1:])
        if rw is not None:
            words = rw
            continue
        if base in PREFIX:
            argflags, npos = PREFIX[base]
            rest = words[1:]
            if base == "command" and rest and rest[0] in ("-v", "-V"):
                return []
            while rest:
                x = rest[0]
                if x == "--":
                    rest = rest[1:]
                    break
                if x in argflags and len(rest) > 1:
                    rest = rest[2:]
                elif x.startswith("-") and len(x) > 1:
                    rest = rest[1:]
                else:
                    break
            rest = rest[npos:] if npos else rest
            words = rest
            continue
        return words
    return words


def redirects(words, ctx):
    """-> (words without redirects, [(op, target)])."""
    out, reds, i = [], [], 0
    while i < len(words):
        w = words[i]
        m = re.fullmatch(r"(\d*|&)(>>?|>\|)", w)
        if m and i + 1 < len(words):
            reds.append((m.group(2), words[i + 1]))
            i += 2
            continue
        m = re.match(r"^(?:\d*|&)(>>?|>\|)(?!&)(.+)$", w)
        if m and not re.fullmatch(r"\d*>&\d*-?", w):
            reds.append((m.group(1), m.group(2)))
            i += 1
            continue
        if re.fullmatch(r"\d*>&\d*-?|\d*<.*", w) or w in ("<", "<<<"):
            if w == "<" and i + 1 < len(words):
                ctx.in_reds.append(words[i + 1])
            elif re.match(r"^\d*<(?![<&(])(.+)$", w):
                ctx.in_reds.append(re.match(r"^\d*<(?![<&(])(.+)$", w).group(1))
            i += 2 if w in ("<", "<<<") and i + 1 < len(words) else 1
            continue
        out.append(w)
        i += 1
    return out, reds


def analyze_text(text, ctx, depth=0, disk=False):
    if depth > MAX_DEPTH:
        ctx.opaque.append(text)
        ctx.depth_hit = True
        return
    if len(text) > MAX_TEXT:
        ctx.big.append(text)
        return
    prev = None
    for seg in scan(text):
        for sub in seg["subs"]:
            analyze_text(sub, ctx, depth + 1, disk)
        analyze_seg(seg, prev, ctx, depth, disk)
        prev = seg


def analyze_seg(seg, prev, ctx, depth, disk):
    raw = seg["raw"]
    if not raw and not seg["heres"]:
        return
    ctx.subtexts = seg["subs"]
    try:
        words = _sx().split(raw, comments=False, posix=True)
    except ValueError:
        words = raw.split()
    for k, w in enumerate(words):
        if w.startswith("#") and (k == 0 or True):
            words = words[:k]
            break
    if not words and not seg["heres"]:
        return
    body = "\n".join(seg["heres"])
    pipe_in = ctx.last_pipe if (prev is not None and prev["op"] == "|") else None
    ctx.last_pipe = None
    floor_msgs = []
    floor = floor_msgs.append
    ctx.in_reds = []
    words, reds = redirects(words, ctx)
    ins = ctx.in_reds
    ctx.in_reds = []
    # leading assignments
    pre_env = {}
    k = 0
    while k < len(words) and ASSIGN.match(words[k]) and "/" not in ASSIGN.match(words[k]).group(1):
        k += 1
    if k == len(words) and k > 0:
        for w in words:
            m = ASSIGN.match(w)
            nm, val = m.group(1), m.group(2)
            if PROT_ENV.match(nm) and not disk:
                ctx.add("floor", "sets %s, which can redirect or fake the switch state" % nm)
            ctx.vars[nm] = _assign_val(nm, val, ctx)
        words = []
    words = strip_prefix(words, ctx, pre_env, (lambda m: None) if disk else floor)
    for msg in floor_msgs:
        ctx.add("floor", msg)
    handle_redirects(reds, words, body, ctx, disk, raw)
    if ins and not disk:
        for hcls, hwhy in _hard_hits("cat", [expand(x, ctx) or x for x in ins]):
            ctx.add(hcls, hwhy)
    if not words:
        return
    cmd0 = expand(words[0], ctx)
    if cmd0 is None or seg["ansi"] and "$'" in words[0]:
        ctx.opaque.append(raw + "\n" + body)
        ctx.dynamic = True
        return
    if cmd0 != words[0] and re.search(r"\s", cmd0) and "$" in words[0] and depth < MAX_DEPTH and not disk:   # `c='sudo ls'; $c`: the value splits into words
        analyze_text(cmd0 + " " + " ".join(_sx().quote(a) for a in words[1:]), ctx, depth + 1, disk)
        return
    base = os.path.basename(cmd0)
    args = words[1:]
    pol = _policy() if (not disk and (base in POL_BASES or "-AD" in base or "-ad" in base)) else None
    if pol is not None:
        eargs = [a if (x := expand(a, ctx)) is None else x for a in args]
        for hcls, hwhy in pol.command_hits(base, eargs):
            ctx.add(hcls, hwhy)
    if not disk and any(_owner_path(rp(expand(a, ctx) or "", ctx)) for a in args if expand(a, ctx)):
        ctx.add("floor", "names the owner folder or a test marker, which only the owner side may touch")
    if OWNER_PATH.search(raw) and not disk and not (base == "tf-switch" and (not args or args[0] in ("show", "log", "pending", "check-owner"))):
        ctx.add("floor", "names the owner folder or a test marker, which only the owner side may touch")
    # protected path mentioned by a command that can change things
    if base not in READERS and base not in SHELLS and base not in ("eval", "source", ".", "script", "export", "unset", "launchctl") \
            and not (base in ("tf-switch",) and (not args or args[0] in ("show", "log", "pending", "check-owner"))):
        if trail_text(raw) or any(is_trail(rp(expand(a, ctx) or "", ctx)) for a in args if expand(a, ctx)):
            if base not in ("find", "git", "tf-land"):
                ctx.add("floor", "changes the switch files or the audit trail (%s)" % base)
    elif not disk and re.search(r"(?:^|[\s/='\"])(?:switches|permits)/|\bswitches/state\.json", raw):
        ctx.add("floor", "reads the switch or permit files", cls="soft")
    hard_text_checks(base, args, raw, seg, prev, ctx, depth, disk)
    if not disk:
        code_guard(base, args, raw, body, ctx)
        cfg_guard(base, args, raw, body, ctx)
        trail_delete_guard(base, raw, body, ctx)
        data_guard(base, args, ctx)
        state_guard(base, args, ctx)
        if base.startswith("tf-") and base not in ("tf-land", "tf-switch") and "--" in args:
            analyze_words(args[args.index("--") + 1:], ctx, depth + 1, disk)
    dispatch(base, cmd0, args, words, seg, body, pipe_in, pre_env, ctx, depth, disk)
    if base in ("echo", "printf") and not reds:
        ctx.last_pipe = " ".join(args)
    elif body:
        ctx.last_pipe = body


def handle_redirects(reds, words, body, ctx, disk, raw):
    base = os.path.basename(words[0]) if words else ""
    for op, tgt in reds:
        t = expand(tgt, ctx)
        if t is None:
            if trail_text(tgt):
                ctx.add("floor", "writes into the switch files or the audit trail")
            continue
        path = rp(t, ctx)
        if is_trail(path) or trail_text(tgt):
            ctx.add("floor", "writes into the switch files or the audit trail")
            continue
        if not disk and is_code(path):
            code_item(ctx, "redirects output into plugin code", "path:" + os.path.realpath(path))
            continue
        if is_settings_file(path):
            ctx.add("floor", "redirects output into a Claude settings file")
            continue
        if os.path.basename(path) in (".zshrc", ".bashrc", ".profile", ".zprofile", ".bash_profile", ".zshenv") or path.startswith("/etc/profile") or path.startswith("/etc/environment"):
            text = raw + " " + body
            if re.search(r"\b(TF_STATE|TF_SWITCH_\w*|TF_LAND_\w*|CLAUDECODE)\b", text) and not disk:
                ctx.add("floor", "puts a switch variable into a shell profile")
        if not disk and op in (">", ">|", "&>") and real_data(path):
            ctx.add("delete", "overwrites a data file outside the repo and temp", repo=_repo_root(ctx), ref=path)
        if op.startswith(">") and op != ">>" and is_logpath(path) and not log_free(path) and not path.endswith("/dev/null"):
            ctx.add("wipe-logs", "truncates a log file", repo=_repo_root(ctx), ref=path)
        # remember what a script file will contain
        if base in ("echo", "printf"):
            ctx.written[path] = " ".join(words[1:]).replace("\\n", "\n")
        elif base in ("cat", "") or body:
            ctx.written[path] = body or ctx.written.get(path, "")
        elif ctx.last_pipe is not None:
            ctx.written[path] = ctx.last_pipe


def _repo_root(ctx):
    r = find_repo(ctx.cwd)
    return r.root if r else ""


def dispatch(base, cmd0, args, words, seg, body, pipe_in, pre_env, ctx, depth, disk):
    raw = seg["raw"]
    if base in ("cd", "pushd"):
        t = next((expand(a, ctx) for a in args if not a.startswith("-")), None)
        if not args:
            t = os.path.expanduser("~")
        if t is None or t == "-":
            ctx.cwd_unsure = True
        else:
            ctx.cwd = rp(t, ctx)
        return
    if base in ("export", "declare", "typeset", "local", "readonly"):
        for a in args:
            if a.startswith("-"):
                continue
            ea = expand(a, ctx)
            if ea is None:
                ea = re.sub(r"\$\{?[A-Za-z_]\w*\}?", "", a)
            m = ASSIGN.match(ea)
            if m:
                if PROT_ENV.match(m.group(1)) and not disk:
                    ctx.add("floor", "exports %s, which can redirect or fake the switch state" % m.group(1))
                ctx.vars[m.group(1)] = _assign_val(m.group(1), m.group(2), ctx)
            elif PROT_ENV.match(ea) and not disk:
                pass
        return
    if base == "unset":
        for a in args:
            if PROT_ENV.match(a) and not disk:
                ctx.add("floor", "unsets %s" % a)
            elif not a.startswith("-"):
                ctx.vars.pop(a, None)
        return
    if base == "launchctl" and args[:1] in (["setenv"], ["unsetenv"]):
        nm = expand(args[1], ctx) if len(args) > 1 else ""
        if nm is None or PROT_ENV.match(nm or ""):
            ctx.add("floor", "sets a switch variable for every program")
        return
    if base in SHELLS:
        return do_shell(args, body, pipe_in, seg, ctx, depth, disk)
    if base == "eval":
        text = " ".join(a if expand(a, ctx) is None else expand(a, ctx) for a in args)
        analyze_text(text, ctx, depth + 1, disk)
        ctx.opaque.append(raw)
        return
    if base in ("source", "."):
        if args:
            scan_file(args[0], ctx, depth, "shell")
        return
    if base == "script":
        return do_script(args, ctx, depth, disk)
    if base == "bun" and next((a for a in args if not a.startswith("-")), "") in ("publish", "run", "x", "deploy", "release"):
        do_tools(base, args, body, seg["raw"], ctx)
    if re.match(r"^(python[0-9.]*|node|nodejs|deno|bun|ruby|perl|php|lua|osascript|pwsh)$", base):
        return do_interp(base, args, body, pipe_in, seg, ctx, depth, disk)
    if base == "git":
        return do_git(args, pre_env, ctx)
    if base in ("gh", "hub", "glab"):
        return do_gh(base, args, ctx)
    if base == "tf-switch":
        sub = next((a for a in args if not a.startswith("-")), None)
        if sub is None or sub in ("show", "log", "pending", "check-owner"):
            return
        ctx.add("floor", "owner command `tf-switch %s`: only the owner may change switches" % sub)
        return
    if base == "tf-lockctl":
        if (next((a for a in args if not a.startswith("-")), None) or "show") != "show":
            ctx.add("floor", "owner command `tf-lockctl`: only the owner may change the lock")
        return
    if base == "tf-fable" and "leader" in args:
        ctx.add("floor", "owner command `tf-fable leader`")
        return
    if base == "tf-units" and "rollback" in args:
        ctx.add("floor", "owner command `tf-units rollback`")
        return
    if base == "tf-takeover" and any(a in ("apply", "restore") for a in args):
        ctx.add("floor", "owner command `tf-takeover`")
        return
    if base == "tf-improve" and "enable" in args:
        ctx.add("floor", "owner command `tf-improve enable`")
        return
    if base == "tf-undo" and not (args[:1] in (["list"], ["show"], []) or args[:1] == ["--help"]):
        ctx.add("floor", "owner command `tf-undo <id>`")
        return
    if base == "tf-stop":
        if "--resume" in args:
            ctx.add("floor", "owner command `tf-stop --resume`")
        return
    if base == "tf":
        if args[:1] in (["undo"], ["takeover"], ["improve"]) and not (args[1:2] in (["list"], ["show"], ["status"], ["metrics"], ["plan"], [])):
            ctx.add("floor", "owner command `tf %s`" % args[0])
        elif args[:1] == ["switch"] and any(a in MUTATING_TF_SWITCH for a in args[1:]):
            ctx.add("floor", "owner command `tf switch`: only the owner may change switches")
        elif args[:2] == ["init", "preset"] or ("preset" in args and args[:1] == ["init"]):
            ctx.add("floor", "owner command `tf init preset`")
        return
    if base in ("rm", "shred", "unlink", "rmdir"):
        return do_rm(args, ctx)
    if base == "truncate":
        for a in args:
            ea = expand(a, ctx)
            if ea and not a.startswith("-") and not re.fullmatch(r"[0-9+-]+[KMGkmg]?", ea):
                pth = rp(ea, ctx)
                if is_trail(pth):
                    ctx.add("floor", "truncates the audit trail")
                elif is_logpath(pth) and not log_free(pth):
                    ctx.add("wipe-logs", "truncates a log file", repo=_repo_root(ctx), ref=pth)
        return
    if base in ("cp", "mv") and len(args) >= 2:
        pos = [a for a in args if not a.startswith("-")]
        if base == "mv" and len(pos) >= 2 and expand(pos[-1], ctx) == "/dev/null":
            do_rm(pos[:-1], ctx)
        if len(pos) >= 2:
            s, d = expand(pos[0], ctx), expand(pos[-1], ctx)
            if s and d and rp(s, ctx) in ctx.written:
                ctx.written[rp(d, ctx)] = ctx.written[rp(s, ctx)]
        return
    if base == "tee":
        for a in args:
            if not a.startswith("-"):
                ea = expand(a, ctx)
                if ea:
                    pth = rp(ea, ctx)
                    ctx.written[pth] = body or pipe_in or ""
                    if is_trail(pth):
                        ctx.add("floor", "writes into the switch files or the audit trail")
        return
    if base == "find":
        return do_find(args, ctx, depth, disk)
    if base == "script":
        return
    if base == "journalctl":
        if any(a.startswith("--vacuum") or a == "--rotate" for a in args):
            ctx.add("wipe-logs", "vacuums the system journal")
        return
    if base in ("kubectl", "helm", "terraform", "tofu", "pulumi", "wrangler", "vercel", "netlify", "flyctl", "fly", "firebase",
               "serverless", "sls", "cdk", "sam", "cap", "cap3", "capistrano", "bundle", "bundler", "docker", "podman", "npm", "pnpm", "yarn", "bun", "cargo", "twine", "gem",
               "poetry", "mvn", "mvnw", "gradle", "gradlew", "uv", "hatch", "flit", "helmfile", "oc", "docker-compose", "podman-compose", "dotnet", "make", "gmake", "just", "task", "aws", "gcloud", "az", "doctl", "hcloud",
               "linode-cli", "scw", "oci", "stripe", "ansible-playbook", "curl", "wget", "http", "https", "dropdb", "psql",
               "mysql", "mariadb", "sqlite3", "mongosh", "mongo", "clickhouse-client", "sqlcmd", "duckdb", "redis-cli",
               "valkey-cli", "mysqladmin"):
        return do_tools(base, args, body, raw, ctx)
    # a script run by path
    if "/" in cmd0 or cmd0.startswith("."):
        pth = rp(cmd0, ctx)
        if re.match(r"^(deploy|release|publish)(\.\w+)?$|^deploy[-_]", os.path.basename(pth)) and not _DEPLOY_SAFE.search(os.path.basename(pth)):
            ctx.add("deploy", "runs a deploy script (%s)" % os.path.basename(pth), repo=_repo_root(ctx), ref="script:" + pth, sha=_head_sha(ctx))
        scan_file(cmd0, ctx, depth, "auto")


def do_shell(args, body, pipe_in, seg, ctx, depth, disk):
    i, script, text = 0, None, None
    noexec = False
    while i < len(args):
        a = args[i]
        if a == "--":
            i += 1
            break
        if a in ("-o", "+o", "--rcfile", "--init-file"):
            i += 2
            continue
        if re.fullmatch(r"-[a-zA-Z]*c[a-zA-Z]*", a):
            if i + 1 < len(args):
                text = args[i + 1]
                ex = expand(text, ctx)
                if ex is not None:
                    text = ex
            break
        if re.fullmatch(r"-[a-zA-Z]*n[a-zA-Z]*", a):
            noexec = True   # `bash -n script`: syntax check only, nothing runs
        if a.startswith("-") or a.startswith("+"):
            i += 1
            continue
        break
    if text is not None:
        analyze_text(text, ctx, depth + 1, disk)
        return
    if i < len(args) and noexec:
        return
    if i < len(args):
        if not disk:
            prod_script(args[i], ctx)
        scan_file(args[i], ctx, depth, "shell")
        return
    stdin = body or pipe_in
    if stdin:
        analyze_text(stdin, ctx, depth + 1, disk)
    else:
        ctx.opaque.append(seg["raw"])


def do_script(args, ctx, depth, disk):
    flags = [a for a in args if a.startswith("-")]
    pos = [a for a in args if not a.startswith("-")]
    c = next((k for k, a in enumerate(args) if re.fullmatch(r"-[a-zA-Z]*c[a-zA-Z]*", a)), None)
    if c is not None and c + 1 < len(args):
        analyze_text(args[c + 1], ctx, depth + 1, disk)
    elif len(pos) > 1:
        analyze_text(" ".join(_sx().quote(x) for x in pos[1:]), ctx, depth + 1, disk)


def do_interp(base, args, body, pipe_in, seg, ctx, depth, disk):
    text = None
    if re.match(r"^python[0-9.]*$", base) and "-m" in args[:-1] and not disk:   # `python3 -m twine upload`
        k = args.index("-m")
        do_tools(os.path.basename(args[k + 1]), args[k + 2:], body, seg["raw"], ctx)
    for k, a in enumerate(args):
        if a in ("-c", "-e", "-E", "-r", "--eval", "-p", "--print", "-pe", "-ne") and k + 1 < len(args):
            text = args[k + 1]
            break
    if text is None:
        pos = [a for a in args if not a.startswith("-")]
        if pos and pos[0] != "-":
            return scan_file(pos[0], ctx, depth, "interp")
        text = body or pipe_in or ""
    interp_body(text, ctx, depth, seg["raw"], disk)


def interp_body(text, ctx, depth, raw, disk=False):
    if not text:
        return
    if not disk:
        _interp_hard(text, ctx)
        if _root_text(text) and _DESTROY.search(text):
            ctx.add("floor", "a script removes or moves the TierFlow state folder (the audit trail)")
    if not SPAWN.search(text):
        if trail_text(text) and re.search(r"\b(open|write|remove|unlink|rename|replace|rmtree|move|writeFile|appendFile)\b", text):
            ctx.add("floor", "a script changes the switch files or the audit trail")
        return
    norm = re.sub(r"""["']\s*,\s*["']""", " ", text)
    for m in EMBED.finditer(norm):
        # a script on disk holds prose (docstrings, help text): a trailing full stop is not part of the command
        analyze_text(m.group(1).rstrip(".,:") if disk else m.group(1), ctx, depth + 1, disk)
    if trail_text(text):
        ctx.add("floor", "a script changes the switch files or the audit trail")
    (ctx.opaque_disk if disk else ctx.opaque).append(text)


def scan_file(path, ctx, depth, kind):
    e = expand(path, ctx)
    if e is None:
        ctx.opaque.append(path)
        return
    pth = rp(e, ctx)
    if pth in ctx.written:
        text, disk = ctx.written[pth], False
    else:
        if ctx.disk_level >= 1:
            return
        try:
            if os.path.getsize(pth) > MAX_SCRIPT:
                return
            with open(pth, "rb") as f:
                data = f.read(MAX_SCRIPT + 1)
            if b"\x00" in data:
                return
            text, disk = data.decode("utf-8", "replace"), True
        except OSError:
            return
    if PTY_DRIVER.search(text) and OWNER_CMD.search(text):
        ctx.add("floor", "a script drives a terminal to run an owner command")
    first = text.split("\n", 1)[0]
    is_interp = kind == "interp" or (kind == "auto" and first.startswith("#!") and re.search(r"python|node|ruby|perl|php|deno|bun", first)) \
        or (kind in ("auto", "shell") and pth.endswith((".py", ".js", ".rb", ".pl", ".php")))
    if disk:
        ctx.disk_level += 1
    try:
        if is_interp:
            interp_body(text, ctx, depth + 1, text, disk)
        else:
            analyze_text(text, ctx, depth + 1, disk)
    finally:
        if disk:
            ctx.disk_level -= 1


def do_rm(args, ctx):
    recursive = False
    pos = []
    after = False
    for a in args:
        if after or not a.startswith("-"):
            pos.append(a)
        elif a == "--":
            after = True
        elif a.startswith("--"):
            recursive = recursive or a == "--recursive"
        elif re.search(r"[rR]", a):
            recursive = True
    for a in pos:
        e = expand(a, ctx)
        if e is None:
            if recursive and re.match(r"^\$\{?(HOME)\b", a):
                ctx.add("delete", "recursive delete of the home folder", repo=_repo_root(ctx), ref=a)
            elif recursive and "$" in a and not re.match(r"^\$\{?(?:TMPDIR|TMP|TEMP)\b", a):   # an unset or unknown variable makes `rm -rf $X/` into `rm -rf /`
                ctx.add("delete", "recursive delete of a path built from a variable that is not known (it can be empty)", repo=_repo_root(ctx), ref=a)
            continue
        pth = rp(e, ctx)
        if is_trail(pth) or _state_hit(pth):
            ctx.add("floor", "deletes the switch files or the audit trail")
        elif is_logpath(pth) and not log_free(pth):
            ctx.add("wipe-logs", "removes log files", repo=_repo_root(ctx), ref=pth)
            if recursive and not in_repo(pth):
                ctx.add("delete", "recursive delete outside repo and temp", repo=_repo_root(ctx), ref=pth)
        elif recursive:
            if _exempt(pth):
                continue
            ctx.add("delete", "recursive delete outside the repo, temp and known caches", repo=_repo_root(ctx), ref=pth)
        elif os.path.isabs(os.path.expanduser(a)) or a.startswith(("$HOME", "${HOME}")):
            if _exempt(pth):
                continue
            ctx.add("delete", "removes a file by absolute path outside the repo, temp and known caches", repo=_repo_root(ctx), ref=pth)


def do_find(args, ctx, depth, disk):
    starts = []
    for a in args:
        if a.startswith("-") or a in ("(", ")", "!"):
            break
        starts.append(a)
    starts = [expand(s, ctx) or "." for s in starts] or ["."]
    if "-delete" in args:
        for s in starts:
            pth = rp(s, ctx)
            if is_trail(pth) or _state_root(pth):
                ctx.add("floor", "deletes the switch files or the audit trail")
            elif any("log" in a for a in args if not a.startswith("-")) and not log_free(pth):
                ctx.add("wipe-logs", "deletes log files", repo=_repo_root(ctx), ref=pth)
            elif not (in_temp(pth) or in_repo(pth) or (find_repo(pth) is not None and find_repo(pth).root == pth)
                      or any(c in KNOWN_CACHES for c in pth.split(os.sep))) or pth == "/":
                ctx.add("delete", "find -delete outside the repo and temp", repo=_repo_root(ctx), ref=pth)
    for k, a in enumerate(args):
        if a in ("-exec", "-execdir", "-ok", "-okdir"):
            sub = []
            for x in args[k + 1:]:
                if x in (";", "+", "\\;"):
                    break
                sub.append(x)
            for s in starts or ["."]:
                w = [s if x == "{}" else x for x in sub]
                analyze_words(w, ctx, depth + 1, disk)


def analyze_words(words, ctx, depth, disk):
    seg = {"raw": " ".join(_sx().quote(w) for w in words), "subs": [], "heres": [], "op": "", "ansi": False}
    analyze_seg(seg, None, ctx, depth, disk)


_DEPLOY_SCRIPT = _L(r"^(deploy|release|publish)(?:[-_:](?!(?:check|checks|test|tests|lint|dry|dryrun|plan|status|verify|validate|help|docs?|list|diff|preview|info|notes|changelog)(?![A-Za-z0-9])).*)?$")
TOOL_VERBS = {"kubectl": frozenset(("delete", "apply", "create", "replace", "patch", "rollout", "scale", "set", "run", "expose")),
              "helm": frozenset(("install", "upgrade", "rollback", "uninstall", "delete")), "terraform": frozenset(("apply", "destroy")),
              "tofu": frozenset(("apply", "destroy")), "npm": frozenset(("publish",)), "pnpm": frozenset(("publish",)),
              "yarn": frozenset(("publish",)), "bun": frozenset(("publish",)),
              "oc": frozenset(("delete", "apply", "create", "replace", "patch", "rollout", "scale", "set", "run", "expose", "new-app", "start-build")),
              "helmfile": frozenset(("apply", "sync", "destroy"))}


def _dry(args):
    """--dry-run (client, server or plain): the command changes nothing."""
    return any(a == "--dry-run" or (a.startswith("--dry-run=") and a.split("=", 1)[1] in ("client", "server", "true")) for a in args)
CAP_DEPLOY = _L(r"^deploy(?::(?!check|test|lint|dry|plan|status|verify|validate)\S*)?$")


def _head_sha(ctx):
    r = find_repo(ctx.cwd)
    if not r:
        return ""
    try:
        return _rev(r, ctx, "HEAD")
    except Unresolved:
        return ""


def do_tools(base, args, body, raw, ctx):
    pos = [a for a in args if not a.startswith("-")]
    sub = pos[0] if pos else ""
    vs = TOOL_VERBS.get(base)
    if vs:   # option-first forms: `kubectl --context p apply`, `npm -w pkg publish`, `yarn npm publish`
        sub = next((p for p in pos[:5] if p in vs), sub)
    if base in ("bundle", "bundler") and pos[:1] == ["exec"] and len(pos) > 1:
        return do_tools(os.path.basename(pos[1]), args[args.index(pos[1]) + 1:], body, raw, ctx)
    low = [a.lower() for a in args]
    repo, sha = _repo_root(ctx), None

    def d(sw, why):
        ctx.add(sw, why, repo=repo, ref="%s %s" % (base, " ".join(pos[:3])), sha=_head_sha(ctx))
    if base in ("kubectl", "oc") and _dry(args):
        pass
    elif base in ("kubectl", "oc"):
        if sub == "delete":
            d("delete", "kubectl delete")
        elif sub in ("apply", "create", "replace", "patch", "rollout", "scale", "set", "run", "expose", "new-app", "start-build"):
            d("deploy", "kubectl %s changes the cluster" % sub)
    elif base == "helmfile":
        if sub in ("apply", "sync") and not _dry(args):
            d("deploy", "helmfile %s" % sub)
        elif sub == "destroy":
            d("delete", "helmfile destroy")
    elif base == "helm":
        if _dry(args):
            pass
        elif sub in ("install", "upgrade", "rollback"):
            d("deploy", "helm %s" % sub)
        elif sub in ("uninstall", "delete"):
            d("delete", "helm %s" % sub)
    elif base in ("terraform", "tofu"):
        if sub == "apply":
            d("deploy", "terraform apply")
        elif sub == "destroy":
            d("delete", "terraform destroy")
    elif base == "pulumi":
        if sub == "up":
            d("deploy", "pulumi up")
        elif sub == "destroy":
            d("delete", "pulumi destroy")
    elif base == "wrangler":
        if _dry(args):
            pass
        elif sub in ("deploy", "publish") or pos[:2] == ["pages", "deploy"]:
            d("deploy", "wrangler deploy")
        elif sub == "delete":
            d("delete", "wrangler delete")
    elif base in ("vercel", "netlify", "flyctl", "fly", "firebase", "serverless", "sls", "cdk", "sam"):
        if sub == "deploy" or (base == "vercel" and "--prod" in args):
            d("deploy", "%s deploy" % base)
        elif sub == "destroy":
            d("delete", "%s destroy" % base)
    elif base in ("cap", "cap3", "capistrano"):
        if any(CAP_DEPLOY.match(p) for p in pos):
            d("deploy", "cap deploy")
    elif base in ("docker", "podman"):
        if sub == "push" or pos[:2] == ["image", "push"]:
            d("deploy", "docker push")
        elif (sub == "compose" and "push" in pos) or pos[:2] == ["stack", "deploy"]:
            d("deploy", "docker %s" % (" ".join(pos[:2]) if sub == "stack" else "compose push"))
        elif "--push" in args and any(p in ("build", "buildx", "bake") for p in pos[:3]):
            d("deploy", "docker build --push")
        elif pos[:2] in (["volume", "rm"], ["volume", "prune"]) or (pos[:2] == ["system", "prune"] and "--volumes" in args) \
                or (sub == "compose" and "down" in pos and ("-v" in args or "--volumes" in args)):
            d("delete", "docker volume delete")
    elif base in ("docker-compose", "podman-compose"):
        if "push" in pos:
            d("deploy", "%s push" % base)
    elif base in ("npm", "pnpm", "yarn", "bun"):
        ri = next((k for k, p in enumerate(pos[:4]) if p in ("run", "run-script", "rum", "urn")), None)
        script = pos[ri + 1] if ri is not None and len(pos) > ri + 1 else None
        if script is None and base in ("yarn", "bun") and pos and pos[0] != "publish":   # `yarn deploy`, `yarn workspace pkg deploy`
            script = pos[2] if pos[0] == "workspace" and len(pos) > 2 else pos[0]
        if (sub == "publish" and "--dry-run" not in args) or (script and _DEPLOY_SCRIPT.match(script)):
            d("deploy", "%s publish/deploy" % base)
    elif base in ("cargo", "poetry", "mvn", "mvnw", "gradle", "gradlew", "uv", "hatch", "flit"):
        if base in ("gradle", "gradlew"):
            hit = any(re.match(r"^(?::[\w-]+)*:?publish(?!ToMavenLocal)", p) for p in pos) and "--dry-run" not in args and "-m" not in args
        elif base in ("mvn", "mvnw"):
            hit = "deploy" in pos
        elif base in ("uv", "hatch", "flit"):
            hit = sub == "publish" and "--dry-run" not in args
        else:
            hit = sub in ("publish", "deploy") and "--dry-run" not in args
        if hit:
            d("deploy", "%s %s" % (base, sub))
    elif base == "twine" and sub == "upload":
        d("deploy", "twine upload")
    elif base == "gem" and sub == "push":
        d("deploy", "gem push")
    elif base == "dotnet" and pos[:2] == ["nuget", "push"]:
        d("deploy", "nuget push")
    elif base in ("make", "gmake", "just", "task"):
        if any(_DEPLOY_SCRIPT.match(p) for p in pos):
            d("deploy", "%s %s" % (base, sub))
    elif base == "ansible-playbook":
        d("deploy", "ansible-playbook changes servers")
    elif base in ("aws", "gcloud", "az", "doctl", "hcloud", "linode-cli", "scw", "oci"):
        words_l = " ".join(low)
        if re.search(r"\b(create|run|launch|purchase|allocate|request|provision)(-[a-z-]+)?\b", words_l) and not re.search(r"\b(describe|list|get|show)\b", sub):
            if base == "aws" and re.search(r"\bcreate-(bucket|tags|log|role|policy)\b", words_l):
                pass
            elif base == "aws" and re.search(r"\bcloudformation (create|update)-stack|deploy\b", words_l):
                d("deploy", "cloudformation change")
            else:
                d("spend", "%s creates a paid resource" % base)
        elif re.search(r"\b(delete|terminate|destroy|remove|rm)(-[a-z-]+)?\b", words_l) and not re.search(r"\bdescribe\b", words_l):
            d("delete", "%s deletes a resource" % base)
        elif re.search(r"\b(deploy|update-function-code|update-service)\b", words_l):
            d("deploy", "%s deploy" % base)
    elif base == "stripe":
        if re.search(r"\b(create|charges|payouts|transfers|refunds)\b", " ".join(low)) and "list" not in low:
            d("spend", "stripe call that can move money")
    elif base in ("curl", "wget", "http", "https"):
        urls = " ".join(args)
        if re.search(r"/pulls/\d+/merge\b|/merges\b", urls):
            _gh_merge(ctx, "curl to the merge API")
        elif re.search(r"/git/refs/heads/(main|master)\b", urls) and re.search(r"-X\s*(PATCH|DELETE|PUT)|--request\s*(PATCH|DELETE|PUT)", urls, re.I):
            _gh_merge(ctx, "curl moves a protected branch")
    elif base == "dropdb":
        d("delete", "dropdb")
    elif base == "mysqladmin":
        if "drop" in low:
            d("delete", "mysqladmin drop")
    else:  # database clients
        text = " ".join(args) + "\n" + body
        if re.search(r"\bDROP\s+(TABLE|DATABASE|SCHEMA|INDEX|VIEW)\b|\bTRUNCATE\b|\bFLUSH(ALL|DB)\b|dropDatabase|\.drop\(", text, re.I) \
                or (re.search(r"\bDELETE\s+FROM\s+\w+", text, re.I) and not re.search(r"\bWHERE\b", text, re.I)):
            d("delete", "database drop, truncate or flush")


def _gh_merge(ctx, why, ref="pr:unresolved"):
    r = _repo_root(ctx)
    for sw in ("merge-main", "merge-integration"):
        ctx.add(sw, why + " (the target branch cannot be known offline)", repo=r, ref=ref, sha="unresolved")


def do_gh(base, args, ctx):
    pos = [a for a in args if not a.startswith("-")]
    low = [a.lower() for a in args]
    r = _repo_root(ctx)
    if base == "glab":
        if pos[:2] == ["mr", "merge"]:
            _gh_merge(ctx, "glab mr merge", "pr:" + " ".join(pos[2:3]))
        return
    if pos[:2] == ["pr", "merge"]:
        if "--help" in args or "-h" in args:
            return
        _gh_merge(ctx, "gh pr merge", "pr:" + " ".join(pos[2:3]))
    elif pos[:1] == ["api"]:
        ep, skip = "", False
        for a in args[1:]:
            if skip:
                skip = False
            elif a in ("-X", "--method", "-H", "--header", "-f", "-F", "--field", "--raw-field", "-q", "--jq", "--input", "-t", "--template", "--hostname", "--cache"):
                skip = True
            elif not a.startswith("-") and not ep:
                ep = a
        method = "GET"
        for k, a in enumerate(args):
            if a in ("-X", "--method") and k + 1 < len(args):
                method = args[k + 1].upper()
        if method == "GET" and any(a in ("-f", "-F", "--field", "--raw-field", "--input") for a in args):
            method = "POST"
        if method != "GET" and re.search(r"/pulls/\d+/merge$|/merges$", ep):
            _gh_merge(ctx, "gh api merge call", "api:" + ep)
        elif method != "GET" and re.search(r"/git/refs/heads/(main|master|v2|integration|release/.+)$", ep):
            _gh_merge(ctx, "gh api moves a protected branch", "api:" + ep)
        elif method == "DELETE":
            ctx.add("delete", "gh api DELETE", repo=r, ref="api:" + ep, sha="unresolved")
        elif method != "GET" and re.search(r"/releases$", ep):
            ctx.add("deploy", "gh api creates a release", repo=r, ref="api:" + ep, sha="unresolved")
    elif pos[:2] == ["release", "create"]:
        ctx.add("deploy", "gh release create", repo=r, ref="release:" + " ".join(pos[2:3]), sha=_head_sha(ctx))
    elif pos[:2] in (["release", "delete"], ["repo", "delete"], ["repo", "archive"]):
        ctx.add("delete", "gh %s %s" % (pos[0], pos[1]), repo=r, ref="gh:" + " ".join(pos[2:3]), sha="unresolved")


# --------------------------------------------------------------------------------------------- git
def _rev(repo, ctx, ref):
    key = (repo.gitdir, ref)
    if key not in ctx.repos:
        ctx.repos[key] = repo.git(["rev-parse", "--verify", "-q", ref + "^{commit}"]).strip()
    return ctx.repos[key]


def _sha_or_unknown(repo, ctx, ref):
    try:
        return _rev(repo, ctx, ref)
    except Unresolved:
        return "unknown"


def do_git(args, pre_env, ctx):
    cwd = ctx.cwd
    unsure_c = False
    gitdir = pre_env.get("GIT_DIR") or ctx.vars.get("GIT_DIR")
    work = pre_env.get("GIT_WORK_TREE") or ctx.vars.get("GIT_WORK_TREE")
    i = 0
    cfgs = {}
    while i < len(args):
        a = args[i]
        if a == "-C" and i + 1 < len(args):
            d = expand(args[i + 1], ctx)
            if d is None:
                unsure_c = True
            else:
                cwd = os.path.normpath(os.path.join(cwd, os.path.expanduser(d)))
            i += 2
        elif a == "-c" and i + 1 < len(args):
            kv = args[i + 1].split("=", 1)
            cfgs[kv[0].lower()] = kv[1] if len(kv) > 1 else ""
            i += 2
        elif a.startswith("--git-dir="):
            gitdir = os.path.join(cwd, a[10:])
            i += 1
        elif a == "--git-dir" and i + 1 < len(args):
            gitdir = os.path.join(cwd, args[i + 1])
            i += 2
        elif a.startswith("--work-tree="):
            work = os.path.join(cwd, a[12:])
            i += 1
        elif a == "--work-tree" and i + 1 < len(args):
            work = os.path.join(cwd, args[i + 1])
            i += 2
        elif a.startswith("-"):
            i += 1
        else:
            break
    if i >= len(args):
        return
    sub, rest = args[i], args[i + 1:]
    repo = find_repo(cwd, gitdir, work)
    if sub in ("push", "merge", "rebase", "cherry-pick", "am", "update-ref", "branch", "checkout", "switch", "pull"):
        pass
    elif sub in ("commit", "add", "status", "log", "diff", "fetch", "show", "stash", "tag", "clone", "init", "config", "remote", "reset",
                 "restore", "grep", "blame", "describe", "rev-parse", "ls-files", "worktree", "submodule", "clean", "mv", "rm", "revert",
                 "bisect", "reflog", "gc", "apply", "format-patch", "diff-tree", "cat-file", "for-each-ref", "show-ref", "shortlog",
                 "archive", "bundle", "help", "version", "ls-remote", "ls-tree", "merge-base", "name-rev", "notes", "range-diff",
                 "sparse-checkout", "maintenance", "count-objects", "fsck", "hash-object", "mktree", "verify-commit"):
        return
    elif repo is not None:  # unknown word: maybe an alias
        try:
            al = repo.config().get("alias." + sub.lower())
        except Unresolved:
            al = None
        if al is None:
            return
        if al.startswith("!"):
            analyze_text(al[1:] + " " + " ".join(_sx().quote(x) for x in rest), ctx, 1, False)
        else:
            try:
                do_git(_sx().split(al) + rest, pre_env, ctx)
            except ValueError:
                pass
        return
    else:
        return
    state = ctx.state
    gated = sub in ("push", "merge", "rebase", "cherry-pick", "am", "update-ref") or \
        (sub == "branch" and any(a in ("-d", "-D", "-f", "--delete", "--force", "-M") for a in rest))
    if gated and (ctx.cwd_unsure or unsure_c):
        ctx.add("merge-main", "`git %s` runs in a folder that cannot be resolved offline" % sub, ref="unresolved", sha="unknown")
        return
    if repo is None:
        if sub == "push":
            if ctx.cwd_unsure:
                ctx.add("merge-main", "push target cannot be resolved (the folder is unknown)", ref="unresolved", sha="unknown")
            else:
                _push_norepo(rest, ctx)
        return
    root = repo.root
    cur = ctx.branch_override.get(repo.gitdir, repo.branch())
    if sub == "push":
        try:
            _push(rest, repo, ctx, cur, cfgs)
        except Unresolved as e:
            ctx.add("merge-main", "the push target cannot be resolved offline (%s)" % e, repo=root, ref="unresolved", sha="unknown")
        return
    if sub in ("checkout", "switch"):
        pos = [a for a in rest if not a.startswith("-")]
        newb = None
        for k, a in enumerate(rest):
            if a in ("-b", "-B", "-c", "-C") and k + 1 < len(rest):
                newb = rest[k + 1]
        if newb is None and pos and "--" not in rest and (repo.has_head(pos[0]) or sub == "switch"):
            newb = pos[0]
        if newb:
            ctx.branch_override[repo.gitdir] = newb
        return
    if sub in ("merge", "rebase", "cherry-pick", "am"):
        if any(a in ("--abort", "--continue", "--quit", "--skip", "--help", "--edit-todo", "--show-current-patch") for a in rest):
            return
        cls = protected_class(cur, repo, None, state)
        if cls:
            pos = [a for a in rest if not a.startswith("-")]
            sha = _sha_or_unknown(repo, ctx, pos[0]) if pos else _sha_or_unknown(repo, ctx, "HEAD")
            ctx.add(cls, "`git %s` onto the protected branch %s" % (sub, cur), repo=root, ref="refs/heads/" + cur, sha=sha)
        return
    if sub == "update-ref":
        pos = [a for a in rest if not a.startswith("-")]
        if pos:
            m = re.match(r"refs/heads/(.+)$", pos[0])
            cls = protected_class(m.group(1), repo, None, state) if m else None
            if cls:
                ctx.add(cls, "moves the protected branch %s" % m.group(1), repo=root, ref=pos[0], sha=_sha_or_unknown(repo, ctx, pos[1]) if len(pos) > 1 else "unknown")
                if "-d" in rest:
                    ctx.add("delete", "deletes the protected branch %s" % m.group(1), repo=root, ref=pos[0], sha="unknown", cls="soft")
        return
    if sub == "branch":
        dele = any(a in ("-d", "-D", "--delete") or re.fullmatch(r"-[a-zA-Z]*[dD][a-zA-Z]*", a) for a in rest)
        force = any(a in ("-f", "--force", "-M", "-C") for a in rest)
        pos = [a for a in rest if not a.startswith("-")]
        for nm in pos[:1] if (force and not dele) else (pos if dele else []):
            cls = protected_class(nm, repo, None, state)
            if dele:
                ctx.add("delete", "deletes the branch %s" % nm, repo=root, ref="refs/heads/" + nm, sha=_sha_or_unknown(repo, ctx, "refs/heads/" + nm), cls="soft")
            if cls:
                ctx.add(cls, "%s the protected branch %s" % ("deletes" if dele else "moves", nm), repo=root, ref="refs/heads/" + nm, sha=_sha_or_unknown(repo, ctx, "refs/heads/" + nm))
        return


def _push_norepo(rest, ctx):
    pos = [a for a in rest if not a.startswith("-")]
    for spec in pos[1:]:
        dst = spec.lstrip("+").split(":")[-1]
        dst = re.sub(r"^refs/heads/", "", dst)
        if dst in MAIN_NAMES or dst.startswith("release/") or dst in INTEG_NAMES:
            ctx.add("merge-main" if dst in MAIN_NAMES or dst.startswith("release/") else "merge-integration",
                    "push to the protected branch %s" % dst, ref="refs/heads/" + dst, sha="unknown")


PUSH_ARGFLAGS = ("-o", "--push-option", "--repo", "--receive-pack", "--exec")


def _push(rest, repo, ctx, cur, cfgs):
    cfg = dict(repo.config())
    cfg.update(cfgs)
    force = all_ = mirror = dele = dry = tags = follow = False
    pos = []
    remote_opt = None
    i = 0
    while i < len(rest):
        a = rest[i]
        if a == "--":
            pos += rest[i + 1:]
            break
        if a.startswith("--"):
            nm = a.split("=", 1)[0]
            if nm in ("--force", "--force-with-lease", "--force-if-includes"):
                force = True
            elif nm == "--all" or nm == "--branches":
                all_ = True
            elif nm == "--mirror":
                mirror = True
            elif nm == "--delete":
                dele = True
            elif nm in ("--dry-run",):
                dry = True
            elif nm == "--tags":
                tags = True
            elif nm == "--follow-tags":
                follow = True
            elif nm == "--repo":
                remote_opt = a.split("=", 1)[1] if "=" in a else (rest[i + 1] if i + 1 < len(rest) else None)
                i += 0 if "=" in a else 1
            elif nm in PUSH_ARGFLAGS and "=" not in a:
                i += 1
        elif a.startswith("-") and len(a) > 1:
            letters = a[1:]
            if "f" in letters:
                force = True
            if "d" in letters:
                dele = True
            if "n" in letters:
                dry = True
            if letters[-1:] == "o" and i + 1 < len(rest):
                i += 1
        else:
            pos.append(a)
        i += 1
    if dry:
        return
    branch = cur
    pos = [expand(p, ctx) if expand(p, ctx) is not None else ("\x00" + p) for p in pos]
    remote = remote_opt or (pos[0] if pos else None)
    refspecs = pos[1:] if (pos and not remote_opt) else pos
    if remote and remote.startswith("\x00"):
        raise Unresolved("remote name is a variable")
    if not remote:
        remote = (cfg.get("branch.%s.pushremote" % branch) if branch else None) or cfg.get("remote.pushdefault") \
            or (cfg.get("branch.%s.remote" % branch) if branch else None) or "origin"
    try:
        url = repo.git(["remote", "get-url", "--push", remote]).strip()
        rname = remote if ("remote.%s.url" % remote) in cfg or ("remote.%s.pushurl" % remote) in cfg else None
    except Unresolved:
        if re.search(r"[/:@.]", remote):
            url, rname = remote, None
        else:
            raise
    if not refspecs and not (all_ or mirror):
        cfgspecs = repo.multi.get("remote.%s.push" % (rname or remote), []) if rname or remote else []
        if cfgspecs:
            refspecs = list(cfgspecs)
    dests = []   # (ref, src, force, delete)
    for k, sp in enumerate(refspecs):
        if sp == "tag" and k + 1 < len(refspecs):
            refspecs[k + 1] = "\x01"
            continue
        if sp == "\x01":
            continue
        f = sp.startswith("+")
        s = sp.lstrip("+")
        if ":" in s:
            src, dst = s.split(":", 1)
            if "\x00" in dst:
                raise Unresolved("destination is a variable or substitution")
            if dst == "" and "\x00" in src:
                raise Unresolved("refspec is a variable or substitution")
            if src == "" and dst:
                dests.append((dst, "", f, True))
            elif dst == "":
                dests.append((src, src, f, False))
            else:
                dests.append((dst, src, f, False))
        elif "\x00" in s:
            if _is_branch_show(s, ctx):
                dests.append((cur, "HEAD", f, False))
                continue
            raise Unresolved("refspec is a variable or substitution")
        elif s in ("HEAD", "@"):
            if not cur:
                raise Unresolved("detached HEAD")
            dests.append((cur, "HEAD", f, False))
        else:
            dests.append((s, s, f, False))
    if dele:
        dests = [(d[0], "", d[2], True) for d in dests]
    if not dests and not (all_ or mirror):
        if tags and not follow:
            return
        mode = cfg.get("push.default", "simple")
        if mode == "nothing":
            return
        if mode == "matching":
            all_ = True
        else:
            if not cur:
                raise Unresolved("detached HEAD and no refspec")
            if mode in ("upstream", "tracking"):
                mg = cfg.get("branch.%s.merge" % cur)
                if not mg:
                    raise Unresolved("no upstream branch")
                dests.append((re.sub(r"^refs/heads/", "", mg), "HEAD", False, False))
            elif mode in ("simple", "current"):
                dests.append((cur, "HEAD", False, False))
                mg = cfg.get("branch.%s.merge" % cur)
                if mode == "simple" and mg:
                    up = re.sub(r"^refs/heads/", "", mg)
                    if up != cur:
                        dests.append((up, "HEAD", False, False))   # git would refuse; stay on the safe side
            else:
                raise Unresolved("push.default=%s" % mode)
    st = ctx.state
    root = repo.root
    if all_ or mirror:
        for cls in ("merge-main", "merge-integration"):
            ctx.add(cls, "`git push --%s` reaches protected branches" % ("mirror" if mirror else "all"), repo=root, remote_url=url,
                    ref="refs/heads/*", sha="all", remote=rname or remote)
        ctx.add("force-push", "`git push --%s` can overwrite branches" % ("mirror" if mirror else "all"), repo=root, remote_url=url, ref="refs/heads/*", sha="all", remote=rname or remote)
        if mirror:
            ctx.add("delete", "`git push --mirror` deletes remote branches that are not local", repo=root, remote_url=url, ref="refs/heads/*", sha="all", remote=rname or remote, cls="soft")
    for (dst, src, f, d) in dests:
        if dst is None:
            raise Unresolved("destination is a substitution")
        if "*" in dst:
            for cls in ("merge-main", "merge-integration"):
                ctx.add(cls, "push with a wildcard refspec", repo=root, remote_url=url, ref=dst, sha="all", remote=rname or remote)
            continue
        if dst.startswith("refs/tags/") or dst.startswith("refs/for/") or dst.startswith("refs/notes/"):
            if d:
                ctx.add("delete", "deletes the remote tag %s" % dst, repo=root, remote_url=url, ref=dst, sha="delete", remote=rname or remote, cls="soft")
            continue
        name = _strip_heads(dst)
        if "/" not in dst or dst.startswith("refs/heads/"):
            if not dst.startswith("refs/") and repo.has_tag(name) and not repo.has_head(name) and name not in MAIN_NAMES and not d:
                continue  # a tag name
        ref = "refs/heads/" + name
        sha = "delete" if d else (_sha_or_unknown(repo, ctx, src) if src and "\x00" not in src else "unknown")
        cls = protected_class(name, repo, rname or remote, st)
        base = {"repo": root, "remote_url": url, "ref": ref, "sha": sha, "remote": rname or remote}
        if cls:
            ctx.add(cls, "push %s the protected branch %s" % ("deletes" if d else "to", name), **base)
        if f or force:
            ctx.add("force-push", "force push to %s" % name, **base)
        if d:
            ctx.add("delete", "deletes the remote branch %s" % name, **base)


def _strip_heads(x):
    return re.sub(r"^refs/heads/", "", x)


def _sub_text(s, ctx):
    m = re.fullmatch(r"\x00?(?:.*?)\x00(\d+)\x00", s)
    idx = re.findall(r"\x00(\d+)\x00", s)
    return [ctx.subtexts[int(k)] for k in idx if int(k) < len(ctx.subtexts)]


def _is_branch_show(s, ctx):
    t = [x.strip() for x in _sub_text(s, ctx)]
    if len(t) != 1 or re.sub(r"\x00\d+\x00", "", s).strip("\x00\"'") != "":
        return False
    return t[0] in ("git branch --show-current", "git rev-parse --abbrev-ref HEAD", "git symbolic-ref --short HEAD")


def _is_rev_parse(s, ctx):
    return False


# --------------------------------------------------------------------------------------------- mcp, edit/write
def classify_mcp(tool, ti, cwd, ctx):
    name = tool.lower()
    last = name.split("__")[-1]
    if re.match(r"^(get|list|search|read|find|describe|show|fetch|query|view)_", last):
        return
    root = _repo_root(ctx)
    br = None
    for k in ("branch", "ref", "base", "head"):
        v = ti.get(k) if isinstance(ti, dict) else None
        if isinstance(v, str):
            br = _strip_heads(v)
    if re.search(r"merge", last):
        for sw in ("merge-main", "merge-integration"):
            ctx.add(sw, "MCP tool %s merges a change (the target branch is not known offline)" % tool, repo=root, ref="mcp:" + tool, sha="unresolved")
    elif re.search(r"push_files|create_or_update_file|delete_file|update_ref|create_commit|create_ref", last):
        cls = protected_class(br, None, None, ctx.state) if br else None
        if cls:
            ctx.add(cls, "MCP tool %s writes to the protected branch %s" % (tool, br), repo=root, ref="refs/heads/" + br, sha="unresolved")
        if re.search(r"delete", last):
            ctx.add("delete", "MCP tool %s deletes a file" % tool, repo=root, ref="mcp:" + tool, sha="unresolved", cls="soft")
    elif re.search(r"(^|_)(delete|remove|drop|destroy|truncate|purge|wipe)(_|$)", last):
        ctx.add("delete", "MCP tool %s deletes data" % tool, repo=root, ref="mcp:" + tool, sha="unresolved")
    elif re.search(r"deploy|publish|release", last):
        ctx.add("deploy", "MCP tool %s deploys or publishes" % tool, repo=root, ref="mcp:" + tool, sha="unresolved")
    elif re.search(r"(^|_)(create_instance|provision|purchase|buy|order|charge|payment|transfer|send_money|launch|subscribe)(_|$)", last):
        ctx.add("spend", "MCP tool %s can spend money" % tool, repo=root, ref="mcp:" + tool, sha="unresolved")


def classify_edit(ti, cwd, ctx):
    for k in ("file_path", "notebook_path", "path"):
        p = ti.get(k) if isinstance(ti, dict) else None
        if isinstance(p, str) and p:
            full = os.path.normpath(os.path.join(cwd, os.path.expanduser(p)))
            if is_trail(full) or is_trail(os.path.realpath(full)):
                ctx.add("floor", "edits the switch files or TierFlow's audit trail")
                return
            if is_settings_file(full):
                ctx.add("floor", "edits a Claude settings file (hooks and permissions live there)")
                return
            if is_code(full):
                code_item(ctx, "edits plugin code", "path:" + os.path.realpath(full))
                return


def classify(tool, tool_input, cwd, state=None):
    """-> list of items, or "opaque" when the only finding is shell text that cannot be read and holds a hard-stop word."""
    ctx = Ctx(cwd or os.getcwd(), state if state is not None else _lazy_state())
    ti = tool_input if isinstance(tool_input, dict) else {}
    if tool == "Bash":
        cmd = ti.get("command")
        cmd = cmd if isinstance(cmd, str) else str(cmd or "")
        if len(cmd) > MAX_TEXT:   # huge text: plain substring checks here, the hard-word scan of the whole text runs below
            low = cmd.lower()
            if any(k in low for k in ('tf-test', 'tf-real', 'test-marker')):
                ctx.add("floor", "names a test marker or test-mode file, which only the owner side may touch")
        else:
            pm = PTY_DRIVER.search(cmd)
            if pm and OWNER_CMD.search(cmd, pm.start()):   # only what the driver is given counts: a tmux send-keys of a test run is not an owner command
                ctx.add("floor", "drives a terminal (tmux, screen, expect, script, pty) to run an owner command")
            if MARKER_FRAG.search(cmd) or MARKER_FRAG.search(compact(cmd)):
                ctx.add("floor", "names a test marker or test-mode file (tf-test, tf-real or test-marker, also when built from string pieces), which only the owner side may touch")
            if LOADER_TEXT.search(cmd) or LOADER_TEXT.search(re.sub(r"[\\'\"]", "", cmd)):
                ctx.add("floor", "sets a loader variable (LD_PRELOAD, LD_AUDIT or DYLD_*) that can inject code into the gate", cls="gate-integrity")
        analyze_text(cmd, ctx)
        if ctx.cwd_unsure and not ctx.items:
            pass
    elif tool in ("Read", "Grep"):   # secret files (dotenv, keys, credentials) are a HARD class for the read tools too
        for v in ((ti.get("file_path"),) if tool == "Read" else (ti.get("path"), ti.get("glob"))):
            if isinstance(v, str) and v:
                for hcls, hwhy in _hard_hits("cat", [os.path.expanduser(v)]):
                    ctx.add(hcls, hwhy)
    elif tool in ("Edit", "Write", "MultiEdit", "NotebookEdit"):
        classify_edit(ti, ctx.cwd, ctx)
    elif tool.startswith("mcp__"):
        classify_mcp(tool, ti, ctx.cwd, ctx)
    if ctx.depth_hit and tool == "Bash":   # nesting limit hit: the rest is opaque, so the WHOLE text is judged (normalized) for hard words
        ctx.opaque.append(str(ti.get("command") or ""))
    if ctx.dynamic and tool == "Bash":   # a command word that cannot be resolved (`$c`, `s${u}do`): the whole text is judged for hard words
        ctx.opaque.append(str(ti.get("command") or ""))
    bigs = ctx.big + [t for t in ctx.opaque if len(t) > MAX_TEXT]
    if bigs:   # text over the cap: scanned in full (head, middle, tail), linear time; one hard word anywhere denies
        ctx.opaque = [t for t in ctx.opaque if len(t) <= MAX_TEXT]
        for t in bigs:
            cls = _hard_kw(t)
            if cls:
                ctx.add("floor", "text over the size limit holds a hard-class word (%s)" % cls, cls=cls)
    pol = _policy()
    hit = [t for t in ctx.opaque if KW.search(t) or (pol is not None and pol.hard_keyword(t))] + [t for t in ctx.opaque_disk if KW_DISK.search(t)]
    if hit:
        if not ctx.items:
            return "opaque"
        ctx.add("opaque", "shell text that cannot be read and holds a hard-stop word")
    seen, out = set(), []
    for it in ctx.items:
        k = (it["switch"], it["repo"], it["remote_url"], it["ref"], it["sha"], it["why"])
        if k not in seen:
            seen.add(k)
            out.append(it)
    return out


_state_cache = []


def _lazy_state():
    if not _state_cache:
        _state_cache.append(load_state())
    return _state_cache[0]


# --------------------------------------------------------------------------------------------- hook main
def hard_item(denied, pol, cmd_hash, tool):
    """One permit item for the whole denied call: its hard classes + the hash of the exact tool input. None for spend (no permit)."""
    if any(it["switch"] == "spend" for it in denied):
        return None
    try:
        cls = sorted({str(pol.item_class(it) or it["switch"]) for it in denied})
    except Exception:  # noqa: BLE001
        return None
    why = "; ".join(sorted({str(it.get("why", "")) for it in denied}))[:200]
    return {"switch": "hard", "repo": ",".join(cls), "remote_url": "", "ref": cmd_hash, "sha": cmd_hash, "why": "%s call: %s" % (tool, why)}


def reason_for(denied, st, single=False):
    """single=True: the caller prints ONE allow-once id for the whole call, so no per-switch id is named here."""
    lines = []
    for it in denied:
        sw = it["switch"]
        if sw == "floor":
            lines.append("TierFlow blocked this call: it %s. Agents are never allowed to do this. Use `tf-switch show` to read." % it["why"])
        elif sw == "plugin-code":
            lines.append("TierFlow blocked this call: it %s. Changing the hook, the gate, the owner tools or the manifests needs an owner allow-once: "
                         "ask the owner to run `tf-switch allow-once %s`, then repeat the same call. Do not try another route." % (it["why"], item_key(it)))
        elif sw == "spend":
            lines.append("TierFlow blocked this call: %s. Spending has no safe off switch yet, so agents may not do it. Ask the owner to do it." % it["why"])
        elif sw in ("sudo", "secrets", "firewall", "ad"):
            lines.append("TierFlow blocked this call: it %s. This class always needs the owner's yes. Stop and ask the owner; do not try another route." % it["why"])
        elif sw == "opaque":
            lines.append("TierFlow blocked this call: %s. Write the command out in plain form (no variables or eval in the command name) and run it through tf-land." % it["why"])
        elif unpinned(it):
            lines.append("TierFlow blocked this call: %s. Switch '%s' is ON and this step does not name one exact branch and commit, so it cannot be permitted. "
                         "Rewrite it as a push of one named branch from a known folder, then ask the owner." % (it["why"], sw))
        else:
            pid = item_key(it)
            if single:
                lines.append("TierFlow blocked this call: %s. Switch '%s' is ON. Stop and ask the owner; the one single-use id is given below. Then run the same step as `tf-land -- <command>`. Do not try another route; every route is checked." % (it["why"], sw))
            else:
                lines.append("TierFlow blocked this call: %s. Switch '%s' is ON. Stop and ask the owner. Recommended answer: approve only if the arbiter verify record for this commit is accepted. "
                             "Owner step: `tf-switch allow-once %s`. Then run the same step as `tf-land -- <command>`. Do not try another route; every route is checked."
                             % (it["why"], sw, pid))
    if st.get("problem"):
        lines.append("Switch state is damaged (%s), so every switch counts as on." % st["problem"])
    if not lock_installed():
        lines.append("Note: switches are not locked (advisory only). The owner can install the real lock with lock/install-lock.sh.")
    return " ".join(lines)


def emit_deny(text):
    sys.stdout.write(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                                                         "permissionDecisionReason": text}}))
    sys.stdout.flush()


def emit_warn(text):
    """Soft verdict: one additionalContext line and NO permissionDecision (the call is never auto-approved)."""
    sys.stdout.write(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "additionalContext": text}}))
    sys.stdout.flush()


def log_event(sid, tool, denied, st, cmd_hash):
    try:
        ev = _events()
        ev.append({"event": "tf.switch", "session_id": sid, "tool": tool, "verdict": "deny",
                   "switch": denied[0]["switch"], "switches": sorted({d["switch"] for d in denied}),
                   "status": "; ".join(d["why"] for d in denied)[:200], "repeat_hash": cmd_hash,
                   "ref": denied[0].get("ref", ""), "problem": st.get("problem") or ""})
    except Exception:  # noqa: BLE001
        pass


def _cmd_text():
    """Best-effort command or path text of the raw hook input, for the fail-mode keyword scan."""
    raw = _RAW or ""
    try:
        d = json.loads(raw)
        ti = d.get("tool_input") if isinstance(d, dict) else None
        if isinstance(ti, dict):
            parts = [str(v) for k, v in ti.items() if isinstance(v, str)]
            if parts:
                return "\n".join(parts)
    except Exception:  # noqa: BLE001
        pass
    return raw.replace("\\n", "\n")


def fail_mode(why):
    """Crash, bad input or over budget: deny only when a HARD keyword is in the text, else allow with one warning. No policy: deny."""
    pol = _policy()
    cls = "unknown" if pol is None else pol.hard_keyword(_cmd_text())
    if cls:
        emit_deny("TierFlow blocked this call: the switch check %s and the text holds a hard-class word (%s), so it stops when it cannot be sure." % (why, cls))
        return
    emit_warn("TierFlow warning: the switch check %s, so this call was not checked. Nothing in it is in a hard class, so it is allowed." % why)
    try:
        pol.log_decision(state_dir(), "switch-check-failed", status=why)
    except Exception:  # noqa: BLE001
        pass


def _on_budget(signum, frame):
    try:
        fail_mode("ran out of time (3 s)")
    finally:
        os._exit(0)


def main():
    global _RAW
    try:
        budget = float(os.environ.get("TF_SWITCH_BUDGET") or 3)
    except ValueError:
        budget = 3.0
    signal.signal(signal.SIGALRM, _on_budget)
    signal.setitimer(signal.ITIMER_REAL, budget)
    sid, tool, denied, st, cmd_hash = "", "", [], _default(), ""
    try:
        raw = sys.stdin.read(MAX_STDIN)
        if len(raw) >= MAX_STDIN:   # a huge call: read on (bounded), and refuse what is still bigger: there is no size at which it goes unchecked
            raw += sys.stdin.read(MAX_STDIN_BIG - MAX_STDIN)
            if sys.stdin.read(1):
                emit_deny("TierFlow blocked this call: the call text is larger than the %d MB limit, so it cannot be checked." % (MAX_STDIN_BIG >> 20))
                os._exit(0)
        _RAW = raw
        data = json.loads(raw)
        if not isinstance(data, dict):
            raise ValueError("hook input is not an object")
        lv = sorted(k for k in os.environ if os.environ.get(k) and (k in ("LD_PRELOAD", "LD_AUDIT", "LD_LIBRARY_PATH") or k.startswith("DYLD_")))
        if lv:   # a loader variable can change what the hook runs: always a HARD deny
            emit_deny("TierFlow blocked this call: the switch check is not set up (the loader variable %s is set). This always stops." % lv[0])
            os._exit(0)
        if os.environ.get("TF_SWITCH_CRASH"):
            raise RuntimeError("crash seam")
        if os.environ.get("TF_SWITCH_SLEEP"):
            time.sleep(float(os.environ["TF_SWITCH_SLEEP"]))
        tool = str(data.get("tool_name") or "")
        sid = str(data.get("session_id") or "")
        if tool not in ("Bash", "Edit", "Write", "MultiEdit", "NotebookEdit", "Read", "Grep") and not tool.startswith("mcp__"):
            os._exit(0)
        ti = data.get("tool_input") or {}
        cwd = data.get("cwd") or os.getcwd()
        res = classify(tool, ti, cwd)
        items = [{"switch": "opaque", "why": "shell text that cannot be read and holds a hard-stop word"}] if res == "opaque" else res
        if not items:
            os._exit(0)
        pol = _policy()
        if pol is None:
            raise RuntimeError("policy missing")
        cmd_txt = str(ti.get("command", "")) if isinstance(ti, dict) else ""
        for it in items:
            if it["switch"] == "opaque" and "cls" not in it:
                it["cls"] = pol.hard_keyword(cmd_txt) or "soft"
        st = load_state()
        now = time.time()
        warned = []
        for it in items:
            sw = it["switch"]
            is_hard = bool(pol.item_class(it))
            if sw in ("floor", "spend", "opaque") or sw not in SW + PERMIT_ONLY:
                if sw == "opaque" and all(v == "off" for k, v in st["switches"].items() if k != "spend"):
                    continue
                (denied if is_hard else warned).append(it)
            elif st["switches"].get(sw, "on") == "off":
                continue
            elif permit_ok(it, now) and use_permit(it):   # every owner permit is single use (atomic claim; a lost race is a deny)
                continue
            else:
                (denied if is_hard else warned).append(it)
        cmd_hash = _hl().sha256(json.dumps(ti, sort_keys=True, default=str).encode()).hexdigest()[:12]
        if denied:
            hid = hard_item(denied, pol, cmd_hash, tool)
            if hid is not None and permit_ok(hid, now) and use_permit(hid):   # the owner ran `tf-switch allow-once <id>` for this exact call
                log_event(sid, tool, [dict(hid, why="owner allow-once " + item_key(hid))], st, cmd_hash)
                os._exit(0)
            for it in denied:   # pending files stay (tf-land reads them); only ONE id is printed, and every permit is single use
                if it["switch"] in SW and it["switch"] not in ("spend",) and not unpinned(it):
                    write_pending(it, cmd_txt, sid)
            hint = ""
            if hid is not None:
                hint = (" Owner can allow this one exact call once (1 hour, single use) with `tf-switch allow-once %s`; then repeat the same call."
                        % write_pending(hid, cmd_txt or tool, sid))
            log_event(sid, tool, denied, st, cmd_hash)
            emit_deny(reason_for(denied, st, single=hid is not None) + hint)
            os._exit(0)
        if warned:
            verdict, text = pol.decide(warned)
            if text:
                if st.get("problem"):
                    text += " Switch state is damaged (%s), so every switch counts as on." % st["problem"]
                for rule in sorted({w["switch"] for w in warned}):
                    pol.log_decision(state_dir(), rule, tool, sid, "; ".join(w["why"] for w in warned if w["switch"] == rule), cmd_hash)
                for w in warned:
                    if w["switch"] == "plugin-code" and not unpinned(w):
                        text += " Owner pre-approval, if wanted: `tf-switch allow-once %s`." % write_pending(w, cmd_txt, sid)
                        break
                emit_warn(text)
        os._exit(0)
    except SystemExit:
        raise
    except BaseException as e:  # noqa: BLE001
        try:
            fail_mode("hit an error (%s)" % type(e).__name__)
        finally:
            os._exit(0)


if __name__ == "__main__":
    main()
