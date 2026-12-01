#!/bin/bash
# The layer merge exists twice: scripts/tenon_machine.py (the menus bootstrap.sh
# offers) and the core role (the registries a run uses). Both are run over
# tests/fixtures/merge and compared field by field, so a change to either is
# checked against the other. Differences are listed in EXPECTED_DIFFERENCES.

# shellcheck disable=SC2034 # globals consumed by the sourced bootstrap functions
# shellcheck source-path=SCRIPTDIR/..

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
REPO_ROOT="$PWD"
PY="${TENON_PY:-python3}"

export TENON_BOOTSTRAP_LIB=1
# shellcheck source=bootstrap.sh
source "$REPO_ROOT/bootstrap.sh"
set +e

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

FIXTURE="$REPO_ROOT/tests/fixtures/merge"
mkdir -p "$WORK/home" "$WORK/brew"
touch "$WORK/home/present" "$WORK/brew/present"

# The module as the CLI will run it, with HOME as the engine's home_dir.
merged_module() {
    HOME="$WORK/home" "$PY" scripts/tenon_machine.py merged --manifest "$1" --cache "$FIXTURE/cache" \
        --platform "$(uname -s)" --homebrew-prefix "$WORK/brew" --layers-script scripts/tenon-layers
}

engine_merge() {
    ANSIBLE_ROLES_PATH="$REPO_ROOT/roles" ansible-playbook tests/layer-merge.yml \
        -e tenon_machine_file="$1" -e merge_home="$WORK/home" -e merge_brew="$WORK/brew" -e merge_out="$2" \
        >"$WORK/ansible.log" 2>&1 || {
        cat "$WORK/ansible.log" >&2
        echo "ERROR: the engine's merge playbook failed" >&2
        exit 1
    }
}

merged_module "$FIXTURE/machine.yml" > "$WORK/module.json" || { echo "ERROR: the merge module failed" >&2; exit 1; }
engine_merge "$FIXTURE/machine.yml" "$WORK/engine.json"

# What bootstrap.sh itself ends up reading must be exactly the module's output, and its
# accessors must read the real thing (not stubs).
(
    HOME="$WORK/home" HOMEBREW_PREFIX="$WORK/brew" MACHINE_FILE="$FIXTURE/machine.yml" LAYER_CACHE="$FIXTURE/cache"
    load_merged >/dev/null 2>&1 && cp "$MERGED_FILE" "$WORK/bootstrap.json" || exit 1
    rows="$(merged_rows capabilities '.id, .desc, .requires')"
    [[ "$(head -n 1 <<<"$rows")" == "shared${FS_U}from high${FS_U}" ]] || { echo "ERROR: first capability row: $rows" >&2; exit 1; }
    grep -qxF "gamma${FS_U}high gamma${FS_U}beta" <<<"$rows" || { echo "ERROR: a row lost an empty or filled field: $rows" >&2; exit 1; }
    grep -qxF "quoted${FS_U}say \"hi\"${FS_U}" <<<"$rows" || { echo "ERROR: a double quote did not survive the rows: $rows" >&2; exit 1; }
    grep -qxF "tab${FS_U}back\\slash${FS_U}" <<<"$rows" || { echo "ERROR: a backslash did not survive the rows: $rows" >&2; exit 1; }
    [[ "$(merged_rows questions '.id, .default, (.options | join(","))' | head -n 2 | tail -n 1)" == "editor${FS_U}b${FS_U}a,b" ]] \
        || { echo "ERROR: question rows are wrong" >&2; exit 1; }
    for present in present-tight present-spaced brew-present; do
        cap_is_present "$present" || { echo "ERROR: $present should be present" >&2; exit 1; }
    done
    for absent in absent shared no-such-capability; do
        ! cap_is_present "$absent" || { echo "ERROR: $absent should not be present" >&2; exit 1; }
    done
    [[ "$(PRESET_ID=mid-preset preset_answer port)" == 8080 && "$(PRESET_ID=base preset_answer editor)" == b \
        && -z "$(PRESET_ID=base preset_answer port)" ]] || { echo "ERROR: preset_answer is wrong" >&2; exit 1; }
    cleanup_merge_files
) || { echo "ERROR: bootstrap.sh load_merged or its accessors failed" >&2; exit 1; }

# Under `curl | bash` there is no checkout: the module and tenon-layers are downloaded, then removed.
mkdir "$WORK/dl-tmp"
(
    HOME="$WORK/home" HOMEBREW_PREFIX="$WORK/brew" MACHINE_FILE="$FIXTURE/machine.yml" LAYER_CACHE="$FIXTURE/cache"
    SCRIPT_DIR="" RAW_BASE="file://$REPO_ROOT" TMPDIR="$WORK/dl-tmp"
    load_merged >/dev/null 2>&1 && cp "$MERGED_FILE" "$WORK/download.json"
    cleanup_merge_files
) || { echo "ERROR: load_merged failed from a download" >&2; exit 1; }
cmp -s "$WORK/download.json" "$WORK/bootstrap.json" || { echo "ERROR: a downloaded module merged differently" >&2; exit 1; }
[[ -z "$(find "$WORK/dl-tmp" -type f)" ]] || { echo "ERROR: load_merged left downloads behind" >&2; exit 1; }

if ! "$PY" - "$WORK/module.json" "$WORK/bootstrap.json" "$WORK/engine.json" "$(uname -s)" "$WORK/home" "$WORK/brew" <<'PY'
import json, re, sys

module_f, bootstrap_f, engine_f, platform, home, brew = sys.argv[1:]

def text(v):
    return str(v).lower() if isinstance(v, bool) else str(v)

# The engine's dump is templated ({{ home_dir }} already expanded); the module keeps
# the raw string and expands it for `present`. Compare after expanding the module side.
def expand(path):
    path = re.sub(r"\{\{\s*home_dir\s*\}\}", home, path)
    return re.sub(r"\{\{\s*homebrew_prefix\s*\}\}", brew, path)

# Ids one side keeps and the other does not, or values it rewrites, each with its reason.
EXPECTED_DIFFERENCES = {
    "capabilities": {
        "nowhere": "the menu drops capabilities the platform cannot offer; the engine registry keeps them",
    },
    "questions": {
        "pick": "the menu hides options implying an unofferable capability and moves the default off them; the engine keeps the raw entry",
    },
}

module = json.load(open(module_f, encoding="utf-8"))
engine = json.load(open(engine_f, encoding="utf-8"))
failures = []

if json.load(open(bootstrap_f, encoding="utf-8")) != module:
    failures.append("bootstrap.sh read something other than the module's output")

mod_caps = {c["id"]: {"desc": c["desc"], "requires": c["requires"], "adopt_if_present": expand(c["adopt_if_present"])}
            for c in module["capabilities"]}
mod_qs = {q["id"]: {"type": q["type"], "desc": q["desc"], "default": q["default"],
                    "options": q["options"], "validate": q["validate"]} for q in module["questions"]}
eng_caps = {i: {"desc": text(c.get("desc", "")), "requires": c.get("requires") or "",
                "adopt_if_present": c.get("adopt_if_present") or ""} for i, c in engine["capabilities"].items()}
eng_qs = {i: {"type": q["type"], "desc": text(q.get("desc", i)), "default": text(q.get("default", "")),
              "options": [o["value"] for o in q.get("options", [])],
              "validate": q.get("validate", "")} for i, q in engine["questions"].items()}

def compare(kind, ours, theirs):
    allowed = EXPECTED_DIFFERENCES.get(kind, {})
    for i in sorted(set(ours) | set(theirs)):
        if ours.get(i) != theirs.get(i) and i not in allowed:
            failures.append(f"{kind} '{i}': module={ours.get(i)} engine={theirs.get(i)}")
        if ours.get(i) == theirs.get(i) and i in allowed:
            failures.append(f"{kind} '{i}' is listed as an expected difference but now agrees: {allowed[i]}")

compare("capabilities", mod_caps, eng_caps)
compare("questions", mod_qs, eng_qs)

# The expected differences themselves, pinned so they cannot drift unnoticed.
if "nowhere" in mod_caps or "nowhere" not in eng_caps:
    failures.append("'nowhere' should be dropped by the module only")
if mod_qs["pick"]["default"] != "y" or mod_qs["pick"]["options"] != ["y"] \
        or eng_qs["pick"]["default"] != "x" or eng_qs["pick"]["options"] != ["x", "y"]:
    failures.append(f"'pick': {mod_qs['pick']} vs {eng_qs['pick']}")

# Menu order: highest layer first, first declaration of an id, then a capability after its
# requirement (gamma and beta). Pinned from the bash merge this module replaced.
want_order = {
    "capabilities": "shared present-tight mid-only alpha beta gamma uni quoted tab present-spaced absent orphan brew-present",
    "questions": "pick editor name quoted nodesc",
    "presets": "base mid-preset plain",
}
for kind, want in want_order.items():
    got = " ".join(i["id"] for i in module[kind])
    if got != want:
        failures.append(f"{kind} order: want [{want}], got [{got}]")

# Winner per id is the highest-priority layer, wholesale (fields of the losers do not leak).
want_caps = {
    "shared": {"desc": "from high", "requires": "", "adopt_if_present": ""},
    "alpha": {"desc": "low alpha", "requires": "", "adopt_if_present": ""},
    "mid-only": {"desc": "mid only", "requires": "", "adopt_if_present": ""},
    "gamma": {"desc": "high gamma", "requires": "beta", "adopt_if_present": ""},
    "uni": {"desc": "Ünï: it's # not a comment, a=b", "requires": "", "adopt_if_present": ""},
    "quoted": {"desc": 'say "hi"', "requires": "", "adopt_if_present": ""},
    "tab": {"desc": "back\\slash", "requires": "", "adopt_if_present": ""},
}
for i, want in want_caps.items():
    if mod_caps.get(i) != want:
        failures.append(f"capability '{i}': want {want}, got {mod_caps.get(i)}")
if mod_qs["editor"]["desc"] != "Editor (mid)" or mod_qs["editor"]["default"] != "b":
    failures.append(f"question 'editor' is not mid's: {mod_qs['editor']}")
if mod_qs["nodesc"]["desc"] != "nodesc" or mod_qs["nodesc"]["default"] != "":
    failures.append(f"question 'nodesc' lost its defaults: {mod_qs['nodesc']}")
if mod_qs["name"]["desc"] != "Ünï: name" or mod_qs["name"]["default"] != "Ünï: x":
    failures.append(f"question 'name' mangled unicode or colons: {mod_qs['name']}")
if mod_qs["quoted"]["desc"] != 'say "hi"':
    failures.append(f"question 'quoted' mangled a double quote: {mod_qs['quoted']}")

# Presence of adopt_if_present paths, home_dir expanded with any spacing.
want_present = {"present-spaced", "present-tight", "brew-present"}
got_present = {c["id"] for c in module["capabilities"] if c["present"]}
if got_present != want_present:
    failures.append(f"module presence: want {sorted(want_present)}, got {sorted(got_present)}")
# The engine also folds in `implies` from the default answer (pick=x implies nowhere).
if set(engine["active"]) != want_present | {"nowhere"}:
    failures.append(f"engine presence: want {sorted(want_present)} + nowhere, got {sorted(engine['active'])}")

# Presets are the module's only (the engine has no concept of them), trimmed of what the platform cannot offer.
want_presets = {
    "base": {"desc": "Base (high)", "capabilities": ["gamma"], "answers": {"editor": "b"}},
    "plain": {"desc": "plain", "capabilities": ["beta"], "answers": {}},
    "mid-preset": {"desc": "Mid preset", "capabilities": [], "answers": {"port": "8080", "flag": "true"}},
}
got_presets = {p["id"]: {k: p[k] for k in ("desc", "capabilities", "answers")} for p in module["presets"]}
if got_presets != want_presets:
    failures.append(f"presets: want {want_presets}, got {got_presets}")
if module["presets_dropped"] != ["nowhere"]:
    failures.append(f"presets_dropped: {module['presets_dropped']}")
if {c["id"]: c["layer"] for c in module["capabilities"]}["shared"] != "high":
    failures.append("the winning layer is not named")

# Layer vars are the engine's only (the module reads none): lists append, scalars and maps
# take the highest priority, null drops the key, vars/<platform>.yml applies last.
v = engine["vars"]
want_vars = {
    "mrg_list": ["low", "high", "both"],
    "mrg_scalar": "high",
    "mrg_nullkey": "kept",
    "mrg_nested": {"a": "low", "b": "high", "c": "high"},
    "mrg_platform": f"high-{platform}",
}
for k, want in want_vars.items():
    if v.get(k) != want:
        failures.append(f"vars '{k}': want {want}, got {v.get(k)}")

if failures:
    for f in failures:
        print("  FAIL", f, file=sys.stderr)
    sys.exit(1)
print(f"  ok  {len(mod_caps)} capabilities and {len(mod_qs)} questions agree field by field; "
      f"{sum(map(len, EXPECTED_DIFFERENCES.values()))} expected differences pinned")
PY
then
    exit 1
fi

# Zero-byte capabilities.yml, questions.yml and presets.yml mean "nothing declared" in both.
merged_module "$FIXTURE/machine-empty.yml" > "$WORK/empty-module.json" || { echo "ERROR: the module failed on empty files" >&2; exit 1; }
engine_merge "$FIXTURE/machine-empty.yml" "$WORK/empty-engine.json"
"$PY" - "$WORK/empty-module.json" "$WORK/empty-engine.json" <<'PY' || exit 1
import json, sys
module, engine = (json.load(open(f)) for f in sys.argv[1:])
assert [module[k] for k in ("capabilities", "questions", "presets")] == [[], [], []], module
assert engine["capabilities"] == {} and engine["questions"] == {}, engine
PY
echo "  ok  empty capabilities.yml, questions.yml and presets.yml are empty in both merges"

# A requires cycle is an error naming the cycle, in the module and so in bootstrap.
if cycle_out="$(merged_module "$FIXTURE/machine-cycle.yml" 2>&1)"; then
    echo "ERROR: the module accepted a requires cycle" >&2
    exit 1
fi
[[ "$cycle_out" == *"requires cycle: cyc-a -> cyc-b -> cyc-a"* ]] || { echo "ERROR: cycle reported wrongly: $cycle_out" >&2; exit 1; }
if cycle_out="$(HOME="$WORK/home" MACHINE_FILE="$FIXTURE/machine-cycle.yml" LAYER_CACHE="$FIXTURE/cache" load_merged 2>&1)"; then
    echo "ERROR: bootstrap.sh load_merged accepted a requires cycle" >&2
    exit 1
fi
[[ "$cycle_out" == *"requires cycle: cyc-a -> cyc-b -> cyc-a"* && "$cycle_out" == *"Cannot merge the layers"* ]] \
    || { echo "ERROR: bootstrap did not surface the cycle: $cycle_out" >&2; exit 1; }
echo "  ok  a requires cycle fails the module and bootstrap, naming the cycle"
"$PY" scripts/tenon_machine.py cycles "$FIXTURE/cache/low" "$FIXTURE/cache/mid" "$FIXTURE/cache/high" \
    || { echo "ERROR: the winning layers' requires have no cycle, but cycles reported one" >&2; exit 1; }
echo "  ok  cycles reads the winning layer's requires"

# A manifest without layers is an empty menu; a layer without a priority is a clear error.
merged_module "$FIXTURE/machine-nolayers.yml" > "$WORK/nolayers.json" || { echo "ERROR: the module failed on a manifest without layers" >&2; exit 1; }
[[ "$(yq -p json -r '[.capabilities, .questions, .presets] | map(length) | join(",")' "$WORK/nolayers.json")" == "0,0,0" ]] \
    || { echo "ERROR: a manifest without layers did not give an empty menu" >&2; exit 1; }
if bad_out="$(merged_module "$FIXTURE/machine-nopriority.yml" 2>&1)"; then
    echo "ERROR: the module accepted a layer without a priority" >&2
    exit 1
fi
[[ "$bad_out" == *"needs a name and a numeric priority"* && "$bad_out" != *Traceback* ]] \
    || { echo "ERROR: a missing priority was reported wrongly: $bad_out" >&2; exit 1; }
echo "  ok  a manifest without layers is an empty menu; a layer without a priority is a clear error"
