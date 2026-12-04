#!/bin/bash
# The layer merge exists twice: scripts/tenon_machine.py (the menus `tenon setup`
# offers) and the core role (the registries a run uses). Both are run over
# tests/fixtures/merge and compared field by field, so a change to either is
# checked against the other. Differences are listed in EXPECTED_DIFFERENCES.

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
REPO_ROOT="$PWD"
PY="${TENON_PY:-python3}"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

FIXTURE="$REPO_ROOT/tests/fixtures/merge"
mkdir -p "$WORK/home" "$WORK/brew"
touch "$WORK/home/present" "$WORK/brew/present"

# The module as the CLI will run it, with HOME as the engine's home_dir.
merged_module() {
    HOME="$WORK/home" "$PY" scripts/tenon_machine.py merged --manifest "$1" --cache "$FIXTURE/cache" \
        --platform "$(uname -s)" --homebrew-prefix "$WORK/brew"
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

# The module's menus carry what the prompts read: `present` (the capability's own
# adopt_if_present, probed) and each preset's answers.
for present in present-tight present-spaced brew-present; do
    [[ "$(yq -p json -r ".capabilities[] | select(.id == \"$present\") | .present" "$WORK/module.json")" == true ]] \
        || { echo "ERROR: $present should be present" >&2; exit 1; }
done
for absent in absent shared; do
    [[ "$(yq -p json -r ".capabilities[] | select(.id == \"$absent\") | .present" "$WORK/module.json")" == false ]] \
        || { echo "ERROR: $absent should not be present" >&2; exit 1; }
done
[[ "$(yq -p json -r '.presets[] | select(.id == "mid-preset") | .answers.port' "$WORK/module.json")" == 8080 \
    && "$(yq -p json -r '.presets[] | select(.id == "base") | .answers.editor' "$WORK/module.json")" == b ]] \
    || { echo "ERROR: preset answers are wrong" >&2; exit 1; }

if ! "$PY" - "$WORK/module.json" "$WORK/engine.json" "$(uname -s)" "$WORK/home" "$WORK/brew" <<'PY'
import json, re, sys

module_f, engine_f, platform, home, brew = sys.argv[1:]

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

# A requires cycle is an error naming the cycle.
if cycle_out="$(merged_module "$FIXTURE/machine-cycle.yml" 2>&1)"; then
    echo "ERROR: the module accepted a requires cycle" >&2
    exit 1
fi
[[ "$cycle_out" == *"requires cycle: cyc-a -> cyc-b -> cyc-a"* ]] || { echo "ERROR: cycle reported wrongly: $cycle_out" >&2; exit 1; }
echo "  ok  a requires cycle fails the module, naming the cycle"

# A `requires` that is not one id, or a `platforms` that is not a list, is a clear error naming layer, id and field.
mkdir -p "$WORK/shape/cache/listreq" "$WORK/shape/cache/scalarplat"
printf 'capabilities:\n  - {id: multi, requires: [a, b]}\n' > "$WORK/shape/cache/listreq/capabilities.yml"
printf 'capabilities:\n  - {id: bare, platforms: Darwin}\n' > "$WORK/shape/cache/scalarplat/capabilities.yml"
for shape in "listreq|multi|requires" "scalarplat|bare|platforms"; do
    IFS='|' read -r layer id field <<< "$shape"
    printf 'layers:\n  - {name: %s, priority: 10, repo: r}\n' "$layer" > "$WORK/shape/$layer.yml"
    if shape_out="$(HOME="$WORK/home" "$PY" scripts/tenon_machine.py merged --manifest "$WORK/shape/$layer.yml" --cache "$WORK/shape/cache" \
        --platform "$(uname -s)" --homebrew-prefix "$WORK/brew" 2>&1)"; then
        echo "ERROR: the module accepted a malformed $field" >&2
        exit 1
    fi
    [[ "$shape_out" == *"Layer '$layer' capability '$id': $field must be"* && "$shape_out" != *Traceback* ]] \
        || { echo "ERROR: a malformed $field was reported wrongly: $shape_out" >&2; exit 1; }
done
echo "  ok  a malformed requires or platforms fails with the layer, id and field, not a traceback"
lint_out="$("$PY" scripts/tenon_machine.py lint --schema-version 2 --cache "$FIXTURE/cache" --machine "$FIXTURE/machine.yml" 2>&1 || true)"
[[ "$lint_out" != *"requires cycle"* ]] \
    || { echo "ERROR: the winning layers' requires have no cycle, but lint reported one: $lint_out" >&2; exit 1; }
echo "  ok  lint reads the winning layer's requires"

# A manifest without layers is an empty menu; a layer without a priority is a clear error.
merged_module "$FIXTURE/machine-nolayers.yml" > "$WORK/nolayers.json" || { echo "ERROR: the module failed on a manifest without layers" >&2; exit 1; }
[[ "$(yq -p json -r '[.capabilities, .questions, .presets] | map(length) | join(",")' "$WORK/nolayers.json")" == "0,0,0" ]] \
    || { echo "ERROR: a manifest without layers did not give an empty menu" >&2; exit 1; }
if bad_out="$(merged_module "$FIXTURE/machine-nopriority.yml" 2>&1)"; then
    echo "ERROR: the module accepted a layer without a priority" >&2
    exit 1
fi
[[ "$bad_out" == *"priority must be a whole number"* && "$bad_out" != *Traceback* ]] \
    || { echo "ERROR: a missing priority was reported wrongly: $bad_out" >&2; exit 1; }
echo "  ok  a manifest without layers is an empty menu; a layer without a priority is a clear error"
