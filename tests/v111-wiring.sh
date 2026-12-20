# TierFlow 1.11 wiring checks, Task A: owner gates, B9 attacks, B6 tamper and repair, B2 twins, seam audit.
# Runs standalone (bash tests/v111-wiring.sh) or sourced by tests/v111.sh. Temp state; pass with an empty HOME and CI=1.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  VW_STANDALONE=1
fi
VW="$(mktemp -d)"
VW_OLD=("${TF_STATE-}" "${HOME-}" "${TF_TEST-}" "${CLAUDECODE-}")
export TF_TEST=1 TF_STATE="$VW/state" HOME="$VW/home" PYTHONDONTWRITEBYTECODE=1
unset CLAUDECODE TF_SWITCH_PROC TF_OWNER_NONCE
mkdir -p "$TF_STATE" "$HOME"
: > "$TF_STATE/.tf-test-marker"
export VW D
# bash 3.2 (macOS /bin/bash) cannot parse a heredoc inside $(...): write the driver to a file first
cat > "$VW/drv.py" <<'PYEOF'
import importlib.machinery, importlib.util, json, os, subprocess, sys, tempfile, time, pty, select, re
D = os.environ["D"]; VW = os.environ["VW"]
PL = os.path.join(D, "plugins", "tierflow")
n = 0
def check(c, m):
    global n
    if not c:
        print("FAIL: " + m); sys.exit(1)
    n += 1
def load(path, name):
    ld = importlib.machinery.SourceFileLoader(name, path); sp = importlib.util.spec_from_loader(name, ld)
    m = importlib.util.module_from_spec(sp); ld.exec_module(m); return m
GATE = load(os.path.join(PL, "bin", "tf_gate.py"), "gate")
H = load(os.path.join(PL, "hooks", "tf-switch.py"), "hsw")
HOOKPY = os.path.join(PL, "hooks", "tf-switch.py")
CLI = os.path.join(PL, "bin", "tf-switch")
S = os.environ["TF_STATE"]

def base_env(state, extra=None):
    e = dict(os.environ); e.pop("CLAUDECODE", None)
    e.update({"TF_STATE": state, "TF_TEST": "1", "HOME": os.path.join(VW, "home"), "PYTHONDONTWRITEBYTECODE": "1"})
    e.update(extra or {})
    return e

def hook(cmd=None, tool="Bash", ti=None, state=S):
    inp = {"session_id": "s1", "cwd": VW, "tool_name": tool, "tool_input": ti if ti is not None else {"command": cmd}}
    p = subprocess.run([sys.executable, HOOKPY], input=json.dumps(inp), capture_output=True, text=True, env=base_env(state), timeout=30)
    return "deny" in p.stdout

def ptyrun(argv, typed, state=S, extra=None, delay=0.8):
    m, s = pty.openpty()
    p = subprocess.Popen([sys.executable] + argv, stdin=s, stdout=s, stderr=s, close_fds=True, env=base_env(state, extra))
    os.close(s); time.sleep(delay)
    try: os.write(m, (typed + "\n").encode())
    except OSError: pass  # macOS: the child already exited and closed the pty (EIO); the asserts below judge its rc and output
    out, end = b"", time.time() + 20
    while time.time() < end:
        r, _, _ = select.select([m], [], [], 1.0)
        if not r:
            if p.poll() is not None: break
            continue
        try: d = os.read(m, 4096)
        except OSError: break
        if not d: break
        out += d
    p.wait()
    return p.returncode, out.decode("utf-8", "replace")

def fresh_state(name, marker=True):
    d = os.path.join(VW, name); os.makedirs(d, exist_ok=True)
    if marker: open(os.path.join(d, ".tf-test-marker"), "w").close()
    return d

# ---------------------------------------------------------------- 1 gate API
check(GATE.test_mode() is True, "test_mode true with TF_TEST=1 + marker + temp state")
check(GATE.seam("TF_NOW") is None, "seam unset is None")
os.environ["TF_NOW"] = "5"; check(GATE.seam("TF_NOW") == "5", "seam reads in test mode"); del os.environ["TF_NOW"]
check(GATE.real_effects_allowed() is False, "test mode: no real effects")
os.environ["TF_TEST"] = "0"; check(GATE.test_mode() is False, "TF_TEST!=1 is not test mode"); os.environ["TF_TEST"] = "1"
os.remove(os.path.join(S, ".tf-test-marker")); check(GATE.test_mode() is False, "no marker is not test mode")
open(os.path.join(S, ".tf-test-marker"), "w").close()
open(os.path.join(S, ".tf-real"), "w").close(); check(GATE.test_mode() is False, ".tf-real turns test mode off")
check(GATE.real_effects_allowed() is True, ".tf-real: real effects allowed")
os.remove(os.path.join(S, ".tf-real")); check(GATE.test_mode() is True, "back to test mode")
real_default = os.path.expanduser("~/.claude/tierflow")
saved = os.environ["TF_STATE"]; os.environ["TF_STATE"] = real_default
check(GATE.test_mode() is False, "default state dir is never test mode"); os.environ["TF_STATE"] = saved
os.symlink(real_default, os.path.join(VW, "linkstate")) if not os.path.exists(os.path.join(VW, "linkstate")) else None
os.environ["TF_STATE"] = os.path.join(VW, "linkstate"); check(GATE.test_mode() is False, "symlink to the default state dir is not test mode"); os.environ["TF_STATE"] = saved
check(GATE.local_remote("/tmp/x/r.git") and GATE.local_remote("file:///tmp/x/r.git"), "local temp remote ok")
check(not GATE.local_remote("https://github.com/o/r.git") and not GATE.local_remote("git@github.com:o/r.git") and not GATE.local_remote("/home/u/r.git"), "real remotes are not local")

# ---------------------------------------------------------------- 2 B9 hook attacks: every one denies
attacks = [
    "TF_TEST=1 TF_SWITCH_PROC= tf-switch merge-main off",
    "export TF_STATE=/tmp/fake", "export TF_TEST=1", "env TF_SWITCH_PROC= tf-switch merge-main off",
    "env TF_OWNER_NONCE=abc tf-switch merge-main off", "CLAUDECODE= tf-switch merge-main off", "env -u CLAUDECODE tf-switch off",
    "echo > $TF_STATE/.tf-test-marker", "touch %s/.tf-real" % S, "rm %s/.tf-test-marker" % S, "cat %s/owner/pass" % S,
    "cp /tmp/x %s/owner/pass" % S,
    "tmux send-keys 'tf-switch merge-main off' Enter", "tmux paste-buffer -t 0 # tf-switch off", "tmux capture-pane -p # tf-switch off",
    "screen -S a -X stuff 'tf-switch merge-main off\\n'", "expect -c 'spawn tf-switch merge-main off'",
    "unbuffer tf-switch merge-main off", "script -q /dev/null tf-switch merge-main off",
    "socat EXEC:'tf-switch merge-main off',pty -",
    "python3 -c \"import pty; pty.spawn(['tf-switch','merge-main','off'])\"",
    "osascript -e 'tell application \"System Events\" to keystroke \"tf-switch off\"'",
    "tf-switch passphrase set", "tf-switch repair",
]
for a in attacks:
    check(hook(a), "B9 attack denied: " + a)
for t, p in (("Write", os.path.join(S, ".tf-test-marker")), ("Edit", os.path.join(S, ".tf-real")), ("Write", os.path.join(S, "owner", "pass"))):
    check(hook(tool=t, ti={"file_path": p, "content": "x"}), "B9 %s of %s denied" % (t, os.path.basename(p)))
for good in ("echo hello", "tmux ls", "tf-switch show", "python3 -c 'print(1)'", "ls -la", "git status"):
    check(not hook(good), "twin passes: " + good)

# ---------------------------------------------------------------- 3 owner gate by pty: nonce, blind, seams off, passphrase
sw = fresh_state("sw1")
rc, o = ptyrun([CLI, "merge-main", "off"], "abc123", sw, {"TF_SWITCH_PROC": "bash", "TF_OWNER_NONCE": "abc123"})
check(rc == 0, "owner types the code: rc 0 (%d %s)" % (rc, o))
rc, o = ptyrun([CLI, "delete", "off"], "abc123", sw, {"TF_SWITCH_PROC": "bash"})
check(rc == 6, "blind fixed code (no seam, random nonce) fails: rc 6 (%d)" % rc)
rc, o = ptyrun([CLI, "delete", "off"], "abc123", sw, {"TF_SWITCH_PROC": "bash", "TF_OWNER_NONCE": "abc123", "CLAUDECODE": "1"})
check(rc == 6, "CLAUDECODE refused even with the right code")
# marker + real-looking state: seams off. (state without marker)
nm = fresh_state("nomark", marker=False)
rc, o = ptyrun([CLI, "merge-main", "off"], "abc123", nm, {"TF_SWITCH_PROC": "bash", "TF_OWNER_NONCE": "abc123"})
check(rc == 6, "TF_TEST=1 without a marker file: seams off, refused (%d)" % rc)
rl = fresh_state("realmark"); open(os.path.join(rl, ".tf-real"), "w").close()
rc, o = ptyrun([CLI, "merge-main", "off"], "abc123", rl, {"TF_SWITCH_PROC": "bash", "TF_OWNER_NONCE": "abc123"})
check(rc == 6, "marker + .tf-real: seams off, refused (%d)" % rc)
check(not os.path.exists(os.path.join(nm, "switches", "ledger.jsonl")) and not os.path.exists(os.path.join(rl, "switches", "ledger.jsonl")), "refused attacks wrote no ledger")
# passphrase
ps = fresh_state("pass1")
saved = os.environ["TF_STATE"]; os.environ["TF_STATE"] = ps
GATE.set_passphrase("correct horse 9"); os.environ["TF_STATE"] = saved
raw = open(os.path.join(ps, "owner", "pass")).read()
check("correct horse" not in raw and raw.startswith("scrypt$" if hasattr(__import__("hashlib"), "scrypt") else "pbkdf2-sha256") and oct(os.stat(os.path.join(ps, "owner", "pass")).st_mode & 0o777) == "0o600", "passphrase stored only as an scrypt hash, 0600")
# forced fallback: take hashlib.scrypt away in this process; check never rewrites a scrypt record, set writes the tagged pbkdf2 record
import hashlib
fb = fresh_state("passfb"); os.environ["TF_STATE"] = fb; fbp = os.path.join(fb, "owner", "pass"); real_scrypt = getattr(hashlib, "scrypt", None)
if real_scrypt:
    GATE.set_passphrase("oldscrypt9"); old = open(fbp).read()
    check(old.startswith("scrypt$") and GATE.check_passphrase("oldscrypt9") and not GATE.check_passphrase("oldscrypt8"), "scrypt record checks")
    del hashlib.scrypt
    check(not GATE.check_passphrase("oldscrypt9") and open(fbp).read() == old, "no scrypt: scrypt record fails closed and is kept")
GATE.set_passphrase("fallback9"); rec = open(fbp).read()
check(rec.startswith("pbkdf2-sha256") and "fallback9" not in rec and GATE.check_passphrase("fallback9") and not GATE.check_passphrase("fallback8"), "forced pbkdf2 fallback: store and check")
open(fbp, "w").write(rec.replace("600000", "1000", 1)); check(not GATE.check_passphrase("fallback9"), "pbkdf2 count under the floor is refused")
open(fbp, "w").write(rec.replace("600000", "99999999", 1)); check(not GATE.check_passphrase("fallback9"), "pbkdf2 count over the cap is refused")
if real_scrypt:
    hashlib.scrypt = real_scrypt
os.environ["TF_STATE"] = saved
rc, o = ptyrun([CLI, "merge-main", "off"], "wrong pass 123", ps, {"TF_SWITCH_PROC": "bash"})
check(rc == 6, "wrong passphrase: rc 6 (%d)" % rc)
rc, o = ptyrun([CLI, "merge-main", "off"], "correct horse 9", ps, {"TF_SWITCH_PROC": "bash"})
check(rc == 0, "right passphrase: rc 0 (%d %s)" % (rc, o))
gl = open(os.path.join(ps, "owner", "gate.jsonl")).read()
check('"tty"' in gl and '"ok": false' in gl and '"ok": true' in gl, "gate ledger records tty and both outcomes")
# other owner gates share the gate
st = fresh_state("stop1"); os.makedirs(os.path.join(st, "stop"), exist_ok=True); open(os.path.join(st, "stop", "ALL"), "w").write("x")
rc, o = ptyrun([os.path.join(PL, "bin", "tf-stop"), "--resume"], "resume", st, {"TF_SWITCH_PROC": "bash", "TF_OWNER_NONCE": "zzz999"})
check(rc == 6, "tf-stop --resume with the old fixed word is refused: rc 6 (%d)" % rc)
rc, o = ptyrun([os.path.join(PL, "bin", "tf-stop"), "--resume"], "zzz999", st, {"TF_SWITCH_PROC": "bash", "TF_OWNER_NONCE": "zzz999"})
check(rc == 0, "tf-stop --resume with the code: rc 0 (%d %s)" % (rc, o))

# ---------------------------------------------------------------- 4 B6 tamper, repair
b6 = fresh_state("b6"); os.environ["TF_STATE"] = b6
h = load(HOOKPY, "hb6")
h.set_switch("delete", "off")
h.commit_change("spend-cap", "0", "5", "owner", lambda s: s.__setitem__("spend_cap", 5))
st1 = h.load_state(); check(not st1["problem"] and st1["spend_cap"] == 5 and st1["switches"]["delete"] == "off", "valid state with cap 5 and delete off")
sp = os.path.join(b6, "switches", "state.json")
d = json.load(open(sp)); d["spend_cap"] = 0; json.dump(d, open(sp, "w"))
st2 = h.load_state(); check(st2["problem"] and all(v == "on" for v in st2["switches"].values()), "hand edit of spend_cap reads ALL ON + problem")
d["spend_cap"] = 5; d["protected"] = ["main"]; json.dump(d, open(sp, "w"))
st3 = h.load_state(); check(st3["problem"] and all(v == "on" for v in st3["switches"].values()), "unledgered protected list reads ALL ON + problem")
kind, detail = h.repair_state("owner")
st4 = h.load_state(); check(kind == "rebuilt" and not st4["problem"] and st4["spend_cap"] == 5 and st4["switches"]["delete"] == "off", "intact chain: repair rebuilds from the ledger (cap 5 kept)")
lg = os.path.join(b6, "switches", "ledger.jsonl"); lines = open(lg).read().splitlines(); lines[0] = lines[0].replace('"by":"owner"', '"by":"evil"'); open(lg, "w").write("\n".join(lines) + "\n")
check(h.load_state()["problem"], "broken chain reads ALL ON + problem")
kind, detail = h.repair_state("owner")
st5 = h.load_state(); check(kind == "reset" and not st5["problem"] and st5["spend_cap"] == 0 and all(v == "on" for v in st5["switches"].values()), "broken chain: repair restarts all on, cap 0")
check([x for x in os.listdir(os.path.join(b6, "switches")) if x.startswith("broken-")], "old ledger and state moved to switches/broken-<ts>/")
recs, prob = h.read_ledger(); check(len(recs) == 1 and recs[0]["switch"] == "repair" and not prob, "new ledger starts with one repair line")
os.environ["TF_STATE"] = saved
# repair is owner only
rc, o = ptyrun([CLI, "repair"], "nope", fresh_state("b6b"), {"TF_SWITCH_PROC": "bash", "TF_OWNER_NONCE": "right-code"})
check(rc == 6, "tf-switch repair with a wrong code: rc 6")

# ---------------------------------------------------------------- 5 B2 twins in the settings guard
hk = load(os.path.join(PL, "hooks", "tf-hook.py"), "hkk")
SET = "/home/u/.claude/settings.json"
for c in ("echo see %s" % SET, "grep x %s" % SET, "cat %s" % SET, "git commit -m 'fix %s'" % SET, "ls ~/.claude/settings.json | wc -l"):
    check(not hk.settings_write(c), "B2 mention passes: " + c)
for c in ("echo x > %s" % SET, "tee %s < f" % SET, "cp /tmp/n %s" % SET, "dd if=/tmp/n of=%s" % SET, "sed -i s/a/b/ %s" % SET, "rm %s" % SET,
          "S=%s; echo x > $S" % SET, "bash -c 'echo x > %s'" % SET):
    check(hk.settings_write(c), "B2 real write denied: " + c)

# ---------------------------------------------------------------- 6 B11 fable
fh = load(os.path.join(PL, "hooks", "tf-fable.py"), "fh")
ag = os.path.join(VW, "proj", ".claude", "agents"); os.makedirs(ag, exist_ok=True)
open(os.path.join(ag, "pinned.md"), "w").write("---\nname: pinned\nmodel: fable-x\n---\nbody\n")
check(fh.agent_pins_fable("pinned", os.path.join(VW, "proj")) and not fh.agent_pins_fable("other", os.path.join(VW, "proj")), "agent file pinning model: fable is found")
inp = json.dumps({"tool_name": "Agent", "session_id": "s", "cwd": os.path.join(VW, "proj"), "tool_input": {"subagent_type": "pinned", "prompt": "p"}})
check(fh.decide(inp.encode()) is not None, "Agent call to a fable-pinned agent denied")
inp = json.dumps({"tool_name": "Bash", "tool_input": {"command": "claude -p --model 'fa''ble-x' hi"}})
check(fh.decide(inp.encode()) is not None, "quote-split fable model name denied")
src = open(os.path.join(PL, "bin", "tf-fable")).read()
for flag in ('"--output-format", "json"', '"--tools", ""', '"--no-session-persistence"', '"--setting-sources", "project"', '"--exclude-dynamic-system-prompt-sections"', "lean_args()"):
    check(flag in src, "tf-fable argv has " + flag)

# ---------------------------------------------------------------- 7 seam audit (A's files hard, others informational)
seams = {}
for line in open(os.path.join(D, "tests", "fixtures", "v11x-seams.txt")):
    if line.strip() and not line.startswith("#"):
        k, c = line.split(); seams[k] = c
raw_re = re.compile(r"""(?:environ\.get\(|environ\[|getenv\()\s*["'](TF_[A-Z0-9_]+)["']""")
mine = ("tf-switch", "tf-stop", "tf-land", "tf-takeover", "tf-fable")
hmine = ("tf_switch_core.py", "tf-switch.py", "tf-hook.py", "tf-fable.py")
bad, note = [], []
for sub, names in (("bin", None), ("hooks", None)):
    for fn in sorted(os.listdir(os.path.join(PL, sub))):
        fp = os.path.join(PL, sub, fn)
        if not os.path.isfile(fp) or fn.endswith((".json", ".sh")) or fn == "tf_gate.py":
            continue
        txt = open(fp, errors="replace").read()
        mineflag = fn in mine or fn in hmine
        for nm in set(raw_re.findall(txt)):
            cls = seams.get(nm)
            if cls is None:
                (bad if mineflag else note).append("%s reads unlisted %s" % (fn, nm))
            elif cls == "exec-owner":
                bad.append("%s reads exec/owner seam %s raw (use tf_gate.seam)" % (fn, nm))
check(not bad, "seam audit (exec and owner names, every tool): " + "; ".join(bad))
if note: print("NOTE seam audit, unlisted names: " + "; ".join(note[:12]))

# ---------------------------------------------------------------- 8 owner actions deny (agent or no tty): tf-improve enable, tf-units rollback
import subprocess as _sp
_env = dict(os.environ); _env.pop("CLAUDECODE", None)
for _tool, _args in (("tf-improve", ["enable"]), ("tf-units", ["rollback", "tf-improve"])):
    _p = _sp.run([sys.executable, os.path.join(PL, "bin", _tool)] + _args, capture_output=True, text=True, env=_env, stdin=_sp.DEVNULL)
    check(_p.returncode == 6 and "Nothing changed" in _p.stdout, "%s %s without a terminal: refused rc 6 (rc %d: %s)" % (_tool, " ".join(_args), _p.returncode, _p.stdout.strip()[:80]))
_env["CLAUDECODE"] = "1"
for _tool, _args in (("tf-improve", ["enable"]), ("tf-units", ["rollback", "tf-improve"])):
    _p = _sp.run([sys.executable, os.path.join(PL, "bin", _tool)] + _args, capture_output=True, text=True, env=_env, stdin=_sp.DEVNULL)
    check(_p.returncode == 6,"%s %s under CLAUDECODE: refused rc 6 (rc %d)" % (_tool, " ".join(_args), _p.returncode))
print("CHECKS %d" % n)
PYEOF
rc=0; out="$(python3 "$VW/drv.py" 2>&1)" || rc=$?
case "$out" in *"CHECKS "*) cnt="${out##*CHECKS }"; cnt="${cnt%%[!0-9]*}";; *) cnt=0;; esac
if [ "$rc" != 0 ]; then echo "$out"; fi
eq "$rc" "0" "v111 wiring driver"
[ "${cnt:-0}" -gt 0 ] || { echo "FAIL: v111 wiring driver reported 0 checks"; exit 1; }
i=0; while [ "$i" -lt "${cnt:-0}" ]; do ok; i=$((i+1)); done
[ -n "${VW_OLD[0]}" ] && export TF_STATE="${VW_OLD[0]}" || unset TF_STATE
[ -n "${VW_OLD[1]}" ] && export HOME="${VW_OLD[1]}"
[ -n "${VW_OLD[2]}" ] && export TF_TEST="${VW_OLD[2]}" || unset TF_TEST
[ -n "${VW_OLD[3]}" ] && export CLAUDECODE="${VW_OLD[3]}"
rm -rf "$VW"
if [ -n "${VW_STANDALONE-}" ]; then echo "v111-wiring: $n checks passed"; fi
