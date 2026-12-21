"""TierFlow soft-gate policy (1.21). Python 3.9+, stdlib only.

Owner rule: nothing is hard-blocked except the HARD classes in hard.json. Every other finding is SOFT: the call goes
through, with one warning line in additionalContext and one tf.decision record (class=soft, rule, verdict allow-warn).

HARD classes (deny, the owner must say yes):
  sudo            any sudo/doas
  delete-data     permanent delete of real data or files (agent-made temp/scratch dirs are exempt in the classifier)
  deploy          production deploy and package publish
  secrets         reading or printing secret files and tokens (dotenv files, keys, credential files)
  firewall        ufw, iptables, nft, pfctl and friends (read-only forms are soft)
  ad              Active Directory cmdlets and ds* tools
  audit-trail     wipe of the TierFlow audit trail
  gate-integrity  writes to switch/permit state files, owner commands, variables that redirect the state

API
  decide(items) -> ("deny"|"soft", reason)   items: dicts with "switch", "why" and an optional "cls" ("soft" or a hard id)
  item_class(item) -> hard class id or None
  hard_keyword(text) -> hard class id or None   (fail mode: crash/unparseable input denies only when this hits)
  command_hits(base, args) -> [(class, why)]    (new classifiers: secrets, firewall, ad; args already expanded)
  warn_json(text) / deny_json(text) -> hook output dicts (no permissionDecision on a warning: the call is never auto-approved)
  log_decision(state_dir, rule, ...)  one tf.decision line (no command text)
If hard.json is missing or damaged the built-in table below is used, never "all soft".
"""
import json
import os
import re
import time

BUILTIN = {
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

_cfg = None
_rx = {}


_ANSIC = re.compile(r"\$'((?:[^'\\]|\\.)*)'", re.S)
_ANSIC_ESC = re.compile(r"\\(x[0-9A-Fa-f]{1,2}|u[0-9A-Fa-f]{1,4}|U[0-9A-Fa-f]{1,8}|[0-7]{1,3}|.)", re.S)
_ESC1 = {"n": "\n", "t": "\t", "r": "\r"}


def _ansic_one(m):
    def esc(mm):
        e = mm.group(1)
        try:
            if e[0] in "xuU" and len(e) > 1:
                return chr(int(e[1:], 16))
            if e[0] in "01234567":
                return chr(int(e, 8) & 0xFF)
        except (ValueError, OverflowError):
            return ""
        return _ESC1.get(e, e)
    return _ANSIC_ESC.sub(esc, m.group(1))


_PRINTF = re.compile(r"\$\(\s*(?:printf|echo)(?:\s+-[A-Za-z]+)*\s+((?:[^()`\\]|\\.)*?)\s*\)|`\s*(?:printf|echo)(?:\s+-[A-Za-z]+)*\s+((?:[^`\\]|\\.)*?)\s*`", re.S)
_EMPTY = re.compile(r"(?<=[A-Za-z0-9_])\$(?:\{[A-Za-z_@*#?!$-][^}]{0,40}\}|[@*#?!$-])(?=[A-Za-z0-9_])|\$\(\s*\)|\$\{\}")
_QSTRIP = str.maketrans({"\\": None, "'": None, '"': None, ",": " ", "[": " ", "]": " "})
_SPACES = re.compile(r"[ \t\f\v]+")


def _unesc(s):
    def esc(mm):
        e = mm.group(1)
        try:
            if e[0] in "xuU" and len(e) > 1:
                return chr(int(e[1:], 16))
            if e[0] in "01234567":
                return chr(int(e, 8) & 0xFF)
        except (ValueError, OverflowError):
            return ""
        return _ESC1.get(e, e)
    return _ANSIC_ESC.sub(esc, s)


def _printf_one(m):
    return _unesc(m.group(1) if m.group(1) is not None else m.group(2))


def normalize(text):
    """Raw shell text with quoting tricks undone: $'..' escapes decoded, `echo x` / $(printf x) replaced by their text, empty expansions
    inside a word (s${u}do, s$@do) and empty backtick pairs dropped, quotes and backslashes removed, brackets and commas turned into spaces,
    runs of blanks collapsed. A split-up, escaped, ANSI-C quoted or expanded-away word reads as the plain word."""
    t = text
    if "$'" in t:
        t = _ANSIC.sub(_ansic_one, t)
    t = t.replace('$"', '"').replace("\\\n", "")
    if "printf" in t or "echo" in t:
        t = _PRINTF.sub(_printf_one, t)
    if "$" in t:
        t = _EMPTY.sub("", t)
    if "``" in t:
        t = t.replace("``", "")
    return _SPACES.sub(" ", t.translate(_QSTRIP))


def _valid(d):
    """A usable hard.json: every built-in class is present with a non-empty keyword list and the built-in switch defaults are kept."""
    try:
        return (isinstance(d, dict) and isinstance(d["classes"], dict) and isinstance(d["switch_defaults"], dict)
                and all(isinstance(v, dict) and isinstance(v.get("keywords"), list) for v in d["classes"].values())
                and all(isinstance(d["classes"].get(c), dict) and d["classes"][c].get("keywords")
                        and all(isinstance(k, str) and k for k in d["classes"][c]["keywords"]) for c in BUILTIN["classes"])
                and set(BUILTIN["switch_defaults"].items()) <= set(d["switch_defaults"].items()))
    except Exception:  # noqa: BLE001
        return False


def config():
    """hard.json next to this file when it is whole, else the built-in table (never an empty one)."""
    global _cfg
    if _cfg is None:
        _cfg = BUILTIN
        try:
            with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "hard.json"), "r", encoding="utf-8") as f:
                d = json.load(f)
            if _valid(d):
                _cfg = d
        except Exception:  # noqa: BLE001
            pass
    return _cfg


def _re(p, flags=0):
    k = (p, flags)
    if k not in _rx:
        _rx[k] = re.compile(p, flags)
    return _rx[k]


def item_class(it):
    """Hard class id for one finding, or None when it is soft. An explicit it["cls"] wins ("soft" or a hard id)."""
    c = it.get("cls") if isinstance(it, dict) else None
    cfg = config()
    if c == "soft":
        return None
    if c in cfg["classes"]:
        return c
    return cfg["switch_defaults"].get(str(it.get("switch", "")))


BIG = 400 * 1024   # text over this size is scanned through literal anchors (linear), never by the full regex list
_LOWER = {i: i + 32 for i in range(65, 91)}
_ANCHORS = ("sudo", "doas", "rm -", "rm\t", "rm  ", "shred", "dropdb", "drop ", "flushall", "terraform", "kubectl", "gh repo", "gh release",
              "gh auth", "npm", "pnpm", "yarn", "bun ", "docker", "cargo", "twine", "gem push", "helm", "wrangler", "vercel", "cap ", "deploy",
              "release", "publish", ".env", "id_", ".pem", ".p12", ".pfx", ".netrc", ".git-credentials", ".pgpass", ".aws/",
              "security", "printenv", "ufw", "iptables", "ip6tables", "nft", "pfctl", "firewall-cmd", "-ad", "import-module", "dsadd", "dsmod",
              "dsrm", "dsmove", "dsquery", "dsget", "samba-tool", "tierflow", "tf_state", "tf-switch", "tf-lockctl", "ld_preload", "ld_audit",
              "dyld_", "hooks.json", "tf_policy", "hard.json", "tf_switch_core", "tf_lock", "libexec", "lock/tf_", "tf-land", "tf-stop")
_ANCHORS = tuple(a for a in _ANCHORS if "\\" not in a)


def _hk_one(t, ids, cfg):
    for cid in ids:
        base = list(BUILTIN["classes"].get(cid, {}).get("keywords", ()))
        extra = [p for p in ((cfg.get(cid) or {}).get("keywords") or ()) if isinstance(p, str) and p not in base]
        for p in base + extra:
            try:
                if _re(p).search(t):
                    return cid
            except re.error:
                continue
    return None


def _hk_big(text, ids, cfg):
    """Linear scan of very large text: literal anchors are found with str.find (C speed) and the full keyword list runs only on the windows
    around them, for the raw and the normalized form. Anything over the time limit, or a text so dense with anchors that the windows are most of it,
    is scanned in chunks and denied ("unknown") when the time runs out: too big to judge is not allowed."""
    import time as _t
    t0 = _t.monotonic()
    forms = [text]
    try:
        n = normalize(text)
        if n != text:
            forms.append(n)
    except Exception:  # noqa: BLE001
        pass
    for t in forms:
        low = t.lower()
        if len(low) != len(t):
            low = t.translate(_LOWER)
        wins, dense = [], False
        for a in _ANCHORS:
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
            c = _hk_one(t[s:e], ids, cfg)
            if c:
                return c
    return None


def hard_keyword(text):
    """Hard class id whose keyword appears in raw text (or in its normalized form), else None. The built-in keywords always apply, even
    when hard.json is emptied or damaged. Used when the real check crashed, timed out or cannot read the text. Text over BIG is scanned in
    full (head, middle and tail) through literal anchors: there is no size at which a hard word stops counting."""
    if not isinstance(text, str) or not text:
        return None
    try:
        cfg = config()["classes"]
    except Exception:  # noqa: BLE001
        cfg = {}
    ids = list(BUILTIN["classes"]) + [c for c in cfg if c not in BUILTIN["classes"]]
    if len(text) > BIG:
        return _hk_big(text, ids, cfg)
    forms = [text]
    try:
        n = normalize(text)
        if n != text:
            forms.append(n)
    except Exception:  # noqa: BLE001
        pass
    for t in forms:
        c = _hk_one(t, ids, cfg)
        if c:
            return c
    return None


def decide(items):
    """-> ("deny", reason) when any item is in a HARD class, else ("soft", warning line). No items: ("soft", "")."""
    hard, soft = [], []
    for it in items or ():
        c = item_class(it)
        (hard if c else soft).append((c, str(it.get("why") or it.get("switch") or "")))
    if hard:
        why = "; ".join(sorted({"%s (%s)" % (w, c) for c, w in hard}))[:600]
        return "deny", ("TierFlow blocked this call: it %s. This is a hard class, so the owner must say yes first. "
                        "Stop and ask the owner; do not try another route." % why)
    if not soft:
        return "soft", ""
    why = "; ".join(sorted({w for _, w in soft if w}))[:300]
    return "soft", "TierFlow warning: %s. Allowed, and noted in the decision log. Prefer a safer route (a branch, tf-land, or a lean run)." % why


def warn_json(text, event="PreToolUse"):
    return {"hookSpecificOutput": {"hookEventName": event, "additionalContext": text}}


def deny_json(text):
    return {"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": text}}


def log_decision(state_dir, rule, tool="", sid="", status="", repeat_hash="", ts=None):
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
def _is_secret_name(name):
    spec = config()["classes"]["secrets"]
    for p in spec.get("file_names", BUILTIN["classes"]["secrets"]["file_names"]):
        if _re(p).match(name):
            return True
    return False


_GLOB_SAMPLES = (".env", ".env.local", ".env.production", ".env.development", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", "server.pem",
                 "key.p12", "cert.pfx", "store.jks", "app.keystore", ".netrc", ".git-credentials", ".pgpass", ".htpasswd")


def _glob_secret(name):
    """True for a shell glob (* ? [) that can expand to a secret file name: `.e*`, `.en?`, `id_*`, `*.pem`. A glob with fewer than two
    literal characters (`*`, `.*`) never counts."""
    if not any(c in name for c in "*?["):
        return False
    if sum(1 for c in name if c not in "*?[]") < 2:
        return False
    import fnmatch
    for s in _GLOB_SAMPLES:
        if name.startswith(".") != s.startswith("."):
            continue
        if fnmatch.fnmatchcase(s, name):
            return True
    return False


_FW_WRITE = ("-F", "-X", "-A", "-I", "-D", "-R", "-P", "-N", "-Z", "-f", "-e", "-d", "-t", "add", "delete", "flush", "insert", "replace")
_AD_CMDLET = (r"^(?:Get|Set|New|Remove|Add|Enable|Disable|Unlock|Move|Rename|Restore|Reset|Search|Grant|Revoke|Sync|Clear|Install|"
              r"Uninstall|Test|Import)-AD[A-Za-z]+$")


def command_hits(base, args):
    """Classify one simple command (base name + expanded args) -> [(hard class, why)]. sudo is found by the caller (it is a wrapper)."""
    out = []
    cfg = config()["classes"]
    b = os.path.basename(base or "")
    args = [a for a in (args or ()) if isinstance(a, str)]
    fw = cfg["firewall"]
    if b in fw.get("commands", BUILTIN["classes"]["firewall"]["commands"]):
        ro = set(fw.get("readonly_args", BUILTIN["classes"]["firewall"]["readonly_args"]))
        if not (any(a in ro for a in args) and not any(a in _FW_WRITE for a in args)):
            out.append(("firewall", "changes the firewall (%s)" % b))
    ad = cfg["ad"]
    if _re(_AD_CMDLET, re.I).match(b) or b in ad.get("tools", ()):
        out.append(("ad", "runs an Active Directory command (%s)" % b))
    elif b.lower() in ad.get("shells", ()) and any(_re(p, re.I).search(a) for a in args for p in ad["keywords"][:2]):
        out.append(("ad", "runs Active Directory cmdlets through %s" % b))
    sc = cfg["secrets"]
    if b in sc.get("readers", BUILTIN["classes"]["secrets"]["readers"]):
        if b in ("cp", "mv", "install", "scp", "rsync"):   # the last path is the destination: it is written, not read
            _pi = [k for k, a in enumerate(args) if not a.startswith("-")]
            if len(_pi) >= 2 and not any(a in ("-t", "--target-directory") or a.startswith("--target-directory=") for a in args):
                args = args[:_pi[-1]]
        for a in args:
            x = a.split("=", 1)[1] if a.startswith("-") and "=" in a else a
            x = x.lstrip("@<")
            if not x or (x.startswith("-") and len(x) > 1):
                continue
            if _is_secret_name(os.path.basename(x.rstrip("/"))) or _glob_secret(os.path.basename(x.rstrip("/"))):
                out.append(("secrets", "reads a secret file (%s %s)" % (b, os.path.basename(x))))
                break
    if b in ("echo", "printf", "print") and any(_re(sc.get("env_names", BUILTIN["classes"]["secrets"]["env_names"])).search(a) for a in args):
        out.append(("secrets", "prints a token or secret variable"))
    if b == "printenv" and any(_re(r"^[A-Za-z0-9_]*(?:TOKEN|SECRET(?:_KEY)?|PASSWORD|PASSWD|API_?KEY|PRIVATE_KEY|ACCESS_KEY|CREDENTIALS?)$", re.I).search(a) for a in args):
        out.append(("secrets", "prints a token or secret variable"))
    if b == "security" and args[:1] in (["find-generic-password"], ["find-internet-password"]) \
            and any(a.startswith("-") and ("w" in a[1:] or "g" in a[1:]) for a in args[1:]):
        out.append(("secrets", "prints a Keychain secret"))
    if b == "gh" and args[:2] == ["auth", "token"]:
        out.append(("secrets", "prints the GitHub token"))
    return out
