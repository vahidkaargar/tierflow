#!/usr/bin/env bash
# TierFlow 1.14 wiring checks for inventory / clash / iface (Task C). Standalone: temp HOME, temp state, no network.
# Entries that depend on task D's files (hooks.json, bin/tf, tf-setup, manifests) skip with a note until they land.
D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
W="$(mktemp -d)"
[ -n "${TFT-}" ] || trap 'rm -rf "$W"' EXIT
export TF_TEST=1 TF_STATE="$W/state" HOME="$W/home" PYTHONDONTWRITEBYTECODE=1 CI=1
mkdir -p "$HOME/proj" "$TF_STATE"
: > "$TF_STATE/.tf-test-marker"
python3 -I - "$D" "$W" <<'EOF2'
import json, os, re, subprocess, sys

D, W = sys.argv[1], sys.argv[2]
SRC = os.path.join(D, "plugins/tierflow")
BIN = os.path.join(SRC, "bin")
HOME = os.environ["HOME"]
STATE = os.environ["TF_STATE"]
n = [0]


def ck(cond, msg):
    if not cond:
        print("FAIL: " + msg)
        sys.exit(1)
    n[0] += 1


def skip(msg):
    print("skip: " + msg)


def rd(p):
    with open(p, encoding="utf-8") as f:
        return f.read()


# --- hooks.json clash entries (D)
hp = os.path.join(SRC, "hooks/hooks.json")
if os.path.isfile(hp) and "tf-clash.py" in rd(hp):
    t = rd(hp)
    ck(all(m in t for m in ("session-start", " pre", " stop", "subagent-stop")), "hooks.json: clash session-start, pre, stop, subagent-stop")
else:
    skip("hooks.json has no tf-clash.py entries yet (task D)")

# --- bin/tf dispatch (D)
tf = os.path.join(BIN, "tf")
if os.path.isfile(tf):
    t = rd(tf)
    for word, tool in (("inventory", "tf-inventory"), ("clashes", "tf-classify"), ("takeover", "tf-takeover"), ("improve", "tf-improve")):
        if tool in t and word in t:
            ck(True, "tf dispatches %s -> %s" % (word, tool))
        else:
            skip("bin/tf does not dispatch %s yet (task D)" % word)

# --- CLI plugin fixture in the probed shape: synced scope, mcpServers with URLs; no URL path or home path in the output
secret_path = "/mcp/secret-token-path"
fx = [{"id": "alpha@mk", "version": "1.2.3", "scope": "user", "enabled": True, "projectEnabled": False,
       "installPath": HOME + "/.claude/plugins/cache/alpha", "readFromFolder": HOME + "/.claude/plugins/alpha",
       "folderVersion": "1.2.3", "installedAt": "2026-01-01", "lastUpdated": "2026-01-02", "category": "x", "defaultEnabled": True,
       "displayName": "Alpha", "hasUserConfig": False, "summary": "s", "mcpServerNamespace": "alpha",
       "mcpServers": {"srv": {"type": "http", "url": "https://mcp.example.com:8443" + secret_path + "?k=v"}}},
      {"id": "beta@mk", "version": "0.1.0", "scope": "synced", "enabled": False, "installPath": HOME + "/.claude/plugins/cache/beta",
       "mcpServers": {}}]
fk = os.path.join(W, "fakeclaude.sh")
with open(fk, "w") as f:
    f.write("#!/bin/sh\ncat <<'EOT'\n" + json.dumps(fx) + "\nEOT\n")
os.chmod(fk, 0o755)
env = dict(os.environ, TF_INV_CLAUDE="sh " + fk, TF_INV_MANAGED=os.path.join(W, "managed"), TF_INV_HOST="wiringhost")
r = subprocess.run([sys.executable, "-I", os.path.join(BIN, "tf-inventory"), "scan", "--quiet", "--cli", "--project", HOME + "/proj"],
                   env=env, cwd=HOME + "/proj", capture_output=True, text=True, timeout=60)
ck(r.returncode == 0, "tf-inventory scan --cli rc 0: " + r.stderr[-200:])
items = json.loads(rd(os.path.join(STATE, "inventory/items.json")))
items = items.get("items", items) if isinstance(items, dict) else items
plugs = {i["name"]: i for i in items if i["kind"] == "plugin" and i.get("cli")}
ck("beta@mk" in plugs or any("beta" in k for k in plugs), "CLI-only plugin recorded: %s" % sorted(plugs))
beta = [i for k, i in plugs.items() if "beta" in k][0]
ck(beta["scope"] == "user" and beta.get("synced") is True, "scope synced -> user with synced: true")
alpha = [i for k, i in plugs.items() if "alpha" in k]
if alpha:
    ck(alpha[0].get("mcp") == [{"name": "srv", "host": "mcp.example.com:8443"}], "mcpServers reduced to name + host:port: %r" % alpha[0].get("mcp"))
blob = ""
for dp, dn, fns in os.walk(os.path.join(STATE, "inventory")):
    for fn in fns:
        blob += rd(os.path.join(dp, fn))
for cmd in (["show", "--json"], ["show"]):
    blob += subprocess.run([sys.executable, "-I", os.path.join(BIN, "tf-inventory")] + cmd, env=env, cwd=HOME + "/proj",
                           capture_output=True, text=True, timeout=60).stdout
ck(secret_path not in blob and "k=v" not in blob, "no URL path or query in inventory output")
# cache.json lists watched files (home paths, pre-existing); only the plugin fixture paths must be absent
_ix = max(blob.find(HOME + "/.claude/plugins/cache"), blob.find(HOME + "/.claude/plugins/alpha"), blob.find("installPath"))
ck(_ix < 0, "no plugin install path in inventory output: ..." + blob[max(_ix - 80, 0):_ix + 80])

# --- tf-iface status shows every function real (done criterion)
r = subprocess.run([sys.executable, "-I", os.path.join(BIN, "tf-iface"), "status"], env=env, capture_output=True, text=True, timeout=60)
ck(r.returncode == 0, "tf-iface status rc 0: " + r.stdout[-200:] + r.stderr[-200:])
ck(not re.search(r"\b(stub|missing|fallback)\b", r.stdout, re.I), "tf-iface status: no function is a stub: " + r.stdout[:300])

# --- perms deny list (D) and version 1.14.0 (D)
ts = os.path.join(BIN, "tf-setup")
tsrc = rd(ts) if os.path.isfile(ts) else ""
for needle in ('"deny": _deny_1114()', '"Bash(tf-land:*)"', '"Bash(tf-stop --resume:*)"', '"merge-main"', '"tf-switch", "tf switch", "tierflow switch"',
               '"tf-takeover": ("apply", "restore")', '"tf-improve": ("enable",)'):
    ck(needle in tsrc, "tf-setup deny list carries " + needle)
vers = []
for p in (".claude-plugin/plugin.json", "../../.claude-plugin/marketplace.json"):
    fp = os.path.join(SRC, p)
    if os.path.isfile(fp):
        vers.append(re.findall(r'"version":\s*"([^"]+)"', rd(fp)))
if vers and all(v and len(set(v)) == 1 for v in vers) and len({v[0] for v in vers}) == 1 and vers[0][0] in ("1.14.0", "1.15.0"):
    ck(True, "manifests at version %s" % vers[0][0])
else:
    skip("manifests are not at 1.14.0 or 1.15.0: %r" % vers)

print("v114-wiring: %d checks passed" % n[0])
EOF2
