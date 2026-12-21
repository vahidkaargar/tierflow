# TierFlow 1.21 policy drift: the lock core embeds its own copy of the hard-list engine (p_* in lock/tf_lock_core.py). It must
# give the same verdict as plugins/tierflow/policy/tf_policy.py for the v111 corpus and the v117 cases, in both config modes
# (repo hard.json, and the built-in table). Runs standalone (bash tests/v119-policy-drift.sh) or sourced by tests/run.sh.
if ! command -v ok >/dev/null 2>&1; then
  n=0; DR_STANDALONE=1
  ok(){ n=$((n+1)); }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi
DRT="$(mktemp -d "${TMPDIR:-/tmp}/tfdrift.XXXXXX")"
cat > "$DRT/drift.py" <<'PYEOF'
import importlib.util, json, os, re, shlex, sys
D = os.environ["DR_D"]
sys.path.insert(0, os.path.join(D, "lock"))
sys.dont_write_bytecode = True
def load(name, path):
    sp = importlib.util.spec_from_file_location(name, path)
    m = importlib.util.module_from_spec(sp); sp.loader.exec_module(m); return m
LK = load("tf_lock_core_drift", os.path.join(D, "lock", "tf_lock_core.py"))
PO = load("tf_policy_drift", os.path.join(D, "plugins", "tierflow", "policy", "tf_policy.py"))
LK._CFG["installed"] = False   # repo mode: the lock core also reads policy/hard.json
N = [0]
def check(cond, msg):
    if not cond:
        print("FAIL: " + msg); sys.exit(1)
    N[0] += 1
# inputs: v111 corpus commands and paths, v117 command strings
texts = []
for ln in open(os.path.join(D, "tests", "fixtures", "v111-switch-corpus.jsonl"), encoding="utf-8"):
    if not ln.strip():
        continue
    r = json.loads(ln); ti = r.get("input") or {}
    for k in ("command", "file_path", "path"):
        if isinstance(ti.get(k), str):
            texts.append(ti[k])
for ln in open(os.path.join(D, "tests", "v117-soft.sh"), encoding="utf-8"):
    for m in re.finditer(r'\b(?:hard|soft|free)\("((?:[^"\\]|\\.)*)"', ln):
        texts.append(m.group(1).replace('\\"', '"'))
    for m in re.finditer(r"\"command\": \"((?:[^\"\\]|\\.)*)\"", ln):
        texts.append(m.group(1))
extra = ["", "ls", "sudo ls", "cat .env", "rm -rf /var/x", "./deploy.sh", "ufw allow 22", "Get-ADUser x", "tf-switch off x", "journalctl --vacuum-time=1d",
         "echo $GITHUB_TOKEN", "rm -rf $TF_STATE/events"]
texts += extra
check(len(texts) >= 150, "drift input has %d texts, need >= 150" % len(texts))
def segs(t):
    out = []
    for part in re.split(r"&&|\|\||[;|\n]", t):
        try:
            tk = shlex.split(part)
        except ValueError:
            tk = part.split()
        if tk:
            out.append((tk[0], tk[1:]))
    return out
def same_mode(tag):
    n_cls = 0
    for t in texts:
        a, b = LK.p_hard_keyword(t), PO.hard_keyword(t)
        check(a == b, "[%s] hard_keyword differs for %r: lock=%r policy=%r" % (tag, t[:80], a, b))
        n_cls += bool(a)
        for base, args in segs(t):
            a, b = LK.p_command_hits(base, args), PO.command_hits(base, args)
            check(a == b, "[%s] command_hits differs for %r %r: lock=%r policy=%r" % (tag, base, args[:4], a, b))
        a, b = LK._p_is_secret_name(os.path.basename(t)), PO._is_secret_name(os.path.basename(t))
        check(a == b, "[%s] secret-name verdict differs for %r" % (tag, t[:80]))
    check(n_cls >= 10, "[%s] drift corpus must hit hard classes (got %d)" % (tag, n_cls))
    sws = ["deploy", "delete", "floor", "sudo", "secrets", "firewall", "ad", "audit-trail", "spend", "merge-main", "merge-integration", "force-push",
           "opaque", "plugin-code", "wipe-logs", "nope", ""]
    clss = [None, "soft", "sudo", "secrets", "firewall", "ad", "deploy", "delete-data", "gate-integrity", "audit-trail", "bogus"]
    for sw in sws:
        for c in clss:
            it = {"switch": sw, "why": "w %s" % sw}
            if c is not None:
                it["cls"] = c
            a, b = LK.p_item_class(it), PO.item_class(it)
            check(a == b, "[%s] item_class differs for %r: lock=%r policy=%r" % (tag, it, a, b))
    sets = [[], [{"switch": s, "why": "x " + s} for s in sws[:4]], [{"switch": s, "why": "x " + s} for s in sws[8:12]],
            [{"switch": "spend", "why": "s"}, {"switch": "sudo", "why": "t"}], [{"switch": "opaque", "why": "o", "cls": "soft"}]]
    for it in sets:
        a, b = LK.p_decide(it), PO.decide(it)
        check(a == b, "[%s] decide differs for %r: lock=%r policy=%r" % (tag, it, a, b))
# mode 1: repo hard.json
LK._p_cfg = None; PO._cfg = None
same_mode("hard.json")
check(LK.p_config() == PO.config(), "same hard list loaded by both")
# mode 2: built-in tables
check(LK.P_BUILTIN == PO.BUILTIN, "built-in tables are identical")
LK._p_cfg = LK.P_BUILTIN; PO._cfg = PO.BUILTIN
same_mode("builtin")
print("drift ok %d" % N[0])
PYEOF
out="$(DR_D="$D" python3 -I "$DRT/drift.py" 2>&1)"; rc=$?
if [ "$rc" = "0" ]; then ok; else echo "FAIL: policy drift: $out"; exit 1; fi
case "$out" in *"drift ok"*) ok;; *) echo "FAIL: drift test did not finish: $out"; exit 1;; esac
rm -rf "$DRT"
if [ "${DR_STANDALONE:-}" = "1" ]; then echo "v119 ok"; fi
