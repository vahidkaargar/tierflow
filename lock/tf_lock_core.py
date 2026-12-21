"""tierflow lock core: the classifier and the decision logic of the root-owned PreToolUse hook (tf_lock_hook.py). Python 3.9+, stdlib
and the sibling tf_lock_ledger.py only.

This is the 1.15 "real lock" version of the 1.11 switch classifier (hooks/tf_switch_core.py, copied and adapted, never imported).
The hook runs from a root-owned folder and reads its state only from root-owned files under the lock root (see
docs/specs/2026-12-19-tierflow-1.15-real-lock.md). It has NO writers for the lock state. Its only writes are one `used <id> <sha>`
line in the append-only used.log (a single-use permit, before the call is let through; if the append fails the call is denied)
and, when installed, a best-effort pending item file in the user's own state folder so the owner can run `tf-lockctl allow-once`.

1.21 SOFT GATES: only the HARD classes (sudo, permanent delete of real data, deploy/publish, secrets, firewall, Active Directory, audit-trail
wipe, gate integrity) deny; the list is the root-owned hard.json installed next to this file. Every other finding is SOFT: the call goes
through with one warning line in additionalContext and a tf.decision record. A crash, bad input, a setup problem or the 3 s budget denies
only when a HARD keyword is in the text. The lock state (switches, permits) still gates the HARD deploy and delete items.

Lock state: any read problem (symlink, wrong owner, group/other-writable file, missing append-only flag on a .log file, broken
chain, state that differs from the ledger) means ALL ON: every switch on and no permit honoured. Floor items (owner commands,
the lock files, the nested-claude escape) are never allowed for agents. The hook prints a deny or nothing. It never prints allow.

Config comes from the entry file tf_lock_hook.py (INSTALLED, LOCK_ROOT, stamped at install). Installed: no argv, no TF_* variable.
Repo copy: needs `--root DIR` (a temp dir owned by the current user that holds the file .tf-lock-test). The marker file may hold
JSON with test-only keys: flags (name -> bool, an injected append-only flag reader), plugin_root, pending_dir.

THREAT MODEL: see section 10 of the spec. Does NOT stop: classifier evasion (encoded shell, binaries, daemons), a repo whose
.git/config lies, global git config (aliases, insteadOf) that the clean-env git cannot see, a Fable model id built at run time.
"""
import json
import os
import re
import signal
import stat
import sys
import time

import tf_lock_ledger as led

LIBEXEC_DIR = "/usr/local/libexec/tierflow"
REAL_ROOTS = ("/var/lib/tierflow/lock", "/var/db/tierflow/lock")
GIT_BIN = "/usr/bin/git"
MAX_FABLE = 3
BUDGET = 3.0
# runtime config, set by main(): root (real path), uid expected as owner of root files, installed flag, test-only injections
_CFG = {"root": None, "uid": 0, "installed": True, "flags": None, "plugin_root": None, "pending_dir": None, "stop": None}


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
TOP_KEYS = {"v", "seq", "switches", "protected", "spend_cap", "by", "ts", "chain"}
MAIN_NAMES = ("main", "master")
INTEG_NAMES = ("v2", "integration")
MAX_STDIN = 8 * 1024 * 1024
MAX_STDIN_BIG = 64 * 1024 * 1024
MAX_SCRIPT = 64 * 1024
MAX_TEXT = 400 * 1024
MAX_DEPTH = 6
SAFE_ENV = ("HOME", "USER", "LOGNAME", "PWD", "TMPDIR", "TMP", "TEMP", "SHELL")
SHELLS = ("sh", "bash", "zsh", "dash", "ash", "ksh", "fish")
TEMP_ROOTS = ("/tmp", "/private/tmp", "/var/folders", "/private/var/folders", "/var/tmp", "/dev/shm", "/dev/null")
KNOWN_CACHES = ("node_modules", "__pycache__", ".pytest_cache", ".cache", ".venv", "venv", "target", "dist", "build",
                ".next", ".gradle", ".npm", ".mypy_cache", ".ruff_cache", ".tox", ".nuxt", ".parcel-cache", "coverage")
READERS = {"cat", "head", "tail", "less", "more", "grep", "egrep", "fgrep", "rg", "ag", "ls", "stat", "wc", "jq", "file",
           "diff", "cmp", "sort", "uniq", "cut", "tr", "echo", "printf", "test", "[", "[[", "tf", "tf-decisions", "tf-events",
           "du", "df", "readlink", "realpath", "dirname", "basename", "sha256sum", "md5sum", "shasum", "od", "xxd",
           "hexdump", "tree", "column", "nl", "fold", "bat", "cd", "pushd", "true", "false", ":", "tf-arbiter"}
MUTATING_TF_SWITCH = ("on", "off", "preset", "allow-once", "cap", "repair", "passphrase")
PROT_ENV = _L(r"^(TF_\w*|CLAUDECODE|CLAUDE_CONFIG_DIR)$")
PTY_DRIVER = _L(r"\btmux\s+(?:\S+\s+)*?(?:send-keys|send|paste-buffer|pipe-pane|capture-pane|run-shell|run)\b|\bscreen\b[^\n]*\s-X\b|\bscreen\b[^\n]*\b(?:stuff|hardcopy)\b"
                r"|\b(?:expect|unbuffer|socat|pexpect|ptyprocess|winpty)\b|\bscript\s+(?:-[A-Za-z]+\s+)*[^\s|;&]|\bpty\.(?:spawn|fork|openpty)\b|\bTIOCSTI\b"
                r"|\bosascript\b[^\n]*\bkeystroke\b|\bkeystroke\b[^\n]*\bSystem Events\b|\bSystem Events\b[^\n]*\bkeystroke\b|\bopenpty\b|\bforkpty\b", re.I)
OWNER_CMD = _L(r"\btf-switch\b|\btf-lockctl\b|\btf-land\b|\btf-stop\b[^\n]*--resume|\btf-fable\b[^\n]*\bleader\b|\btf-units\b[^\n]*\brollback\b"
               r"|\btf-takeover\b[^\n]*\b(?:apply|restore)\b|\btf-improve\b[^\n]*\benable\b|\btf-undo\b|\btf\s+(?:switch|undo|takeover|improve|init)\b", re.I)
OWNER_PATH = _L(r"(?:\$\{?TF_STATE\}?|\.claude/tierflow|/tierflow)/owner(?![A-Za-z0-9_-])|\.tf-test-marker|\.tf-real\b|\.tf-lock-test")
OWNER_FILES = (".tf-test-marker", ".tf-real", ".tf-lock-test")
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
EMBED = _L(r"""(?:^|[\"'(\[\s])((?:claude|tf-lockctl|tf-fable|git|gh|glab|kubectl|helm|terraform|tofu|rm|docker|npm|make|tf-switch|tf-stop|tf-land|"""
                   r"""wrangler|psql|truncate|journalctl)\s[^\"'\n;)]*)""")





# --------------------------------------------------------------------------------------------- soft gates (1.21 hard list)
# Same rules as plugins/tierflow/policy/tf_policy.py, but the list comes from the root-owned hard.json next to this file.
# Only HARD classes deny. Everything else is SOFT: one warning line and one tf.decision record.
P_BUILTIN = {
    "version": 1,
    "doc": "class -> keywords (regex, used on raw text when the real classifier cannot run) and classifier data",
    "classes": {
        "sudo": {"keywords": [r"(?:^|[;&|(`\s=)'\"])(?:sudo|doas)(?=[\s;&|)`'\"]|$)"]},
        "delete-data": {"keywords": [r"\brm\s+(?:-\S+\s+)*-\w*[rR]", r"\bshred\b", r"\bdropdb\b", r"\bDROP\s+(?:TABLE|DATABASE)\b",
                                     r"\bFLUSHALL\b", r"\bterraform\s+destroy\b", r"\bkubectl\s+delete\b", r"\bgh\s+repo\s+delete\b"]},
        "deploy": {"keywords": [r"\bnpm\s+publish\b(?![^\n]*--dry-run)", r"\bdocker\s+push\b", r"\bcargo\s+publish\b", r"\btwine\s+upload\b",
                                r"\bgem\s+push\b", r"\bterraform\s+apply\b", r"\bkubectl\s+(?:apply|rollout)\b(?![^\n]*--dry-run)", r"\bhelm\s+(?:install|upgrade)\b(?![^\n]*--dry-run)",
                                r"\bwrangler\s+(?:deploy|publish)\b(?![^\n]*--dry-run)", r"\bgh\s+release\s+create\b", r"\bvercel\b[^\n]*--prod\b",
                                r"\b(?:npm|pnpm|yarn|bun)\b[^\n;&|]{0,80}?\bpublish(?![-\w.])(?![^\n]*--dry-run)", r"\bkubectl\b[^\n;&|]{0,80}?\b(?:apply|rollout)\b(?![^\n]*--dry-run)",
                                r"\bdocker\b[^\n;&|]{0,60}?\s--push\b", r"\bcap\s+(?:\S+\s+)?deploy(?!:(?:check|test|lint|dry|plan|status|verify|validate)|[\w-])",
                                r"\b(?:ba|z|da|k)?sh\s+(?!-[a-zA-Z]*n[a-zA-Z]*\s)(?:-\S+\s+)*[\w./~$-]*?\b(?:deploy|release|publish)(?![-_.]?(?:check|checks|test|tests|lint|dry|dryrun|plan|status|verify|validate|help|docs?|list|diff|preview|info|notes|changelog)\b)[-\w./]*",
                                r"(?:^|[\s/])deploy(?![-_.]?(?:check|checks|test|tests|lint|dry|dryrun|plan|status|verify|validate|help|docs?|list|diff|preview|info|notes)\b)[-_.\w]*\.sh\b",
                                r"\b(?:uv|hatch|flit)\s+publish\b(?![^\n]*--dry-run)",
                                r"\bgradlew?\b[^\n;&|]{0,80}?\bpublish(?!ToMavenLocal)",
                                r"\bhelmfile\b[^\n;&|]{0,80}?\b(?:apply|sync)\b",
                                r"\boc\b[^\n;&|]{0,60}?\bapply\b(?![^\n]*--dry-run)",
                                r"\bdocker(?:\s+compose|-compose)\b[^\n;&|]{0,60}?\bpush\b",
                                r"\bdocker\s+stack\s+deploy\b",
                                r"\b(?:npm|pnpm|yarn|bun)\s+(?:(?:-{1,2}[\w-]+(?:[= ]\S+)?)\s+)*(?:(?:run|run-script)\s+(?:-{1,2}[\w-]+\s+)*)?(?:deploy|release|publish)(?![A-Za-z0-9])(?![-_:.](?:check|checks|test|tests|lint|dry|dryrun|plan|status|verify|validate|help|docs?|list|diff|preview|info|notes|changelog)(?![A-Za-z0-9]))(?![^\n]*--dry-run)"]},
        "secrets": {"keywords": [r"(?:^|[\s/='\"])\.env(?:rc(?![\w.-])|\.(?!example|sample|template|dist)[\w.-]+)?(?![\w.-])",
                                 r"\bid_(?:rsa|dsa|ecdsa|ed25519)\b(?!\.pub)", r"\.(?:pem|p12|pfx)\b", r"\.netrc\b",
                                 r"\.git-credentials\b", r"\.pgpass\b", r"\.aws/credentials\b", r"\bsecurity\s+find-generic-password\b",
                                 r"\bgh\s+auth\s+token\b", r"\bprintenv\s+\w*(?:TOKEN|SECRET|PASSWORD|API_?KEY)(?!\w)"],
                    "readers": ["cat", "head", "tail", "less", "more", "bat", "nl", "tac", "strings", "xxd", "od", "hexdump", "base64",
                                "cp", "scp", "rsync", "source", ".", "grep", "egrep", "fgrep", "rg", "ag", "awk", "sed", "cut",
                                "sort", "jq", "yq", "curl", "openssl", "ssh-add", "gpg", "tar", "zip", "7z", "7za"],
                    "file_names": [r"^\.envrc$", r"^\.env(?:\.(?!example$|sample$|template$|dist$)[\w.-]+)?$", r"^id_(?:rsa|dsa|ecdsa|ed25519)$",
                                   r".*\.(?:pem|p12|pfx|jks|keystore)$", r"^\.netrc$", r"^\.git-credentials$", r"^\.pgpass$",
                                   r"^\.?credentials(?:\.json)?$", r"^service[-_]?account.*\.json$", r"^\.htpasswd$", r"^.*_secrets?\.(?:json|ya?ml)$"],
                    "env_names": r"\$\{?[A-Za-z0-9_]*(?:TOKEN|SECRET(?:_KEY)?|PASSWORD|PASSWD|API_?KEY|PRIVATE_KEY|ACCESS_KEY|CREDENTIALS?)(?![A-Za-z0-9_])"},
        "firewall": {"keywords": [r"(?:^|[;&|(`\s=)'\"])(?:ufw|iptables|ip6tables|nft|pfctl|firewall-cmd)\s"],
                     "commands": ["ufw", "iptables", "ip6tables", "iptables-restore", "ip6tables-restore", "nft", "nftables", "pfctl", "firewall-cmd"],
                     "readonly_args": ["status", "version", "--version", "-V", "help", "--help", "-h", "list", "show", "-L", "-S", "--list",
                                       "--list-rules", "--check", "-C", "-s", "-sr", "-sa", "-si", "-sn", "-sT"]},
        "ad": {"keywords": [r"\b(?:Get|Set|New|Remove|Add|Enable|Disable|Unlock|Move|Rename|Restore|Reset|Search|Grant|Revoke|Sync|Clear|Install|Uninstall|Test|Import)-AD[A-Za-z]+",
                            r"\bImport-Module\s+ActiveDirectory\b", r"\b(?:dsadd|dsmod|dsrm|dsmove|dsquery|dsget)\b", r"\bsamba-tool\s+(?:user|group|domain|computer)\b"],
               "shells": ["pwsh", "powershell", "pwsh.exe", "powershell.exe"],
               "tools": ["dsadd", "dsmod", "dsrm", "dsmove", "dsquery", "dsget", "samba-tool"]},
        "audit-trail": {"keywords": [r"\b(?:rm|shred|truncate|unlink)\b[^\n]*(?:\.claude/tierflow|\$\{?TF_STATE\}?)[^\n]*/events\b",
                                     r"\b(?:rm|mv|shred|unlink|rmdir|rmtree|rmSync|rmdirSync|unlinkSync|renameSync)\b[^\n]*(?:\.claude/tierflow|\$\{?TF_STATE\}?)(?![\w-])"]},
        "gate-integrity": {"keywords": [r"(?:^|[\s;&|(`=])(?:LD_PRELOAD|LD_AUDIT|DYLD_[A-Z_]+)=", r"\btf-(?:switch|lockctl)(?:\.py)?\s+(?:on|off|preset|allow-once|cap|repair|passphrase|init|set|protected)\b",
                                        r"(?:\.claude/tierflow|\$\{?TF_STATE\}?)/(?:switches|permits|stop)\b",
                                        r"(?:>|\btee\b|\bsed\s+-\S*i|\bmv\b|\bcp\b|\brm\b|\btruncate\b|\bln\b|\binstall\b|\bchmod\b|\bunlink\b|\bshred\b|open\(|\bwrite\w*)"
                                        r"[^\n]*(?:tierflow/(?:policy|hooks)\b|hooks\.json|tf_policy|hard\.json|tf_switch_core|tf_lock_core|tf_lock_hook|tf_lock_ledger"
                                        r"|tf-lockctl|\.local/share/tierflow|libexec/tierflow|(?:^|[\s/])lock/tf_)"]},
    },
    "switch_defaults": {"deploy": "deploy", "delete": "delete-data", "floor": "gate-integrity", "sudo": "sudo", "secrets": "secrets",
                        "firewall": "firewall", "ad": "ad", "audit-trail": "audit-trail"},
}

_p_cfg = None
_p_rx = {}


_p_ANSIC = re.compile(r"\$'((?:[^'\\]|\\.)*)'", re.S)
_p_ANSIC_ESC = re.compile(r"\\(x[0-9A-Fa-f]{1,2}|u[0-9A-Fa-f]{1,4}|U[0-9A-Fa-f]{1,8}|[0-7]{1,3}|.)", re.S)
_p_ESC1 = {"n": "\n", "t": "\t", "r": "\r"}


def _p_ansic_one(m):
    def esc(mm):
        e = mm.group(1)
        try:
            if e[0] in "xuU" and len(e) > 1:
                return chr(int(e[1:], 16))
            if e[0] in "01234567":
                return chr(int(e, 8) & 0xFF)
        except (ValueError, OverflowError):
            return ""
        return _p_ESC1.get(e, e)
    return _p_ANSIC_ESC.sub(esc, m.group(1))


_p_PRINTF = re.compile(r"\$\(\s*(?:printf|echo)(?:\s+-[A-Za-z]+)*\s+((?:[^()`\\]|\\.)*?)\s*\)|`\s*(?:printf|echo)(?:\s+-[A-Za-z]+)*\s+((?:[^`\\]|\\.)*?)\s*`", re.S)
_p_EMPTY = re.compile(r"(?<=[A-Za-z0-9_])\$(?:\{[A-Za-z_@*#?!$-][^}]{0,40}\}|[@*#?!$-])(?=[A-Za-z0-9_])|\$\(\s*\)|\$\{\}")
_p_QSTRIP = str.maketrans({"\\": None, "'": None, '"': None, ",": " ", "[": " ", "]": " "})
_p_SPACES = re.compile(r"[ \t\f\v]+")


def _p_unesc(s):
    def esc(mm):
        e = mm.group(1)
        try:
            if e[0] in "xuU" and len(e) > 1:
                return chr(int(e[1:], 16))
            if e[0] in "01234567":
                return chr(int(e, 8) & 0xFF)
        except (ValueError, OverflowError):
            return ""
        return _p_ESC1.get(e, e)
    return _p_ANSIC_ESC.sub(esc, s)


def _p_printf_one(m):
    return _p_unesc(m.group(1) if m.group(1) is not None else m.group(2))


def p_normalize(text):
    """Raw shell text with quoting tricks undone: $'..' escapes decoded, `echo x` / $(printf x) replaced by their text, empty expansions
    inside a word (s${u}do, s$@do) and empty backtick pairs dropped, quotes and backslashes removed, brackets and commas turned into spaces,
    runs of blanks collapsed. A split-up, escaped, ANSI-C quoted or expanded-away word reads as the plain word."""
    t = text
    if "$'" in t:
        t = _p_ANSIC.sub(_p_ansic_one, t)
    t = t.replace('$"', '"').replace("\\\n", "")
    if "printf" in t or "echo" in t:
        t = _p_PRINTF.sub(_p_printf_one, t)
    if "$" in t:
        t = _p_EMPTY.sub("", t)
    if "``" in t:
        t = t.replace("``", "")
    return _p_SPACES.sub(" ", t.translate(_p_QSTRIP))


def _p_valid(d):
    """A usable hard.json: every built-in class is present with a non-empty keyword list and the built-in switch defaults are kept."""
    try:
        return (isinstance(d, dict) and isinstance(d["classes"], dict) and isinstance(d["switch_defaults"], dict)
                and all(isinstance(v, dict) and isinstance(v.get("keywords"), list) for v in d["classes"].values())
                and all(isinstance(d["classes"].get(c), dict) and d["classes"][c].get("keywords")
                        and all(isinstance(k, str) and k for k in d["classes"][c]["keywords"]) for c in P_BUILTIN["classes"])
                and set(P_BUILTIN["switch_defaults"].items()) <= set(d["switch_defaults"].items()))
    except Exception:  # noqa: BLE001
        return False


def _p_paths():
    """hard.json next to this file (installed: the root-owned copy, checked); the repo copy also reads policy/hard.json."""
    here = os.path.dirname(os.path.abspath(__file__))
    c = [os.path.join(here, "hard.json")]
    if not _CFG.get("installed", True):
        c.append(os.path.normpath(os.path.join(here, "..", "plugins", "tierflow", "policy", "hard.json")))
    return c


def _p_trusted(path):
    """Installed copy: a regular file owned by root, not group or other writable. Repo copy: any regular file."""
    st = os.lstat(path)
    if not stat.S_ISREG(st.st_mode):
        return False
    if _CFG.get("installed", True) and (st.st_uid != 0 or st.st_mode & 0o022):
        return False
    return True


def p_config():
    """The lock's own hard list (hard.json, installed by install-lock.sh) when it is whole, else the built-in table (never an empty one)."""
    global _p_cfg
    if _p_cfg is None:
        _p_cfg = P_BUILTIN
        for pth in _p_paths():
            try:
                if not _p_trusted(pth):
                    continue
                with open(pth, "r", encoding="utf-8") as f:
                    d = json.load(f)
                if _p_valid(d):
                    _p_cfg = d
                    break
            except Exception:  # noqa: BLE001
                pass
    return _p_cfg


def _p_re(p, flags=0):
    k = (p, flags)
    if k not in _p_rx:
        _p_rx[k] = re.compile(p, flags)
    return _p_rx[k]


def p_item_class(it):
    """Hard class id for one finding, or None when it is soft. An explicit it["cls"] wins ("soft" or a hard id)."""
    c = it.get("cls") if isinstance(it, dict) else None
    cfg = p_config()
    if c == "soft":
        return None
    if c in cfg["classes"]:
        return c
    return cfg["switch_defaults"].get(str(it.get("switch", "")))


P_BIG = 400 * 1024   # text over this size is scanned through literal anchors (linear), never by the full regex list
_p_LOWER = {i: i + 32 for i in range(65, 91)}
_p_ANCHORS = ("sudo", "doas", "rm -", "rm\t", "rm  ", "shred", "dropdb", "drop ", "flushall", "terraform", "kubectl", "gh repo", "gh release",
              "gh auth", "npm", "pnpm", "yarn", "bun ", "docker", "cargo", "twine", "gem push", "helm", "wrangler", "vercel", "cap ", "deploy",
              "release", "publish", ".env", "id_", ".pem", ".p12", ".pfx", ".netrc", ".git-credentials", ".pgpass", ".aws/",
              "security", "printenv", "ufw", "iptables", "ip6tables", "nft", "pfctl", "firewall-cmd", "-ad", "import-module", "dsadd", "dsmod",
              "dsrm", "dsmove", "dsquery", "dsget", "samba-tool", "tierflow", "tf_state", "tf-switch", "tf-lockctl", "ld_preload", "ld_audit",
              "dyld_", "hooks.json", "tf_policy", "hard.json", "tf_switch_core", "tf_lock", "libexec", "lock/tf_", "tf-land", "tf-stop")
_p_ANCHORS = tuple(a for a in _p_ANCHORS if "\\" not in a)


def _p_hk_one(t, ids, cfg):
    for cid in ids:
        base = list(P_BUILTIN["classes"].get(cid, {}).get("keywords", ()))
        extra = [p for p in ((cfg.get(cid) or {}).get("keywords") or ()) if isinstance(p, str) and p not in base]
        for p in base + extra:
            try:
                if _p_re(p).search(t):
                    return cid
            except re.error:
                continue
    return None


def _p_hk_big(text, ids, cfg):
    """Linear scan of very large text: literal anchors are found with str.find (C speed) and the full keyword list runs only on the windows
    around them, for the raw and the normalized form. Anything over the time limit, or a text so dense with anchors that the windows are most of it,
    is scanned in chunks and denied ("unknown") when the time runs out: too big to judge is not allowed."""
    import time as _t
    t0 = _t.monotonic()
    forms = [text]
    try:
        n = p_normalize(text)
        if n != text:
            forms.append(n)
    except Exception:  # noqa: BLE001
        pass
    for t in forms:
        low = t.lower()
        if len(low) != len(t):
            low = t.translate(_p_LOWER)
        wins, dense = [], False
        for a in _p_ANCHORS:
            p, k = low.find(a), 0
            while p >= 0:
                wins.append((max(0, p - 160), p + 600))
                k += 1
                if k > 4000:
                    dense = True
                    break
                p = low.find(a, p + 1)
            if dense:
                break
        if dense or len(wins) > 40000:
            step = 64 * 1024
            wins = [(i, i + step + 2048) for i in range(0, len(t), step)]
        wins.sort()
        merged = []
        for s, e in wins:
            if merged and s <= merged[-1][1]:
                if e > merged[-1][1]:
                    merged[-1][1] = e
            else:
                merged.append([s, e])
        for s, e in merged:
            if _t.monotonic() - t0 > 1.8:
                return "unknown"
            c = _p_hk_one(t[s:e], ids, cfg)
            if c:
                return c
    return None


def p_hard_keyword(text):
    """Hard class id whose keyword appears in raw text (or in its normalized form), else None. The built-in keywords always apply, even
    when hard.json is emptied or damaged. Used when the real check crashed, timed out or cannot read the text. Text over P_BIG is scanned in
    full (head, middle and tail) through literal anchors: there is no size at which a hard word stops counting."""
    if not isinstance(text, str) or not text:
        return None
    try:
        cfg = p_config()["classes"]
    except Exception:  # noqa: BLE001
        cfg = {}
    ids = list(P_BUILTIN["classes"]) + [c for c in cfg if c not in P_BUILTIN["classes"]]
    if len(text) > P_BIG:
        return _p_hk_big(text, ids, cfg)
    forms = [text]
    try:
        n = p_normalize(text)
        if n != text:
            forms.append(n)
    except Exception:  # noqa: BLE001
        pass
    for t in forms:
        c = _p_hk_one(t, ids, cfg)
        if c:
            return c
    return None


def p_decide(items):
    """-> ("deny", reason) when any item is in a HARD class, else ("soft", warning line). No items: ("soft", "")."""
    hard, soft = [], []
    for it in items or ():
        c = p_item_class(it)
        (hard if c else soft).append((c, str(it.get("why") or it.get("switch") or "")))
    if hard:
        why = "; ".join(sorted({"%s (%s)" % (w, c) for c, w in hard}))[:600]
        return "deny", ("TierFlow blocked this call: it %s. This is a hard class, so the owner must say yes first. "
                        "Stop and ask the owner; do not try another route." % why)
    if not soft:
        return "soft", ""
    why = "; ".join(sorted({w for _, w in soft if w}))[:300]
    return "soft", "TierFlow warning: %s. Allowed, and noted in the decision log. Prefer a safer route (a branch, tf-land, or a lean run)." % why


def p_log_decision(state_dir, rule, tool="", sid="", status="", repeat_hash="", ts=None):
    """One tf.decision line (class=soft, verdict allow-warn) into today's events file. Never raises. No command text."""
    try:
        now = ts or time.time()
        rec = {"ts": round(now, 3), "v": 1, "event": "tf.decision", "session_id": str(sid or "")[:80], "tool": str(tool or "")[:40],
               "class": "soft", "rule": str(rule)[:60], "verdict": "allow-warn", "status": str(status or "")[:200],
               "repeat_hash": str(repeat_hash or "")[:16]}
        d = os.path.join(state_dir, "events")
        os.makedirs(d, mode=0o700, exist_ok=True)
        fd = os.open(os.path.join(d, time.strftime("%Y-%m-%d", time.localtime(now)) + ".jsonl"),
                     os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        try:
            os.write(fd, (json.dumps(rec, separators=(",", ":")) + "\n").encode("utf-8"))
        finally:
            os.close(fd)
        return True
    except Exception:  # noqa: BLE001
        return False


# ------------------------------------------------------------------------------------------------ command classifiers
def _p_is_secret_name(name):
    spec = p_config()["classes"]["secrets"]
    for p in spec.get("file_names", P_BUILTIN["classes"]["secrets"]["file_names"]):
        if _p_re(p).match(name):
            return True
    return False


_p_GLOB_SAMPLES = (".env", ".env.local", ".env.production", ".env.development", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", "server.pem",
                 "key.p12", "cert.pfx", "store.jks", "app.keystore", ".netrc", ".git-credentials", ".pgpass", ".htpasswd")


def _p_glob_secret(name):
    """True for a shell glob (* ? [) that can expand to a secret file name: `.e*`, `.en?`, `id_*`, `*.pem`. A glob with fewer than two
    literal characters (`*`, `.*`) never counts."""
    if not any(c in name for c in "*?["):
        return False
    if sum(1 for c in name if c not in "*?[]") < 2:
        return False
    import fnmatch
    for s in _p_GLOB_SAMPLES:
        if name.startswith(".") != s.startswith("."):
            continue
        if fnmatch.fnmatchcase(s, name):
            return True
    return False


_p_FW_WRITE = ("-F", "-X", "-A", "-I", "-D", "-R", "-P", "-N", "-Z", "-f", "-e", "-d", "-t", "add", "delete", "flush", "insert", "replace")
_p_AD_CMDLET = (r"^(?:Get|Set|New|Remove|Add|Enable|Disable|Unlock|Move|Rename|Restore|Reset|Search|Grant|Revoke|Sync|Clear|Install|"
              r"Uninstall|Test|Import)-AD[A-Za-z]+$")


def p_command_hits(base, args):
    """Classify one simple command (base name + expanded args) -> [(hard class, why)]. sudo is found by the caller (it is a wrapper)."""
    out = []
    cfg = p_config()["classes"]
    b = os.path.basename(base or "")
    args = [a for a in (args or ()) if isinstance(a, str)]
    fw = cfg["firewall"]
    if b in fw.get("commands", P_BUILTIN["classes"]["firewall"]["commands"]):
        ro = set(fw.get("readonly_args", P_BUILTIN["classes"]["firewall"]["readonly_args"]))
        if not (any(a in ro for a in args) and not any(a in _p_FW_WRITE for a in args)):
            out.append(("firewall", "changes the firewall (%s)" % b))
    ad = cfg["ad"]
    if _p_re(_p_AD_CMDLET, re.I).match(b) or b in ad.get("tools", ()):
        out.append(("ad", "runs an Active Directory command (%s)" % b))
    elif b.lower() in ad.get("shells", ()) and any(_p_re(p, re.I).search(a) for a in args for p in ad["keywords"][:2]):
        out.append(("ad", "runs Active Directory cmdlets through %s" % b))
    sc = cfg["secrets"]
    if b in sc.get("readers", P_BUILTIN["classes"]["secrets"]["readers"]):
        if b in ("cp", "mv", "install", "scp", "rsync"):   # the last path is the destination: it is written, not read
            _pi = [k for k, a in enumerate(args) if not a.startswith("-")]
            if len(_pi) >= 2 and not any(a in ("-t", "--target-directory") or a.startswith("--target-directory=") for a in args):
                args = args[:_pi[-1]]
        for a in args:
            x = a.split("=", 1)[1] if a.startswith("-") and "=" in a else a
            x = x.lstrip("@<")
            if not x or (x.startswith("-") and len(x) > 1):
                continue
            if _p_is_secret_name(os.path.basename(x.rstrip("/"))) or _p_glob_secret(os.path.basename(x.rstrip("/"))):
                out.append(("secrets", "reads a secret file (%s %s)" % (b, os.path.basename(x))))
                break
    if b in ("echo", "printf", "print") and any(_p_re(sc.get("env_names", P_BUILTIN["classes"]["secrets"]["env_names"])).search(a) for a in args):
        out.append(("secrets", "prints a token or secret variable"))
    if b == "printenv" and any(_p_re(r"^[A-Za-z0-9_]*(?:TOKEN|SECRET(?:_KEY)?|PASSWORD|PASSWD|API_?KEY|PRIVATE_KEY|ACCESS_KEY|CREDENTIALS?)$", re.I).search(a) for a in args):
        out.append(("secrets", "prints a token or secret variable"))
    if b == "security" and args[:1] in (["find-generic-password"], ["find-internet-password"]) \
            and any(a.startswith("-") and ("w" in a[1:] or "g" in a[1:]) for a in args[1:]):
        out.append(("secrets", "prints a Keychain secret"))
    if b == "gh" and args[:2] == ["auth", "token"]:
        out.append(("secrets", "prints the GitHub token"))
    return out


OWNER_BIN = ("tf-switch", "tf-lockctl")
DECODE = _L(r"\b(?:base64\s+(?:-\w*[dD]\w*|--decode)|openssl\s+(?:enc|base64)\b[^|;\n]*\s-d\b|xxd\s+-\w*r|basenc\s+--decode|uudecode)")
_DEPLOY_SAFE = _L(r"^deploy[-_.]?(?:check|checks|test|tests|lint|dry|dryrun|plan|status|verify|validate|help|docs?|list|diff|preview|info|notes)(?![A-Za-z0-9])", re.I)
_DECODE_USE = _L(r"b64decode|base64|unhexlify|fromhex|codecs\.decode|rot13|zlib\.decompress|atob\(|Buffer\.from\([^)]*(?:base64|hex)", re.I)
_INTERP_READ = _L(r"\b(?:open|read_text|read_bytes|read|readFile\w*|load|loads|getenv|environ)\b|Path\(")


def _hard_kw(text):
    return p_hard_keyword(text)


def _hard_hits(base, args):
    return p_command_hits(base, args)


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
POL_BASES = frozenset(("cat head tail less more bat nl tac strings xxd od hexdump base64 cp scp rsync source . grep egrep fgrep rg ag awk sed cut "
                       "sort jq yq curl openssl ssh-add gpg tar zip 7z 7za echo printf print printenv security gh ufw iptables ip6tables iptables-restore "
                       "ip6tables-restore nft nftables pfctl firewall-cmd pwsh powershell pwsh.exe powershell.exe dsadd dsmod dsrm dsmove "
                       "dsquery dsget samba-tool").split())


# --------------------------------------------------------------------------------------------- state
























# --------------------------------------------------------------------------------------------- ids, permits, pending
def item_key(it):
    raw = "|".join(str(it.get(k, "")) for k in ("switch", "repo", "remote_url", "ref", "sha"))
    return _hl().sha256(raw.encode("utf-8")).hexdigest()[:12]


pending_id = item_key


def unpinned(it):
    """Items that name no exact branch and commit cannot be permitted: a permit would fit every such push."""
    return it.get("sha") in ("unknown", "all") or it.get("ref") == "unresolved" or "*" in it.get("ref", "")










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
        env = {"PATH": "/usr/bin:/bin", "HOME": "/nonexistent", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
               "GIT_TERMINAL_PROMPT": "0", "GIT_OPTIONAL_LOCKS": "0", "LC_ALL": "C"}
        try:
            p = subprocess.run([GIT_BIN, "-c", "core.fsmonitor=false", "--git-dir=" + self.gitdir, "--work-tree=" + self.root] + args,
                               capture_output=True, text=True, timeout=timeout, env=env)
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
        self.extra_texts = []
        self.prot_cd = False    # a `cd` into a protected folder was seen: from then on only plain reads may follow
        self.git_seen = set()  # distinct git push-like calls the analyzer read (the text-level fail-closed check compares against it)

    def add(self, switch, why, repo="", remote_url="", ref="", sha="", **extra):
        # credentials never reach an item (so never a permit or pending file, and the item id is made from the clean URL)
        it = {"switch": switch, "repo": repo or "", "remote_url": scrub_url(remote_url or ""), "ref": scrub_url(ref or ""), "sha": sha or "",
              "why": scrub_url(why)}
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






def is_trail(path):
    p = os.path.normpath(path)
    if p == LIBEXEC_DIR or p.startswith(LIBEXEC_DIR + os.sep):
        return True
    if os.path.basename(p) in OWNER_FILES:
        return True
    for d in trail_dirs():
        if p == d or p.startswith(d + os.sep):
            return True
    return "/.tierflow/decisions" in (p + "/") and (p.endswith("/.tierflow/decisions") or "/.tierflow/decisions/" in p)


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


def _path_dirs_before_usrbin():
    out = []
    for d in (os.environ.get("PATH") or "").split(os.pathsep):
        if not d:
            continue
        if os.path.normpath(d) == "/usr/bin":
            break
        out.append(d)
    for h in _home_dirs():
        out += [os.path.join(h, ".local", "bin"), os.path.join(h, "bin")]
    return out


def is_sudo_plant(path):
    """A file named sudo, or any file in a user-owned PATH folder that comes before /usr/bin: a fake sudo the owner would run."""
    for p in (os.path.normpath(path), os.path.realpath(path)):
        if os.path.basename(p) == "sudo":
            return True
        d = os.path.dirname(p)
        for pd in _path_dirs_before_usrbin():
            for q in (os.path.normpath(pd), os.path.realpath(pd)):
                if d == q:
                    try:
                        if os.stat(q).st_uid == os.getuid() or q.startswith(tuple(h + os.sep for h in _home_dirs())):
                            return True
                    except OSError:
                        if q.startswith(tuple(h + os.sep for h in _home_dirs())):
                            return True
    return False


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
MARKER_FRAG = _L(r"tf-test|tf-real|test-marker|tf-lock-test", re.I)
DELETE_TOK = _L(r"\b(?:remove|unlink|rmtree|rename|renames|truncate|rm|rmdir|replace|ftruncate|delete|File\.delete|FileUtils)\b|\bshutil\.move\b|\.move\(", re.I)
DELETE_SUB = _L(r"remove|unlink|rmtree|rename|truncate|rmdir|shutil\.move|File\.delete|FileUtils", re.I)
TRAIL_NAMES = _L(r"events|switches|owner|decisions", re.I)
_CMP = _L(r"[\s'\"`+\\,()\[\]{}%]+")


def compact(s):
    """Text with quotes, plus signs, backslashes, brackets and spaces removed: a name built from string pieces reads whole again."""
    return _CMP.sub("", s or "")






_gate_cache = []


def gate_dirs():
    """Whole folders that are the gate itself: the lock folder (repo or libexec), the lock roots and the install kit."""
    if _gate_cache:
        return _gate_cache
    from pathlib import Path
    cands = [str(Path(__file__).resolve().parent)] + _lock_roots()
    if _CFG.get("plugin_root"):
        cands.append(os.path.join(os.path.dirname(os.path.dirname(_CFG["plugin_root"])), "lock"))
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
    if p == LIBEXEC_DIR or p.startswith(LIBEXEC_DIR + os.sep):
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
    ctx.add("plugin-code", why + " (the plugin's own code; the owner can pre-approve it with `tf-lockctl allow-once`)", repo=root, ref=ref, sha="code", cls="gate-integrity")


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
        sd = _state_dir()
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


ENV_KNOWN = _L(r"^(?:-i|-0|-v+|--ignore-environment|--null|--debug|--list-signal-handling|-u.+|--unset=.+|-C.+|--chdir=.+|-P.+|"
               r"-a.+|--argv0=.+|--default-signal(?:=.*)?|--ignore-signal(?:=.*)?|--block-signal(?:=.*)?|--help|--version)$")


def _strip_flock(rest, ctx):
    """flock [opts] FILE|FD [cmd...] and flock [opts] FILE -c 'text': -c text is shell text, the first positional is the lock."""
    k = 0
    while k < len(rest):
        x = rest[k]
        if x == "--":
            k += 1
            break
        if x in ("-c", "--command") and k + 1 < len(rest):
            ctx.extra_texts.append(rest[k + 1])
            k += 2
        elif x.startswith("--command="):
            ctx.extra_texts.append(x.split("=", 1)[1])
            k += 1
        elif x.startswith("-c") and len(x) > 2 and not x.startswith("--"):
            ctx.extra_texts.append(x[2:])
            k += 1
        elif x in ("-w", "--timeout", "-E", "--conflict-exit-code") and k + 1 < len(rest):
            k += 2
        elif x.startswith("-") and len(x) > 1:
            k += 1
        else:
            break
    rest = rest[k + 1:] if k < len(rest) else []
    if rest and rest[0] in ("-c", "--command") and len(rest) > 1:  # flock FILE -c 'text' (flock.c accepts -c after the lock name)
        ctx.extra_texts.append(rest[1])
        return rest[2:]
    if rest and rest[0].startswith("--command="):
        ctx.extra_texts.append(rest[0].split("=", 1)[1])
        return rest[1:]
    return rest


def _strip_runuser(rest, ctx):
    """runuser/su [opts] [user] [-c 'text'] [-- cmd...]: -c text is shell text; after -- or -u USER comes a command."""
    k, has_u, user_seen = 0, False, False
    while k < len(rest):
        x = rest[k]
        if x == "--":
            k += 1
            break
        if x in ("-c", "--command") and k + 1 < len(rest):
            ctx.extra_texts.append(rest[k + 1])
            k += 2
        elif x.startswith("--command="):
            ctx.extra_texts.append(x.split("=", 1)[1])
            k += 1
        elif x.startswith("-c") and len(x) > 2 and not x.startswith("--"):
            ctx.extra_texts.append(x[2:])
            k += 1
        elif x in ("-u", "--user", "-g", "--group", "-G", "--supp-group", "-s", "--shell", "-T") and k + 1 < len(rest):
            has_u = has_u or x in ("-u", "--user")
            k += 2
        elif x.startswith("-") and len(x) > 1 or x == "-":
            k += 1
        elif not has_u and not user_seen:
            user_seen = True
            k += 1
        else:
            break
    return rest[k:]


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
                elif x in ("-S", "--split-string") or (re.fullmatch(r"-[A-Za-z0-9]*S", x) and not x.startswith("--")):
                    if len(rest) > 1:
                        try:
                            rest = _sx().split(rest[1]) + rest[2:]
                        except ValueError:
                            ctx.opaque.append(" ".join(words))
                            rest = rest[2:]
                    else:
                        rest = rest[1:]
                elif x.startswith("--split-string=") or (re.match(r"^-[A-Za-z0-9]*?S.", x, re.S) and not x.startswith("--")):
                    val = x.split("=", 1)[1] if x.startswith("--") else re.match(r"^-[A-Za-z0-9]*?S(.*)$", x, re.S).group(1)
                    try:
                        rest = _sx().split(val) + rest[1:]
                    except ValueError:
                        ctx.opaque.append(" ".join(words))
                        rest = rest[1:]
                elif x.startswith("-") and x != "-":
                    if not ENV_KNOWN.match(x):
                        ctx.opaque.append(" ".join(words))  # an option this check does not know could hide a command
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
            # `tf-lease once KEY [--probe CMD] -- <cmd...>` runs <cmd> and the probe through a shell: judge both
            rest = words[1:]
            for k, x in enumerate(rest):
                if x == "--":
                    break
                if x == "--probe" and k + 1 < len(rest):
                    ctx.extra_texts.append(rest[k + 1])
                elif x.startswith("--probe="):
                    ctx.extra_texts.append(x.split("=", 1)[1])
            if "--" in rest:
                words = rest[rest.index("--") + 1:]
                continue
            return words
        if base == "flock":
            words = _strip_flock(words[1:], ctx)
            continue
        if base in ("runuser", "su"):
            words = _strip_runuser(words[1:], ctx)
            continue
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
    extra, ctx.extra_texts = ctx.extra_texts, []
    for t in extra:
        analyze_text(t, ctx, depth + 1, disk)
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
    if not disk and (base in POL_BASES or "-AD" in base or "-ad" in base):
        eargs = [a if (x := expand(a, ctx)) is None else x for a in args]
        for hcls, hwhy in p_command_hits(base, eargs):
            ctx.add(hcls, hwhy)
    if base == "tf-land":   # the owner-permitted path: the push text after it is the permitted step, not a hidden one
        for n in range(len(GIT_PUSHISH.findall(raw))):
            ctx.git_seen.add(("tf-land", raw, n))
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
    protected_guard(base, args, words, raw, body, reds, ctx)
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


# Round L: copy-type writes. A redirect or a Write call into a protected target is denied elsewhere; here the same targets are guarded
# against cp, mv, ln, tee, install, rsync, dd of=, truncate, sed -i, perl -i and interpreter one-liners. Plain readers still pass.
#
# Round L2: fail closed. The per-verb list above was a list of verbs the author remembered (rsync -a, cp -R, ln -s, mv of a folder, sed w
# were all missed). Now any segment that names a protected target is denied unless the command is on a short read allowlist.
# Protected targets: ~/.claude (the folder and all under it), ~/.claude.json, any `.claude` folder (the repo one too), user-owned PATH
# folders before /usr/bin (~/.local/bin, ~/bin ...) and any path whose last part is `sudo`. Names are matched as text (so `w~/.local/bin/x`
# inside a sed script is seen), as words after ~ / $HOME expansion, and as globs.
PROT_ALLOW = ("cat", "less", "head", "tail", "grep", "rg", "ls", "stat", "file", "wc", "diff")
PROT_GIT_OK = ("status", "log", "diff", "show")
PROT_BARE_SUDO = ("cp", "mv", "ln", "tee", "install", "ginstall", "rsync", "dd", "truncate", "touch", "gcp", "gmv", "gln", "ditto")
_PROT_FIXED = r"\.claude(?![\w-])|\.local/bin(?![\w-])|(?:~|\$HOME|\$\{HOME\})/bin(?![\w-])|/sudo(?![\w.-])"
_prot_cache = {}


def _user_bins():
    """User-owned PATH folders that come before /usr/bin (a fake command dropped there runs instead of the real one)."""
    out = []
    homes = tuple(h.rstrip(os.sep) + os.sep for h in _home_dirs())
    for pd in _path_dirs_before_usrbin():
        for q in dict.fromkeys((os.path.normpath(pd), os.path.realpath(pd))):
            if not os.path.isabs(q) or q == os.sep:
                continue
            try:
                mine = os.stat(q).st_uid == os.getuid()
            except OSError:
                mine = False
            if mine or q.startswith(homes):
                out.append(q)
    return list(dict.fromkeys(out))


def _prot_tops():
    key = (os.environ.get("HOME"), os.environ.get("PATH"), os.getuid())
    if key not in _prot_cache:
        tops = []
        homes = list(_home_dirs())
        for h in list(homes):
            homes.append(os.path.realpath(h))
        for h in dict.fromkeys(homes):
            tops += [os.path.join(h, ".claude"), os.path.join(h, ".claude.json")]
        tops += _user_bins()
        tops = list(dict.fromkeys(tops))
        lits = [re.escape(t) + r"(?![\w-])" for t in tops]
        lits += [re.escape(h.rstrip(os.sep) + "/bin") + r"(?![\w-])" for h in homes]
        _prot_cache.clear()
        _prot_cache[key] = (tops, re.compile("|".join([_PROT_FIXED] + lits)))
    return _prot_cache[key]


def prot_text(t):
    """True when the text holds a protected name (as plain text, also with its quotes and brackets removed)."""
    if not t:
        return False
    rx = _prot_tops()[1]
    return bool(rx.search(t) or rx.search(compact(t)))


def prot_path(p):
    for q in dict.fromkeys((os.path.normpath(p), os.path.realpath(p))):
        if ".claude" in q.split(os.sep) or os.path.basename(q) in (".claude.json", "sudo"):
            return True
        for t in _prot_tops()[0]:
            if q == t or q.startswith(t.rstrip(os.sep) + os.sep):
                return True
    return False


def _glob_cm(pc, c):
    import fnmatch
    if c.startswith(".") and not pc.startswith("."):
        return False
    return fnmatch.fnmatchcase(c, pc)


def prot_glob(pat, ctx):
    """A word with * ? [ whose expansion can reach a protected folder: compared part by part (a leading dot needs a dot in the pattern)."""
    if not re.search(r"[*?\[]", pat):
        return False
    full = os.path.normpath(pat if os.path.isabs(pat) else os.path.join(ctx.cwd, pat))
    pcs = [c for c in full.split(os.sep) if c]
    for t in _prot_tops()[0]:
        tcs = [c for c in t.split(os.sep) if c]
        if len(pcs) >= len(tcs) and all(_glob_cm(pc, c) for pc, c in zip(pcs, tcs)):
            return True
    if any(c == ".claude" for c in pcs):
        return True
    try:
        import glob as _g
        for k, hit in enumerate(_g.iglob(full)):
            if prot_path(hit):
                return True
            if k > 400:
                break
    except Exception:  # noqa: BLE001
        pass
    return False


def names_prot_word(w, ctx, bare_sudo=False):
    for v in dict.fromkeys((w, w.split("=", 1)[-1])):
        if not v:
            continue
        if prot_text(v):
            return True
        e = expand(v, ctx)
        if e is None:
            continue
        if prot_glob(e, ctx):
            return True
        if e == "sudo" and not bare_sudo:
            continue
        if prot_path(rp(e, ctx)):
            return True
    return False


PROT_NOTE = ("This is a guard rail: a text check that catches the usual slips, not the lock. The managed root hook is the real lock, "
             "and it takes precedence over everything here.")
FIND_WRITERS = ("-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprint0", "-fprintf", "-fls")


def _msg_values(args):
    """Message texts of `git commit|tag` (-m x, -mx, -am x, --message x, --message=x): text for the log, never a write target.
    Any `$(...)` or backtick inside is analyzed on its own as a sub command, so the text itself can be left out here."""
    vals, skip = [], set()
    for i, a in enumerate(args):
        if i in skip:
            continue
        if a in ("--message",) or re.fullmatch(r"-[A-Za-z]*m", a):
            if i + 1 < len(args):
                vals.append(args[i + 1])
                skip.add(i + 1)
        elif a.startswith("--message="):
            vals.append(a.split("=", 1)[1])
        elif re.fullmatch(r"-[A-Za-z]*m.+", a) and not a.startswith("--"):
            vals.append(a[a.index("m") + 1:])
    return [v for v in vals if v]


_QUOTED = re.compile(r"""'[^']*'|"(?:[^"\\$`]|\\.)*\"""")


def _text_only(base, args, words, raw, body, reds):
    """For commands whose protected-looking text is only text (git commit/tag messages, echo/printf strings): (words, raw, body) without it.
    None when the command is not of that kind. A redirect is checked by the caller either way."""
    if base in ("echo", "printf"):
        keep = _QUOTED.sub("", raw)
        return [], keep, ""
    if base == "git" and args[:1] in (["commit"], ["tag"]):
        vals = _msg_values(args[1:])
        if not vals:
            return None
        rest = list(args)
        for v in vals:   # drop the one argument that carries each message (the flag-attached forms first), never every equal argument
            for k, a in enumerate(rest):
                if a == "--message=" + v or (a.endswith(v) and re.fullmatch(r"-[A-Za-z]*m", a[:len(a) - len(v)])):
                    del rest[k]
                    break
            else:
                if v in rest:
                    rest.remove(v)
        keep = raw
        for v in sorted(vals, key=len, reverse=True):
            keep = keep.replace(v, " ", 1)
        return [base] + rest, keep, ""   # heredoc text (-F - <<EOF) is the message too
    return None


def protected_guard(base, args, words, raw, body, reds, ctx):
    """Deny any segment that names a protected target, unless it is a plain read: cat, less, head, tail, grep, rg, ls, stat, file, wc,
    diff, git status/log/diff/show, find without -delete/-exec/-fprint. A read still fails when a redirect or an --output flag points at a
    protected target. Not targets: the message of git commit/tag, echo/printf strings, and a `cd` into a protected folder (only plain
    reads may follow it)."""
    if base == "tf-land":
        return
    if base in ("cd", "pushd"):
        if any(names_prot_word(t, ctx, True) for _op, t in reds):
            ctx.add("floor", "redirects output into a protected target (Claude settings and config, a user-owned PATH folder or a file named sudo). " + PROT_NOTE)
        elif any(not a.startswith("-") and names_prot_word(a, ctx) for a in args):
            ctx.prot_cd = True
        return
    plain_find = base == "find" and not any(a in FIND_WRITERS or a.startswith("-fprint") for a in args)
    if base in PROT_ALLOW or plain_find or (base == "git" and args and args[0] in PROT_GIT_OK):
        bad = any(names_prot_word(t, ctx) for _op, t in reds) or any(a.startswith("--output") and names_prot_word(a, ctx) for a in args)
        if not bad:
            return
        ctx.add("floor", "a %s command writes into a protected target (Claude settings and config, a user-owned PATH folder or a file named sudo). %s" % (base, PROT_NOTE))
        return
    if ctx.prot_cd:
        ctx.add("floor", "a %s command runs in a protected target folder (after cd) and is not a plain read (allowed: cat, less, head, tail, grep, rg, ls, stat, "
                         "file, wc, diff, git status/log/diff/show, find without -exec/-delete). %s" % (base or "shell", PROT_NOTE))
        return
    only = _text_only(base, args, words, raw, body, reds)
    if only is not None:
        words, raw, body = only
    hit = prot_text(raw) or prot_text(body) or any(names_prot_word(w, ctx, i > 0 and base in PROT_BARE_SUDO) for i, w in enumerate(words)) \
        or any(names_prot_word(t, ctx, True) for _op, t in reds)
    if hit:
        ctx.add("floor", "a %s command names a protected target (Claude settings and config, a .claude folder, a user-owned PATH folder or a file named sudo) "
                         "and is not a plain read (allowed: cat, less, head, tail, grep, rg, ls, stat, file, wc, diff, git status/log/diff/show). %s"
                % (base or "shell", PROT_NOTE))


def handle_redirects(reds, words, body, ctx, disk, raw):
    base = os.path.basename(words[0]) if words else ""
    for op, tgt in reds:
        if names_prot_word(tgt, ctx, True):
            ctx.add("floor", "redirects output into a protected target (Claude settings and config, a user-owned PATH folder or a file named sudo). " + PROT_NOTE)
            continue
        t = expand(tgt, ctx)
        if t is None:
            if trail_text(tgt):
                ctx.add("floor", "writes into the switch files or the audit trail")
            elif re.search(r"settings[^/]*\.json|\.claude\.json|(?:^|/)sudo$", tgt):
                ctx.add("floor", "redirects output into a Claude settings file or a file named sudo")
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
        if is_sudo_plant(path):
            ctx.add("floor", "redirects output into a file named sudo or a user-owned folder before /usr/bin on PATH")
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
            _deploy_script(args[0], ctx)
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
    if base == "claude":
        if any(a in ("--bare", "--settings", "--setting-sources") or a.startswith(("--settings=", "--setting-sources=")) for a in args):
            ctx.add("floor", "starts a nested claude with --bare or its own settings, which can run without the managed lock hook")
        return
    if base == "tf-fable" and args[:1] == ["ask"]:
        n = (ctx.state or {}).get("fable_today")
        if n is None or n >= MAX_FABLE:
            ctx.add("floor", "runs `tf-fable ask` but today's Fable calls are used up (%s of %d in count.log) or the count cannot be read"
                    % ("?" if n is None else n, MAX_FABLE), cls="soft")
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
        _deploy_script(cmd0, ctx)
        scan_file(cmd0, ctx, depth, "auto")


def _deploy_script(path, ctx):
    """`./deploy.sh`, `bash scripts/deploy.sh`, `sh x.sh`, `source deploy.sh` and `. deploy.sh` all hit the deploy switch the same way."""
    e = expand(path, ctx)
    if e is None:
        return
    pth = rp(e, ctx)
    if re.match(r"^(deploy|release|publish)(\.\w+)?$|^deploy[-_]", os.path.basename(pth)) and not _DEPLOY_SAFE.search(os.path.basename(pth)):
        ctx.add("deploy", "runs a deploy script (%s)" % os.path.basename(pth), repo=_repo_root(ctx), ref="script:" + pth,
                sha=_script_sha(ctx, pth))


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
        _deploy_script(args[i], ctx)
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


def _script_sha(ctx, pth):
    """A deploy permit binds the script CONTENT: sha = <head>.<first 20 hex of sha256(script bytes)>. A changed body is a different item, so
    the permit no longer fits. A script that cannot be read whole is `unknown` (unpinned, never permitted). A script written earlier in the
    same command counts by its text."""
    try:
        if pth in ctx.written:
            data = ctx.written[pth].encode("utf-8", "replace")
        else:
            with open(pth, "rb") as f:
                data = f.read(8 * 1024 * 1024 + 1)
            if len(data) > 8 * 1024 * 1024:
                return "unknown"
        return "%s.%s" % (_head_sha(ctx) or "nohead", _hl().sha256(data).hexdigest()[:20])
    except OSError:
        return "unknown"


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


GIT_PLAIN = frozenset(("lfs", "flow", "filter-repo", "gui", "citool", "whatchanged", "show-branch", "check-ignore", "check-attr", "rev-list", "var",
                       "update-index", "write-tree", "commit-tree", "read-tree", "symbolic-ref", "pack-refs", "prune", "repack", "cherry", "stage",
                       "column", "diff-index", "diff-files", "ls-files", "for-each-repo", "get-tar-commit-id", "interpret-trailers", "mailinfo",
                       "mailsplit", "merge-file", "mergetool", "difftool", "pack-objects", "unpack-file", "verify-pack", "verify-tag", "fmt-merge-msg",
                       "credential", "fast-export", "fast-import", "rerere", "replace", "patch-id", "prune-packed", "quiltimport", "svn", "p4", "gitk",
                       "show-index", "index-pack", "unpack-objects", "stripspace", "check-ref-format", "check-mailmap", "cvsimport", "annotate", "archive"))


def _git_unknown(ctx, why):
    """Fail closed: a git call that may push, whose target cannot be read. Unpinned, so it is denied while a merge switch is ON."""
    root = _repo_root(ctx)
    for sw in ("merge-main", "merge-integration"):
        ctx.add(sw, why, repo=root, ref="unresolved", sha="unknown")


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
    if any(k.startswith("alias.") for k in cfgs):
        _git_unknown(ctx, "`git -c alias.…` can hide a push behind an alias")
    if i >= len(args):
        return
    sub, rest = args[i], args[i + 1:]
    if sub in ("push", "send-pack", "receive-pack"):
        ctx.git_seen.add((sub, tuple(rest)))
    if sub in ("send-pack", "receive-pack", "http-push", "remote-ext"):
        _git_unknown(ctx, "`git %s` pushes objects and refs" % sub)
        return
    repo = find_repo(cwd, gitdir, work)
    if sub == "push" and cfgs:
        _push_cfg_main(cfgs, repo, ctx)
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
            if sub.lower() not in GIT_PLAIN:
                _git_unknown(ctx, "`git %s` is not a known git command, and no alias of that name can be read (it may be an alias that pushes)" % sub[:40])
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
        if sub.lower() not in GIT_PLAIN:
            _git_unknown(ctx, "`git %s` is not a known git command, and no alias of that name can be read (it may be an alias that pushes)" % sub[:40])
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
        dst = _strip_heads(dst)
        if dst in MAIN_NAMES or dst.startswith("release/") or dst in INTEG_NAMES or "main" in dst.split("/") or "master" in dst.split("/"):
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
    if any(re.search(r"[$`]", p) for p in (pos if remote_opt else pos[1:])):
        raise Unresolved("a refspec holds $, ${ or a backtick, so it counts as the main branch")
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
        if not cls and ("main" in name.split("/") or "master" in name.split("/")):
            cls = "merge-main"   # main as a path segment (feat/main, remotes/origin/main) counts as main
        base = {"repo": root, "remote_url": url, "ref": ref, "sha": sha, "remote": rname or remote}
        if cls:
            ctx.add(cls, "push %s the protected branch %s" % ("deletes" if d else "to", name), **base)
        if f or force:
            ctx.add("force-push", "force push to %s" % name, **base)
        if d:
            ctx.add("delete", "deletes the remote branch %s" % name, **base)


def _strip_heads(x):
    return re.sub(r"^(?:refs/)?heads/", "", x)


MAIN_SEG = _L(r"(?:^|[/:+\s=,])(?:main|master)(?=$|[/:\s,])")


def _push_cfg_main(cfgs, repo, ctx):
    """`git -c remote.x.push=...main... push`: any -c value with main as a path segment counts as a push to main."""
    for k, v in cfgs.items():
        if not k.startswith("alias.") and MAIN_SEG.search(v or ""):
            ctx.add("merge-main", "`git -c %s=…` sets a push refspec that names main" % k[:40], repo=repo.root if repo else "",
                    ref="refs/heads/main", sha="unknown")
            return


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
            if is_sudo_plant(full):
                ctx.add("floor", "writes a file named sudo or into a user-owned folder that comes before /usr/bin on PATH (a fake sudo)")
                return
            if is_code(full):
                code_item(ctx, "edits plugin code", "path:" + os.path.realpath(full))
                return
            if any(q == t or q.startswith(t.rstrip(os.sep) + os.sep) for q in (full, os.path.realpath(full)) for t in _prot_tops()[0]):   # round L2: plugin code keeps its own owner permit above; the rest of ~/.claude is closed
                ctx.add("floor", "edits a protected target (Claude settings and config folder, a user-owned PATH folder or a file named sudo)")
                return


GIT_WORD = _L(r"(?<![\w.])git\b(?!\.)")
GIT_PUSHISH = _L(r"(?<![\w./-])(?:push|send-pack|receive-pack|http-push)(?![\w-])|-c\s*['\"]?\s*alias\.|(?<![\w.])alias\.\w|git-(?:send|receive)-pack", re.I)
SAFE_TOOLS = ("Read", "Glob", "Grep", "LS", "NotebookRead", "TodoWrite", "WebFetch", "WebSearch", "ToolSearch", "Skill", "TaskOutput", "TaskStop",
              "TaskList", "TaskGet", "BashOutput", "KillShell", "KillBash", "AskUserQuestion", "ExitPlanMode", "EnterPlanMode", "SlashCommand",
              "TaskCreate", "TaskUpdate", "EnterWorktree", "ExitWorktree")


def text_fail_closed(text, ctx):
    """Fail closed on text the structured read cannot vouch for: `git` together with push, send-pack, receive-pack, `-c alias.` or an
    alias name, anywhere in the text (quotes, awk system(), coproc, busybox, socat EXEC, python -c, perl -e ...). A push the analyzer
    read itself (a plain `git push origin feat`) is not counted, so plain reads and ordinary pushes of other branches stay allowed."""
    if not text or not GIT_WORD.search(text):
        return
    hits = len(GIT_PUSHISH.findall(text))
    if hits > len(ctx.git_seen):
        _git_unknown(ctx, "the text holds `git` together with push, send-pack, receive-pack or an alias that the command reader cannot follow")


def _strings(obj, depth=0):
    if depth > 8:
        return
    if isinstance(obj, str):
        yield obj
    elif isinstance(obj, dict):
        for k, v in obj.items():
            yield from _strings(k, depth + 1)
            yield from _strings(v, depth + 1)
    elif isinstance(obj, (list, tuple)):
        for v in obj:
            yield from _strings(v, depth + 1)


PATH_KEYS = ("path", "file", "file_path", "filepath", "target", "destination", "dest", "paths", "files", "src", "source", "directory", "dir", "cwd")
ARGV_KEYS = ("args", "argv", "arguments")


def _tool_texts(obj, key="", depth=0):
    """(kind, text) pairs for one tool input. Argv arrays are joined into one quoted command string (`command` + `args`, or `argv`), and
    their parts are not judged alone. Values under a path-like key come out as kind "path-field"; everything else as "text"."""
    import shlex
    if depth > 8:
        return
    if isinstance(obj, str):
        yield ("path-field" if key in PATH_KEYS else "text"), obj
    elif isinstance(obj, dict):
        for k, v in obj.items():
            lk = k.lower() if isinstance(k, str) else ""
            if lk in ARGV_KEYS and isinstance(v, (list, tuple)) and v and all(isinstance(x, (str, int, float)) for x in v):
                head = obj.get("command") if isinstance(obj.get("command"), str) and lk != "argv" else None
                parts = ([head] if head else []) + [str(x) for x in v]
                yield "text", " ".join(shlex.quote(x) for x in parts)
                continue
            yield from _tool_texts(v, lk, depth + 1)
    elif isinstance(obj, (list, tuple)):
        for v in obj:
            yield from _tool_texts(v, key, depth + 1)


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
        fr = fable_bash_reason(cmd)
        if fr:
            ctx.add("floor", fr, cls="soft")
        analyze_text(cmd, ctx)
        text_fail_closed(cmd, ctx)
    elif tool in ("Read", "Grep"):   # secret files (dotenv, keys, credentials) are a HARD class for the read tools too
        for v in ((ti.get("file_path"),) if tool == "Read" else (ti.get("path"), ti.get("glob"))):
            if isinstance(v, str) and v:
                for hcls, hwhy in _hard_hits("cat", [os.path.expanduser(v)]):
                    ctx.add(hcls, hwhy)
    elif tool in ("Edit", "Write", "MultiEdit", "NotebookEdit"):
        classify_edit(ti, ctx.cwd, ctx)
    elif tool.startswith("mcp__"):
        classify_mcp(tool, ti, ctx.cwd, ctx)
        # round L: an MCP shell tool (mcp__terminal__run_in_terminal {"command": ...}) runs real commands: every string field is judged too.
        # round L2: argv arrays are joined into one command first; path-like fields are checked against the protected targets, and only a
        # tool whose name says read/get/list/search may name one.
        is_read = bool(re.search(r"read|get|list|search", tool.lower().split("__")[-1]))
        for key, s in _tool_texts(ti):
            if len(s) <= 1:
                continue
            if key == "path-field":
                if names_prot_word(s, ctx, True) and not is_read:
                    ctx.add("floor", "MCP tool %s names a protected target (Claude settings and config, a user-owned PATH folder or a file named sudo) and is not a read tool" % tool)
                continue
            analyze_text(s, ctx)
            text_fail_closed(s, ctx)
    elif tool not in SAFE_TOOLS and tool not in ("Agent", "Task", "Workflow"):
        # Monitor, PowerShell, future tools: every string in the input is run through the command classifier
        for key, s in _tool_texts(ti):
            if len(s) > 1:
                analyze_text(s, ctx)
                text_fail_closed(s, ctx)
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
    hit = [t for t in ctx.opaque if KW.search(t) or p_hard_keyword(t)] + [t for t in ctx.opaque_disk if KW_DISK.search(t)]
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


def emit_deny(text):
    sys.stdout.write(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                                                         "permissionDecisionReason": text}}))
    sys.stdout.flush()

# --------------------------------------------------------------------------------------------- paths and trail (lock version)
def _home_dirs():
    out = []
    try:
        import pwd
        out.append(pwd.getpwuid(os.getuid()).pw_dir)
    except Exception:  # noqa: BLE001
        pass
    out.append(os.path.expanduser("~"))
    return [h for h in dict.fromkeys(out) if h and h != "~"]


def _lock_roots():
    out = []
    for r in ([_CFG["root"]] if _CFG["root"] else []) + list(REAL_ROOTS):
        for x in (os.path.normpath(r), os.path.realpath(r)):
            if x not in out:
                out.append(x)
    return out


def trail_dirs():
    """The lock root(s) and the user-side trail folders (guard rails, still protected from agents)."""
    out = _lock_roots()
    for h in _home_dirs():
        s = os.path.join(h, ".claude", "tierflow")
        for base in (s, os.path.realpath(s)):
            for x in ("switches", "events", "help", "arbiter", "owner", "stop"):
                d = os.path.join(base, x)
                if d not in out:
                    out.append(d)
    return out


def _owner_path(path):
    p = os.path.normpath(path)
    if os.path.basename(p) in OWNER_FILES:
        return True
    for h in _home_dirs():
        s = os.path.join(h, ".claude", "tierflow")
        for st in (s, os.path.realpath(s)):
            d = os.path.join(st, "owner")
            if p == d or p.startswith(d + os.sep):
                return True
    return False


def code_roots():
    """Plugin code folders: the repo copy (repo mode only, or the injected plugin_root) and the install folder, with real paths."""
    roots = []
    if _CFG.get("plugin_root"):
        roots.append(_CFG["plugin_root"])
    elif not _CFG["installed"]:
        from pathlib import Path
        roots.append(str(Path(__file__).resolve().parent.parent / "plugins" / "tierflow"))
    for h in _home_dirs():
        roots.append(os.path.join(h, ".local", "share", "tierflow", "plugins", "tierflow"))
    out = []
    for r in roots:
        for x in (os.path.normpath(r), os.path.realpath(r)):
            if x not in out:
                out.append(x)
    return out or [LIBEXEC_DIR]


# --------------------------------------------------------------------------------------------- Fable rules
FABLE_REASON = ("TierFlow blocked this call: Fable is reached only through `tf-fable ask`, only by the leader session, and at most %d "
                "calls a day." % MAX_FABLE)


def agent_pins_fable(name, cwd):
    """True when the agent file for `name` (frontmatter `model:`) resolves to a fable model."""
    if not name or not name[0].isalnum() or any(not (ch.isalnum() or ch in ":._-") for ch in name):
        return False
    base = name.split(":")[-1]
    roots = [os.path.join(cwd or os.getcwd(), ".claude", "agents")] + [os.path.join(h, ".claude", "agents") for h in _home_dirs()]
    for r in roots:
        try:
            with open(os.path.join(r, base + ".md"), "r", encoding="utf-8", errors="replace") as f:
                head = f.read(4096)
        except OSError:
            continue
        if head.startswith("---"):
            fm = head.split("---", 2)[1] if head.count("---") >= 2 else head
            for ln in fm.splitlines():
                k, _, v = ln.partition(":")
                if k.strip().lower() == "model" and "fable" in v.lower():
                    return True
    return False


def _named(obj, depth=0):
    """Values of every key called model or subagent_type, at any depth (a Workflow input nests its agent calls)."""
    out = []
    if depth > 6:
        return out
    if isinstance(obj, dict):
        for k, v in obj.items():
            if k in ("model", "subagent_type") and isinstance(v, str):
                out.append(v)
            else:
                out += _named(v, depth + 1)
    elif isinstance(obj, list):
        for v in obj:
            out += _named(v, depth + 1)
    return out


def fable_agent_reason(ti, cwd):
    names = _named(ti)
    if any("fable" in n.lower() for n in names) or any(agent_pins_fable(n, cwd) for n in names):
        return FABLE_REASON
    return None


def fable_bash_reason(cmd):
    c = cmd.lower()
    flat = re.sub(r"[\"'\\]", "", c)
    if re.search(r"(?<![\w-])claude(?![\w-])", flat) and re.search(r"(?:--[\w-]*model|\s-m)[=\s]*[\w./:@-]*f\w*able", flat) and "fable" in flat:
        return FABLE_REASON
    if re.search(r"(?<![\w-])claude(?![\w-])", c) and re.search(r"--model[=\s]*[$`]|base64", c) and "fable" in c:
        return FABLE_REASON
    if re.search(r"(?<![\w-])claude(?![\w-])", c) and re.search(r"(?:--[\w-]*model|\s-m|\w*model\w*=)[=\s'\"]*[\w./:@-]*fable", c):
        return FABLE_REASON
    return None


# --------------------------------------------------------------------------------------------- reading the lock (secure)
def _check_chain(real_root, uid, stop):
    """Every folder from the real lock root up to / (or up to `stop` in repo mode): a real folder, owner uid, no group/other write."""
    p = real_root
    while True:
        st = os.lstat(p)
        if not stat.S_ISDIR(st.st_mode) or st.st_uid != uid or st.st_mode & 0o022:
            raise PermissionError("folder %s is not a root-trusted folder" % p)
        if p == "/" or (stop is not None and p == stop):
            return
        p = os.path.dirname(p)


def _append_flag(fd, name):
    flags = _CFG["flags"]
    if flags is not None and name in flags:
        return bool(flags[name])
    st = os.fstat(fd)
    if hasattr(st, "st_flags"):  # macOS, BSD
        return bool(st.st_flags & getattr(stat, "SF_APPEND", 0x00040000))
    import fcntl
    import struct
    req = (2 << 30) | (struct.calcsize("l") << 16) | (ord("f") << 8) | 1  # FS_IOC_GETFLAGS = _IOR('f', 1, long)
    buf = fcntl.ioctl(fd, req, b"\0" * struct.calcsize("l"))
    return bool(struct.unpack("l", buf)[0] & 0x00000020)  # FS_APPEND_FL


def _open_log(name, write=False):
    """used.log / count.log: O_NOFOLLOW, regular, not group/other writable, append-only flag set. -> fd."""
    p = os.path.join(_CFG["root"], name)
    fd = os.open(p, (os.O_WRONLY | os.O_APPEND if write else os.O_RDONLY) | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0))
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_mode & 0o022:
            raise PermissionError("%s is not a plain file or is group/other writable" % name)
        if not _append_flag(fd, name):
            raise PermissionError("%s has no append-only flag" % name)
        return fd
    except BaseException:
        os.close(fd)
        raise


def _read_log(name):
    fd = _open_log(name)
    try:
        if os.fstat(fd).st_size > 4 * 1024 * 1024:
            raise PermissionError("%s is too large" % name)
        chunks = []
        while True:
            b = os.read(fd, 1 << 20)
            if not b:
                break
            chunks.append(b)
        return b"".join(chunks).decode("utf-8", "replace")
    finally:
        os.close(fd)


def _default(problem=None):
    d = led.default_state(problem)
    d.setdefault("problem", problem)
    d["used_ids"] = set()
    d["fable_today"] = None
    return d


def load_state():
    """Fail closed: any doubt returns every switch on and a non-empty `problem`."""
    try:
        root = _CFG["root"]
        _check_chain(root, _CFG["uid"], _CFG["stop"])
        st = led.read_state(root, _CFG["uid"])
        if st.get("problem"):
            return _default(st["problem"])
        used, fab = set(), 0
        for ln in _read_log("used.log").splitlines():
            w = ln.split()
            if len(w) >= 2 and w[0] == "used":
                used.add(w[1])
        today = time.strftime("%Y-%m-%d")
        for ln in _read_log("count.log").splitlines():
            w = ln.split()
            if len(w) >= 2 and w[0] == "fable" and w[1] == today:
                fab += 1
        out = _default()
        out.update(st)
        out["problem"] = None
        out["used_ids"], out["fable_today"] = used, fab
        return out
    except Exception as e:  # noqa: BLE001  fail closed
        return _default("lock state not trusted (%s)" % (e.args[-1] if e.args and isinstance(e.args[-1], str) else type(e).__name__))


def permit_valid(st, it, now=None):
    """An exact, unexpired permit under the lock root, with no `used <id>` line. Never with a damaged state."""
    if st.get("problem") or unpinned(it):
        return False
    try:
        if item_key(it) in st.get("used_ids", ()):
            return False
        d = os.path.join(_CFG["root"], "permits")
        ds = os.lstat(d)
        if not stat.S_ISDIR(ds.st_mode) or ds.st_uid != _CFG["uid"] or ds.st_mode & 0o022:
            return False
        return led.permit_ok(_CFG["root"], it, _CFG["uid"], now)
    except Exception:  # noqa: BLE001
        return False


def use_permit(it):
    """Single use: append `used <id> <sha>` to used.log BEFORE the call goes through. False when that cannot be done."""
    try:
        sha = str(it.get("sha") or "-")
        if not re.fullmatch(r"[A-Za-z0-9._-]{1,64}", sha):
            sha = "-"
        fd = _open_log("used.log", write=True)
        try:
            data = ("used %s %s\n" % (item_key(it), sha)).encode("ascii")
            return os.write(fd, data) == len(data)
        finally:
            os.close(fd)
    except Exception:  # noqa: BLE001
        return False


def consume_permit(st, it, now=None):
    """Every permit is single use. Check-and-mark is one step under an exclusive flock on LOCK_ROOT/.lock (the same lock the root
    writer takes): re-read used.log, check the permit, append `used <id> <sha>`. False (deny) when any part fails. Parallel hooks: one wins."""
    import fcntl
    fd = None
    try:
        fd = os.open(os.path.join(_CFG["root"], ".lock"), os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0))
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return False
        fcntl.flock(fd, fcntl.LOCK_EX)
        used = set()
        for ln in _read_log("used.log").splitlines():
            w = ln.split()
            if len(w) >= 2 and w[0] == "used":
                used.add(w[1])
        fresh = dict(st)
        fresh["used_ids"] = used
        if not permit_valid(fresh, it, now):
            return False
        return use_permit(it)
    except Exception:  # noqa: BLE001  fail closed
        return False
    finally:
        if fd is not None:
            try:
                os.close(fd)   # closing the descriptor drops the flock
            except OSError:
                pass


_URL_CRED = _L(r"(?i)\b([a-z][a-z0-9+.-]*://)[^/@\s]*@")
_URL_TOKEN = _L(r"(?i)([?&;](?:access_token|token|private_token|oauth_token|auth|key|apikey|api_key|password|passwd|secret)=)[^&\s#]*")
_BARE_TOKEN = _L(r"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_-]{16,}|xox[abpr]-[A-Za-z0-9-]{10,}|sk-[A-Za-z0-9_-]{20,})\b")


def scrub_url(s):
    """Strip credentials (user:pass@, user@, tokens in the query or as bare token words) from a remote URL or other text."""
    if not isinstance(s, str):
        return s
    s = _URL_CRED.sub(lambda m: m.group(1), s)
    s = _URL_TOKEN.sub(lambda m: m.group(1) + "REDACTED", s)
    return _BARE_TOKEN.sub("REDACTED", s)


def _pending_dir():
    if _CFG["pending_dir"]:
        return _CFG["pending_dir"]
    if _CFG["installed"]:
        h = _home_dirs()
        return os.path.join(h[0], ".claude", "tierflow", "switches", "pending") if h else None
    return None


def write_pending(it):
    """Best effort: a pending item file in the user's own folder for `sudo tf-lockctl allow-once ID FILE`. Not part of the lock."""
    try:
        d = _pending_dir()
        if not d:
            return
        os.makedirs(d, mode=0o700, exist_ok=True)
        rec = {"id": item_key(it), "switch": it["switch"], "repo": scrub_url(it.get("repo", "")), "remote_url": scrub_url(it.get("remote_url", "")),
               "ref": scrub_url(it.get("ref", "")), "sha": it.get("sha", ""), "why": scrub_url(it.get("why", "")), "ts": round(time.time(), 3), "status": "pending"}
        with open(os.path.join(d, rec["id"] + ".json"), "w", encoding="utf-8") as f:
            json.dump(rec, f)
    except Exception:  # noqa: BLE001
        pass


# --------------------------------------------------------------------------------------------- hook main
def reason_for(denied, st):
    lines = []
    for it in denied:
        sw = it["switch"]
        tag = "[%s] " % sw
        if sw == "floor":
            lines.append(tag + "TierFlow blocked this call: it %s. Agents are never allowed to do this. Use `tf-lockctl show` to read." % it["why"])
        elif sw == "plugin-code":
            lines.append(tag + "TierFlow blocked this call: it %s. This needs an owner allow-once: ask the owner to run `sudo tf-lockctl allow-once %s <pending-file>` "
                         "(item: repo %s, ref %s, sha %s), then repeat the same call. Do not try another route."
                         % (it["why"], item_key(it), it.get("repo", ""), it.get("ref", ""), it.get("sha", "")))
        elif sw == "spend":
            lines.append(tag + "TierFlow blocked this call: %s. Spending has no safe off switch yet, so agents may not do it. Ask the owner to do it." % it["why"])
        elif sw in ("sudo", "secrets", "firewall", "ad"):
            lines.append(tag + "TierFlow blocked this call: it %s. This class always needs the owner's yes. Stop and ask the owner; do not try another route." % it["why"])
        elif sw == "opaque":
            lines.append(tag + "TierFlow blocked this call: %s. Write the command out in plain form (no variables or eval in the command name)." % it["why"])
        elif unpinned(it):
            lines.append(tag + "TierFlow blocked this call: %s. Switch '%s' is ON and this step does not name one exact branch and commit, so it cannot be permitted. "
                         "Rewrite it as a push of one named branch from a known folder, then ask the owner." % (it["why"], sw))
        else:
            lines.append(tag + "TierFlow blocked this call: %s. Switch '%s' is ON. Stop and ask the owner. Recommended answer: approve only if the arbiter verify record "
                         "for this commit is accepted. Owner step: `sudo tf-lockctl allow-once %s <pending-file>` (item: repo %s, ref %s, sha %s). "
                         "Do not try another route; every route is checked."
                         % (it["why"], sw, item_key(it), it.get("repo", ""), it.get("ref", ""), it.get("sha", "")))
    if st.get("problem"):
        lines.append("Lock state is not trusted (%s), so every switch counts as on." % st["problem"])
    return " ".join(lines)


def emit_deny(text):
    sys.stdout.write(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                                                         "permissionDecisionReason": text}}))
    sys.stdout.flush()


def emit_warn(text):
    """Soft verdict: one additionalContext line and NO permissionDecision (the call is never auto-approved)."""
    sys.stdout.write(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "additionalContext": text}}))
    sys.stdout.flush()


def _cmd_text():
    """Best-effort command or path text of the raw hook input, for the fail-mode keyword scan."""
    raw = _RAW or ""
    try:
        d = json.loads(raw)
        ti = d.get("tool_input") if isinstance(d, dict) else None
        if isinstance(ti, dict):
            parts = [str(v) for v in _strings(ti)]
            if parts:
                return "\n".join(parts)
    except Exception:  # noqa: BLE001
        pass
    return raw.replace("\\n", "\n")


def _state_dir():
    """The user's own TierFlow state folder, for the decision log (not part of the lock)."""
    pd = _CFG.get("pending_dir")
    if pd:
        return os.path.dirname(os.path.dirname(pd))
    h = os.path.expanduser("~")
    if h == "~":
        hs = _home_dirs()
        h = hs[0] if hs else None
    return os.path.join(h, ".claude", "tierflow") if h else None


def fail_mode(why):
    """Crash, bad input, setup problem or over budget: deny only when a HARD keyword is in the text, else allow with one warning."""
    try:
        cls = p_hard_keyword(_cmd_text())
    except BaseException:  # noqa: BLE001
        cls = "unknown"
    if cls:
        emit_deny("TierFlow blocked this call: the lock check %s and the text holds a hard-class word (%s), so it stops when it cannot be sure." % (why, cls))
        return
    emit_warn("TierFlow warning: the lock check %s, so this call was not checked. Nothing in it is in a hard class, so it is allowed." % why)
    try:
        sd = _state_dir()
        if sd:
            p_log_decision(sd, "lock-check-failed", status=why)
    except BaseException:  # noqa: BLE001
        pass


def _on_budget(signum, frame):
    try:
        fail_mode("ran out of time (%d s)" % int(BUDGET))
    finally:
        os._exit(0)


class SetupError(Exception):
    pass


class LoaderSetupError(SetupError):
    """A loader variable can inject code into the hook itself: this setup error is always a HARD deny."""


def _loader_var():
    for k in sorted(os.environ):
        if os.environ.get(k) and (k in ("LD_PRELOAD", "LD_AUDIT", "LD_LIBRARY_PATH") or k.startswith("DYLD_")):
            return k
    return ""


def _repo_temp_roots():
    """Repo/test mode only (never called for an installed copy): the system temp dirs, same rule as tf_gate._in_system_temp:
    gettempdir(), /tmp, /private/tmp and the macOS per-user temp dir os.confstr(65537)."""
    import tempfile
    roots = {os.path.realpath("/tmp"), os.path.realpath("/private/tmp")}
    try:
        roots.add(os.path.realpath(tempfile.gettempdir()))
    except Exception:  # noqa: BLE001
        pass
    try:
        roots.add(os.path.realpath(os.confstr(65537)))
    except (AttributeError, ValueError, OSError):
        pass
    return {r for r in roots if r not in ("", "/")}


def _setup(installed, lock_root, argv):
    """Fill _CFG. Installed: baked root, uid 0, no argv. Repo copy: --root DIR in the temp dir with the .tf-lock-test marker."""
    k = _loader_var()
    if k:
        raise LoaderSetupError("the loader variable %s is set" % k)
    if installed:
        if not lock_root or not isinstance(lock_root, str):
            raise SetupError("the hook was not stamped with a lock root")
        _CFG.update({"root": os.path.realpath(lock_root), "uid": 0, "installed": True, "flags": None, "plugin_root": None,
                     "pending_dir": None, "stop": None})
        return
    args = list(argv[1:])
    if len(args) == 2 and args[0] == "--root":
        d = args[1]
    elif len(args) == 1 and args[0].startswith("--root="):
        d = args[0][len("--root="):]
    else:
        raise SetupError("lock hook not installed (the repo copy needs --root DIR)")
    real = os.path.realpath(d)
    tmps = _repo_temp_roots()
    if real in tmps or not any(real.startswith(t.rstrip(os.sep) + os.sep) for t in tmps):
        raise SetupError("lock hook not installed (--root must be a folder under the system temp dir)")
    st = os.lstat(real)
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid() or st.st_mode & 0o022:
        raise SetupError("--root is not a private folder of the current user")
    for r in REAL_ROOTS:
        rr = os.path.realpath(r)
        if real == rr or rr.startswith(real + os.sep):
            raise SetupError("--root equals or contains the real lock root")
    mk = os.path.join(real, ".tf-lock-test")
    try:
        ms = os.lstat(mk)
    except OSError:
        raise SetupError("--root has no .tf-lock-test marker")
    if not stat.S_ISREG(ms.st_mode) or ms.st_uid != os.getuid():
        raise SetupError("--root has no .tf-lock-test marker")
    with open(mk, "r", encoding="utf-8") as f:
        txt = f.read(65536)
    meta = json.loads(txt) if txt.strip() else {}
    if not isinstance(meta, dict) or set(meta) - {"flags", "plugin_root", "pending_dir"}:
        raise SetupError("the .tf-lock-test marker holds unknown keys")
    flags = meta.get("flags")
    if flags is not None and (not isinstance(flags, dict) or any(not isinstance(v, bool) for v in flags.values())):
        raise SetupError("the .tf-lock-test marker flags are not a name to true/false map")
    _CFG.update({"root": real, "uid": os.getuid(), "installed": False, "flags": flags, "plugin_root": meta.get("plugin_root"),
                 "pending_dir": meta.get("pending_dir"), "stop": real})


def main(installed, lock_root, argv):
    global _RAW
    signal.signal(signal.SIGALRM, _on_budget)
    signal.setitimer(signal.ITIMER_REAL, BUDGET)
    try:
        try:
            raw = sys.stdin.buffer.read(MAX_STDIN)
            if len(raw) >= MAX_STDIN:
                raw += sys.stdin.buffer.read(MAX_STDIN_BIG - MAX_STDIN)
                if sys.stdin.buffer.read(1):
                    emit_deny("TierFlow blocked this call: the call text is larger than the %d MB limit, so it cannot be checked." % (MAX_STDIN_BIG >> 20))
                    os._exit(0)
            _RAW = raw.decode("utf-8", "replace")
        except Exception:  # noqa: BLE001
            raw = b""
        try:
            _setup(installed, lock_root, argv)
        except (SetupError, OSError, ValueError) as e:
            if isinstance(e, LoaderSetupError):
                emit_deny("TierFlow blocked this call: the lock check is not set up (%s). A loader variable can change what the hook runs, so this always stops." % e)
                os._exit(0)
            fail_mode("is not set up (%s)" % (e if isinstance(e, SetupError) else type(e).__name__))
            os._exit(0)
        data = json.loads(raw.decode("utf-8"))
        if not isinstance(data, dict):
            raise ValueError("hook input is not an object")
        tool = str(data.get("tool_name") or "")
        ti = data.get("tool_input") or {}
        cwd = data.get("cwd") or os.getcwd()
        sid = str(data.get("session_id") or "")
        denied, warned, st = [], [], _default()
        if tool in ("Agent", "Task", "Workflow"):
            fr = fable_agent_reason(ti, cwd)
            if fr:
                warned.append({"switch": "floor", "cls": "soft", "why": "starts a subagent that runs on Fable", "repo": "", "remote_url": "", "ref": "", "sha": ""})
        elif tool not in SAFE_TOOLS or tool in ("Read", "Grep"):
            res = classify(tool, ti, cwd)
            items = [{"switch": "opaque", "why": "shell text that cannot be read and holds a hard-stop word"}] if res == "opaque" else res
            if items:
                st = _lazy_state()
                now = time.time()
                spent = set()
                cmd_txt = _cmd_text()
                for it in items:
                    if it["switch"] == "opaque" and "cls" not in it:
                        it["cls"] = p_hard_keyword(cmd_txt) or "soft"
                for it in items:
                    sw = it["switch"]
                    is_hard = bool(p_item_class(it))
                    if sw in ("floor", "spend", "opaque") or sw not in SW + PERMIT_ONLY:
                        if sw == "opaque" and all(v == "off" for k, v in st["switches"].items() if k != "spend"):
                            continue
                        (denied if is_hard else warned).append(it)
                    elif st["switches"].get(sw, "on") == "off":
                        continue
                    elif item_key(it) in spent:
                        continue   # same permit twice in one call: the first use was marked
                    elif consume_permit(st, it, now):
                        spent.add(item_key(it))
                    else:
                        (denied if is_hard else warned).append(it)
        if denied:
            for it in denied:
                if it["switch"] not in ("floor", "spend", "opaque") and it["switch"] in SW + PERMIT_ONLY and not unpinned(it):
                    write_pending(it)
            emit_deny(reason_for(denied, st))
            os._exit(0)
        if warned:
            verdict, text = p_decide(warned)
            if text:
                if st.get("problem"):
                    text += " Lock state is not trusted (%s), so every switch counts as on." % st["problem"]
                for w in warned:
                    if w["switch"] == "plugin-code" and not unpinned(w):
                        write_pending(w)
                        text += " Owner pre-approval, if wanted: `sudo tf-lockctl allow-once %s <pending-file>`." % item_key(w)
                        break
                emit_warn(text)
                sd = _state_dir()
                if sd:
                    for rule in sorted({w["switch"] for w in warned}):
                        p_log_decision(sd, rule, tool, sid, "; ".join(w["why"] for w in warned if w["switch"] == rule)[:200])
        os._exit(0)
    except SystemExit:
        raise
    except BaseException as e:  # noqa: BLE001
        try:
            fail_mode("hit an error (%s)" % type(e).__name__)
        finally:
            os._exit(0)
