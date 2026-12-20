# TierFlow 1.12 registry checks. Runs standalone (bash tests/v112-registry.sh) or sourced by tests/v112.sh.
# Fixture plugin, stub tf-shadow, temp state, empty HOME. No network, no claude CLI.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  RG_STANDALONE=1
fi
RG="$(mktemp -d)"
RG_OLD_STATE="${TF_STATE-}"; RG_OLD_HOME="${HOME-}"; RG_OLD_NOW="${TF_NOW-}"
export TF_STATE="$RG/state" HOME="$RG/home" TF_NOW=1800000000 TF_PLUGIN_DIR="$RG/plugin" TF_REPO="$RG/repo"
mkdir -p "$TF_STATE" "$HOME" "$TF_REPO"
export TF_TEST=1; : > "$TF_STATE/.tf-test-marker"  # the TF_SHADOW_BIN seam is gated on both
FX="$D/tests/fixtures/v112/registry"
cp -R "$FX/plugin" "$RG/plugin"
RB="$D/plugins/tierflow/bin/tf-registry"
[ -f "$RB" ] && ok || { echo "FAIL: tf-registry missing"; exit 1; }
R(){ python3 -I "$RB" "$@"; }
REG="$TF_STATE/registry"
sha(){ python3 -I -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"; }
jf(){ python3 -I -c 'import json,sys;d=json.load(open(sys.argv[1]));v=d.get(sys.argv[2],"MISSING");print(v if isinstance(v,str) else json.dumps(v))' "$1" "$2"; }
lines(){ if [ -f "$1" ]; then wc -l < "$1" | tr -d ' '; else echo 0; fi; }
rcof(){ local r=0; "$@" >/dev/null 2>&1 || r=$?; echo "$r"; }

# --- seed: only the plugin's own agents and skills; never the owner's folders
mkdir -p "$HOME/.claude/skills/evil" "$HOME/.agents/skills/evil2"
printf -- '---\nname: evil\ndescription: Owner skill.\n---\nx\n' > "$HOME/.claude/skills/evil/SKILL.md"
printf -- '---\nname: evil2\ndescription: Owner skill.\n---\nx\n' > "$HOME/.agents/skills/evil2/SKILL.md"
out="$(R seed)"; eq "$?" "0" "seed rc"
out="$(R list)"
for nm in reviewer migrator plain changelog-writer publisher; do has "$out" "$nm" "list has $nm"; done
case "$out" in *evil*) echo "FAIL: owner skill seeded"; exit 1;; *) ok;; esac
eq "$(echo "$out" | wc -l | tr -d ' ')" "5" "five seeded entries"
[ ! -e "$HOME/.claude/agents" ] && ok || { echo "FAIL: ~/.claude/agents written"; exit 1; }
M="$REG/reviewer/manifest.json"
for k in name kind version capabilities model_tier eval_score last_used current sha256; do
  [ "$(jf "$M" "$k")" != "MISSING" ] && ok || { echo "FAIL: manifest lacks $k"; exit 1; }
done
eq "$(jf "$M" kind)" "agent" "reviewer kind"
eq "$(jf "$M" version)" "1.0.0" "reviewer version"
eq "$(jf "$M" model_tier)" "main" "sonnet -> main"
eq "$(jf "$REG/migrator/manifest.json" model_tier)" "deep" "opus -> deep"
eq "$(jf "$REG/plain/manifest.json" model_tier)" "cheap" "haiku -> cheap"
eq "$(jf "$REG/changelog-writer/manifest.json" kind)" "skill" "skill kind"
eq "$(jf "$REG/plain/manifest.json" version)" "1.0.0" "default version"
has "$(jf "$REG/plain/manifest.json" capabilities)" "markdown" "derived capabilities"
VC="$REG/reviewer/1.0.0"
[ -f "$VC/PROMPT.md" ] && ok || { echo "FAIL: versioned copy missing"; exit 1; }
eq "$(sha "$VC/PROMPT.md")" "$(jf "$M" sha256)" "manifest sha matches copy"
eq "$(sha "$VC/PROMPT.md")" "$(sha "$TF_PLUGIN_DIR/agents/reviewer.md")" "copy matches source"
CL="$REG/CHANGELOG.jsonl"
eq "$(lines "$CL")" "5" "one changelog line per seeded entry"
python3 -I -c 'import json,sys
rows=[json.loads(l) for l in open(sys.argv[1])]
assert all(r.get("id") and r.get("name") for r in rows), rows
assert len({r["id"] for r in rows})==len(rows), "ids not unique"' "$CL" && ok || { echo "FAIL: changelog rows need id and name"; exit 1; }
R seed >/dev/null; eq "$(lines "$CL")" "5" "seed twice adds no changelog line"

# --- find: exact, small edit, build new
out="$(R find "run a review" --tags code-review,diff-review)"; eq "$?" "0" "find rc"
has "$out" "reviewer" "exact by tags: name"
has "$out" "exact" "exact by tags: verdict"
has "$out" "/reviewer/1.0.0/PROMPT.md" "find prints the path"
out="$(R find "please do a code-review of this change")"
has "$out" "reviewer" "exact by text: name"; has "$out" "exact" "exact by text: verdict"
out="$(R find "formats markdown tables")"; has "$out" "plain" "exact by derived caps"
out="$(R find "audit" --tags code-review,diff-review,security-audit,style-lint)"
has "$out" "reviewer" "close match name"; has "$out" "small edit" "close match verdict"
out="$(R find "train a neural network on images")"
has "$out" "build new" "no match: build new"
case "$out" in *reviewer*|*migrator*) echo "FAIL: build new names an entry"; exit 1;; *) ok;; esac
# five known job types, five answers
n5=0
for q in "code-review:reviewer" "db-migration:migrator" "release-notes:changelog-writer" "publish-branch:publisher" "markdown:plain"; do
  out="$(R find "do $(echo "${q%%:*}" | tr - ' ') now" --tags "${q%%:*}")"
  has "$out" "${q##*:}" "reuse ${q%%:*}"; has "$out" "exact" "reuse verdict ${q%%:*}"
done

# --- use: prints a prompt path, updates last_used, writes no agent config
out="$(R use reviewer)"; eq "$?" "0" "use rc"
[ -f "$out" ] && ok || { echo "FAIL: use did not print an existing path: $out"; exit 1; }
eq "$(jf "$M" last_used)" "1800000000" "use sets last_used"
R use nope >/dev/null 2>&1; eq "$?" "3" "use unknown rc"
[ ! -e "$HOME/.claude/agents" ] && ok || { echo "FAIL: use wrote ~/.claude/agents"; exit 1; }

# --- lazy seed: find on an empty registry still reuses
rm -rf "$REG"
out="$(R find "x" --tags db-migration)"; has "$out" "migrator" "find on empty registry seeds first"

# --- promotion needs a passing tf-shadow record for that exact sha
SHA2="$(sha "$FX/v2/reviewer.md")"
export TF_SHADOW_BIN="$RG/no-such-tf-shadow"
eq "$(rcof R add reviewer 1.1.0 --from "$FX/v2/reviewer.md" --shadow rec1)" "8" "add: tf-shadow missing -> rc 8"
eq "$(rcof R promote reviewer 1.0.0 --shadow rec1)" "8" "promote: tf-shadow missing -> rc 8"
printf '#!/bin/sh\nexit 0\n' > "$RG/shadow-stub"; chmod +x "$RG/shadow-stub"
export TF_SHADOW_BIN="$RG/shadow-stub"
mkdir -p "$REG/scores"
eq "$(rcof R add reviewer 1.1.0 --from "$FX/v2/reviewer.md" --shadow rec1)" "7" "add: no record -> rc 7"
printf '{"ok": false, "sha": "%s", "reason": "score dropped"}\n' "$SHA2" > "$REG/scores/rec1.json"
eq "$(rcof R add reviewer 1.1.0 --from "$FX/v2/reviewer.md" --shadow rec1)" "7" "add: failing record -> rc 7"
printf '{"ok": true, "sha": "%s"}\n' "$(sha "$FX/plugin/agents/reviewer.md")" > "$REG/scores/rec1.json"
eq "$(rcof R add reviewer 1.1.0 --from "$FX/v2/reviewer.md" --shadow rec1)" "7" "add: record for another sha -> rc 7"
eq "$(rcof R add reviewer 1.1.0 --from "$FX/v2/reviewer.md" --shadow ../rec1)" "6" "add: bad record id -> rc 6"
eq "$(rcof R add reviewer 1.1.0 --from "$FX/v2/reviewer.md")" "6" "add: no --shadow -> rc 6"
eq "$(rcof R add reviewer one --from "$FX/v2/reviewer.md" --shadow rec1)" "6" "add: bad semver -> rc 6"
eq "$(jf "$M" version)" "1.0.0" "refused add changes nothing"
before="$(lines "$CL")"
printf '{"ok": true, "sha": "%s", "score": 1.0}\n' "$SHA2" > "$REG/scores/rec1.json"
out="$(R add reviewer 1.1.0 --from "$FX/v2/reviewer.md" --shadow rec1)"; eq "$?" "0" "add with passing record rc"
eq "$(jf "$M" version)" "1.1.0" "add makes the version current"
eq "$(jf "$M" sha256)" "$SHA2" "manifest sha follows"
[ -f "$REG/reviewer/1.0.0/PROMPT.md" ] && [ -f "$REG/reviewer/1.1.0/PROMPT.md" ] && ok || { echo "FAIL: old version dropped"; exit 1; }
eq "$(lines "$CL")" "$((before+1))" "add logs one line"
last="$(tail -1 "$CL")"
has "$last" '"name": "reviewer"' "changelog row has name"; has "$last" '"id"' "changelog row has id"
has "$(R use reviewer)" "/reviewer/1.1.0/" "use follows current"
eq "$(rcof R add reviewer 1.1.0 --from "$FX/plugin/agents/reviewer.md" --shadow rec1)" "6" "same version, other content -> rc 6"

# --- rollback
out="$(R rollback reviewer)"; eq "$?" "0" "rollback rc"
eq "$(jf "$M" version)" "1.0.0" "rollback: old version current"
eq "$(jf "$M" sha256)" "$(sha "$TF_PLUGIN_DIR/agents/reviewer.md")" "rollback: sha restored"
has "$(tail -1 "$CL")" '"op": "rollback"' "rollback logged"
eq "$(rcof R rollback reviewer)" "6" "rollback with no earlier version -> rc 6"
eq "$(rcof R rollback nope)" "3" "rollback unknown -> rc 3"

# --- promote an already stored version
eq "$(rcof R promote reviewer 1.1.0 --shadow rec1)" "0" "promote stored version"
eq "$(jf "$M" version)" "1.1.0" "promote: current moved"
has "$(tail -1 "$CL")" '"op": "promote"' "promote logged"
eq "$(rcof R promote reviewer 9.9.9 --shadow rec1)" "3" "promote unknown version -> rc 3"

# --- tf-undo round trip through the changelog id
cp "$M" "$RG/m.before"
id="$(python3 -I -c 'import json,sys;print(json.loads(open(sys.argv[1]).read().splitlines()[-1])["id"])' "$CL")"
python3 -I "$D/plugins/tierflow/bin/tf-undo" "$id" >/dev/null 2>&1; eq "$?" "0" "tf-undo registry id rc"
eq "$(jf "$M" version)" "1.0.0" "tf-undo rolled back"

# --- project overlay wins and is written with --project
mkdir -p "$TF_REPO/.tierflow"
printf -- '---\nname: localbot\ndescription: Repo bot.\ncapabilities: local-chore\n---\nDo it.\n' > "$RG/localbot.md"
eq "$(rcof R add localbot 1.0.0 --from "$RG/localbot.md" --shadow rec2 --project)" "7" "overlay add needs a record too"
printf '{"ok": true, "sha": "%s"}\n' "$(sha "$RG/localbot.md")" > "$REG/scores/rec2.json"
eq "$(rcof R add localbot 1.0.0 --from "$RG/localbot.md" --shadow rec2 --project --kind agent)" "0" "overlay add"
[ -f "$TF_REPO/.tierflow/registry/localbot/manifest.json" ] && ok || { echo "FAIL: overlay manifest missing"; exit 1; }
[ ! -e "$REG/localbot" ] && ok || { echo "FAIL: overlay entry leaked to global"; exit 1; }
has "$(R find x --tags local-chore)" "localbot" "find sees overlay"
has "$(R list)" "localbot" "list sees overlay"

# --- covers(job_tag) -> {unit, check_cmd} | None
export TF_JOBS_FILE="$FX/jobs.json"
out="$(R covers test-watch)"; eq "$?" "0" "covers rc"
has "$out" '"unit": "tf-watch"' "covers unit"; has "$out" "com.example.watchd" "covers check uses the label"
out="$(R covers bar-job)"; has "$out" "test -x" "covers check without label tests the file"; has "$out" "bin/tf-bar" "covers check names the file"
eq "$(rcof R covers future-job)" "3" "planned job is not covered"
eq "$(rcof R covers no-such-tag)" "3" "unknown tag is not covered"
PYC='import importlib.machinery as m, importlib.util as u, sys
ld = m.SourceFileLoader("tf_registry_t", sys.argv[1]); sp = u.spec_from_loader("tf_registry_t", ld)
mod = u.module_from_spec(sp); ld.exec_module(mod)
c = mod.covers("test-watch"); assert c["unit"] == "tf-watch" and "check_cmd" in c, c
assert mod.covers("future-job") is None and mod.covers("zzz") is None'
python3 -I -c "$PYC" "$RB" && ok || { echo "FAIL: covers() library call"; exit 1; }
unset TF_JOBS_FILE
has "$(TF_PLUGIN_DIR="$D/plugins/tierflow" R covers tuning)" '"unit": "tf-tune"' "covers on the shipped jobs.json"

# --- lint: side-effect skills need disable-model-invocation: true
out="$(R lint)"; eq "$?" "0" "lint fixture plugin clean"
out="$(TF_PLUGIN_DIR="$FX/plugin-bad" R lint 2>&1)"; rc=$?
eq "$rc" "1" "lint flags a push skill without the flag"
has "$out" "pusher" "lint names the skill"
out="$(TF_PLUGIN_DIR="$D/plugins/tierflow" R lint 2>&1)"; eq "$?" "0" "shipped skills pass lint"

# --- usage
eq "$(rcof R)" "6" "no args -> rc 6"
eq "$(rcof R bogus)" "6" "unknown command -> rc 6"
eq "$(rcof R find)" "6" "find needs text"
[ ! -e "$HOME/.claude/agents" ] && ok || { echo "FAIL: ~/.claude/agents written at the end"; exit 1; }

rm -rf "$RG"
if [ -n "$RG_OLD_STATE" ]; then export TF_STATE="$RG_OLD_STATE"; else unset TF_STATE; fi
if [ -n "$RG_OLD_HOME" ]; then export HOME="$RG_OLD_HOME"; fi
if [ -n "$RG_OLD_NOW" ]; then export TF_NOW="$RG_OLD_NOW"; else unset TF_NOW; fi
unset TF_PLUGIN_DIR TF_REPO TF_SHADOW_BIN TF_JOBS_FILE
if [ -n "${RG_STANDALONE-}" ]; then echo "v112-registry: $n checks passed"; fi
