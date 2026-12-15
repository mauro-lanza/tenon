#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."

shopt -s extglob

# Nothing may wait on a terminal: a prompt would hang a CI run until its job limit.
export GIT_TERMINAL_PROMPT=0 HOMEBREW_NO_AUTO_UPDATE=1
export GIT_SSH_COMMAND="ssh -o BatchMode=yes"
SECTION_TIMEOUT="${TENON_CHECK_SECTION_TIMEOUT:-600}"

# Section names, in run order. Each is a function of the same name with `-`
# turned into `_`, defined below.
SECTIONS=(shellcheck bootstrap watchdog templates syntax contract merge-pin merge-v3 machine machine-cli cli-first-run setup run-state runstate
          manifest progress roles runner negative layers agreement ansible-lint)

verbose="${TENON_CHECK_VERBOSE:-0}"
selected=()
for arg in "$@"; do
    case "$arg" in
        --list) printf '%s\n' "${SECTIONS[@]}"; exit 0 ;;
        -v) verbose=1 ;;
        -*) echo "ERROR: unknown option '$arg' (options: -v, --list)" >&2; exit 2 ;;
        *)
            if [[ " ${SECTIONS[*]} " != *" $arg "* ]]; then
                echo "ERROR: unknown section '$arg'" >&2
                echo "       valid sections: ${SECTIONS[*]}" >&2
                exit 2
            fi
            selected+=("$arg")
            ;;
    esac
done
if (( ${#selected[@]} == 0 )); then
    selected=("${SECTIONS[@]}")
fi

LOG="$(mktemp "${TMPDIR:-/tmp}/tenon-check.XXXXXX")"
echo "log: $LOG"

# All scratch lives here so one EXIT trap in the main shell cleans up after a
# failed section. The log stays outside: its path is for reading afterwards.
TENON_TMP="$(mktemp -d)"
preamble_log=""
trap 'rc=$?; if (( rc != 0 )) && [[ -n "$preamble_log" ]]; then tail -n 40 "$preamble_log" >&2; echo "log: $LOG" >&2; fi; rm -rf -- "$TENON_TMP"' EXIT

# Section runs in a subshell; TENON_CHECK_TRACE=1 traces it with timestamps.
exec_section() {
    set -e
    if [[ "${TENON_CHECK_TRACE:-0}" == 1 ]]; then
        PS4='+ $(date +%T) ${BASH_SOURCE##*/}:${LINENO}: '
        set -x
    fi
    "section_${1//-/_}"
}

# Plain command, not under if/||: those disable set -e inside the section.
# Each section runs as its own process group (job control) so the watchdog can kill the
# section and everything it started; macOS has no `timeout`.
run_section() {
    local name="$1" sec_log rc pid watchdog
    sec_log="$(mktemp "$TENON_TMP/section.XXXXXX")"
    set +e
    set -m
    if [[ "$verbose" == 1 ]]; then
        { ( exec_section "$name" ) 2>&1 | tee "$sec_log"; exit "${PIPESTATUS[0]}"; } &
    else
        ( exec_section "$name" ) >"$sec_log" 2>&1 &
    fi
    pid=$!
    ( sleep "$SECTION_TIMEOUT"; touch "$sec_log.timeout"; kill -TERM -- "-$pid" 2>/dev/null; sleep 2; kill -KILL -- "-$pid" 2>/dev/null ) >/dev/null 2>&1 &
    watchdog=$!
    wait "$pid"
    rc=$?
    kill -- "-$watchdog" 2>/dev/null
    wait "$watchdog" 2>/dev/null
    set +m
    set -e
    cat "$sec_log" >> "$LOG"
    if [[ -e "$sec_log.timeout" ]]; then
        echo "==> $name ... TIMEOUT after ${SECTION_TIMEOUT}s"
        tail -n 30 "$sec_log"
        echo "log: $LOG"
        exit 1
    fi
    if (( rc != 0 )); then
        echo "==> $name ... FAILED"
        if [[ "$verbose" != 1 ]]; then
            tail -n 40 "$sec_log"
        fi
        echo "log: $LOG"
        rm -f "$sec_log"
        exit 1
    fi
    rm -f "$sec_log"
    echo "==> $name ... ok"
}

# cs_run MODE PARTIAL ID [VAR=VAL...] playbook [args]: quiet ansible-playbook with
# the run env scoped to this one call.
cs_run() {
    local mode="$1" partial="$2" id="$3" envs=()
    shift 3
    while [[ "${1:-}" == [A-Z]*=* ]]; do envs+=("$1"); shift; done
    env TENON_RUN_MODE="$mode" TENON_RUN_PARTIAL="$partial" TENON_RUN_ID="$id" \
        ${envs[@]+"${envs[@]}"} ansible-playbook "$@" >/dev/null
}

# run_quiet ERROR_MSG cmd...: output kept in RQ_OUT, re-printed (with ERROR_MSG
# when non-empty) on failure. An `assert` failure prints on STDOUT, so
# `>/dev/null` would leave a failing gate showing nothing.
run_quiet() {
    local msg="$1"
    shift
    RQ_OUT="$("$@" 2>&1)" || {
        printf '%s\n' "$RQ_OUT" >&2
        [[ -z "$msg" ]] || echo "ERROR: $msg" >&2
        return 1
    }
}

# cs_py DIR_OR_FILE [args]: the python snippet on stdin, run after a shared
# prelude (d = argv[1] absolute, load/jsonl readers, mode0600). Heredocs stay quoted.
TENON_PY_PRELUDE='
import json, os, stat, sys
d = os.path.abspath(sys.argv[1])
def load(name):
    return json.load(open(os.path.join(d, name)))
def jsonl(name):
    return [json.loads(l) for l in open(os.path.join(d, name)).read().splitlines() if l.strip()]
def mode0600(path):
    mode = stat.S_IMODE(os.stat(path).st_mode)
    assert mode == 0o600, oct(mode)
'
cs_py() {
    local body
    body="$(cat)"
    "$TENON_PY" -c "$TENON_PY_PRELUDE$body" "$@"
}

# Test the pinned runtime, not whatever `ansible` is on PATH: another core hides production breakage.
# Runs in the current shell, since it exports PATH and the mitogen strategy.
preamble() {
RUNTIME_BIN="$HOME/.local/share/tenon/runtime/bin"
if [[ ! -x "$RUNTIME_BIN/ansible-playbook" ]]; then
    echo "ERROR: the pinned engine runtime is missing." >&2
    echo "       expected: $RUNTIME_BIN/ansible-playbook" >&2
    echo "       Install it:  tenon apply --tags runtime" >&2
    echo "       (or re-run bootstrap.sh, which installs it in Phase 0)" >&2
    exit 1
fi
ORIGINAL_PATH="$PATH"
PATH="$RUNTIME_BIN:$PATH"
export PATH

pinned_core="$(yq -r '.ansible_core' runtime.yml)"
running_core="$(ansible --version | sed -n '1s/.*core \([0-9.]*\).*/\1/p')"
if [[ "$pinned_core" != "$running_core" ]]; then
    echo "ERROR: runtime.yml pins ansible-core $pinned_core, but the runtime has $running_core" >&2
    echo "       Reconcile it:  tenon apply --tags runtime" >&2
    exit 1
fi
# The gate runs with mitogen too, for the same reason it runs the pinned core:
# production uses it, so a suite that does not is testing something else.
# TENON_NO_MITOGEN=1 runs the gate the slow way, which is how you tell a mitogen
# problem apart from a real one.
pinned_python="$(yq -r '.python' runtime.yml)"
pinned_mitogen="$(yq -r '.mitogen' runtime.yml)"
MITOGEN_STRATEGY_DIR="$HOME/.local/share/tenon/runtime/tools/ansible-core/lib/python${pinned_python}/site-packages/ansible_mitogen/plugins/strategy"
echo "==> Pinned runtime"
if [[ "${TENON_NO_MITOGEN:-0}" != "1" && -d "$MITOGEN_STRATEGY_DIR" ]]; then
    export ANSIBLE_STRATEGY_PLUGINS="$MITOGEN_STRATEGY_DIR"
    export ANSIBLE_STRATEGY=mitogen_linear
    echo "  ok  ansible-core $running_core (python $pinned_python), mitogen $pinned_mitogen"
elif [[ "${TENON_NO_MITOGEN:-0}" == "1" ]]; then
    echo "  ok  ansible-core $running_core (python $pinned_python), mitogen DISABLED"
else
    echo "ERROR: mitogen $pinned_mitogen is pinned but its strategy plugin is missing." >&2
    echo "       expected: $MITOGEN_STRATEGY_DIR" >&2
    echo "       Reconcile it:  tenon apply --tags runtime" >&2
    exit 1
fi
# Ansible's own interpreter: the only one guaranteed to have Jinja2 installed.
TENON_PY="$(head -1 "$(command -v ansible)" | sed 's/^#!//')"
[[ -x "$TENON_PY" ]] || TENON_PY=python3
}

preamble_log="$(mktemp "$TENON_TMP/preamble.XXXXXX")"
if [[ "$verbose" == 1 ]]; then
    preamble
else
    preamble >"$preamble_log" 2>&1
fi
cat "$preamble_log" >> "$LOG"
rm -f "$preamble_log"
preamble_log=""
echo "==> runtime ... ok"

# Every bash file here is linted by shellcheck (a parse error fails it too), and a
# FAILURE when absent for the same reason ansible-lint is: a fresh machine is
# where the tool is missing and where "passed" has to mean it. Findings are
# waived inline, at the line, with a reason — never globally.
section_shellcheck() {
echo "==> shellcheck"
if ! command -v shellcheck >/dev/null 2>&1; then
    echo "ERROR: shellcheck is not installed, so this gate cannot run." >&2
    echo "       Install it:  brew install shellcheck" >&2
    echo "       (it is also the 'shellcheck' capability in the public layer)" >&2
    exit 1
fi
shellcheck -S style -x bootstrap.sh scripts/!(tenon-orphans|tenon_machine.py|tenon_runstate.py) tests/*.sh
# Findings differ between versions (0.11 flags SC2016 in a multi-line `bash -c '...'` that 0.12 accepts), and
# CI installs whatever Homebrew bottles that day, so the version is part of the result.
echo "  ok  no findings ($(shellcheck --version | sed -n 's/^version: //p'))"
}

# `bash -n` proves bootstrap.sh parses, not that its hand-offs (layers stage, setup,
# apply) run in order, nor that restore works. These drive them with stubs.
section_bootstrap() {
echo "==> Bootstrap hand-offs and restore"
TENON_PY="$TENON_PY" ./tests/bootstrap-prompts.sh
}

# The prompts moved into the CLI: `tenon setup` is driven with scripted answers, and
# that file is the one place the precedence, validation and headless modes are tested.
section_setup() {
echo "==> tenon setup: prompts, precedence, headless"
"$TENON_PY" tests/setup.py
}

# Templated shell only becomes shell after rendering, so a broken runner would
# first surface inside a LaunchAgent at 09:00. De-template and check the skeleton.
section_templates() {
echo "==> Templated script syntax"
check_template_syntax() {
    local src="$1" tmp
    tmp="$(mktemp "$TENON_TMP/template.XXXXXX")"
    sed -e 's/{{[^}]*}}/PLACEHOLDER/g' -e '/{%.*%}/d' "$src" > "$tmp"
    if ! bash -n "$tmp"; then
        echo "ERROR: $src does not parse as bash after de-templating" >&2
        return 1
    fi
    if ! shellcheck -S style -s bash "$tmp"; then
        echo "ERROR: $src has shellcheck findings after de-templating" >&2
        return 1
    fi
    echo "  ok  $src"
}
check_template_syntax roles/macos/templates/macos-capture.sh.j2

# The runner is rendered for real, once per platform profile: each platform's
# output is a different script, and only the rendered one is what ships.
echo "==> Runner rendered per platform"
for profile in roles/core/vars/platform/*.yml; do
    platform="$(basename "$profile" .yml)"
    rendered="$TENON_TMP/tenon.$platform"
    "$TENON_PY" tests/render-runner.py "$platform" "$TENON_TMP" "$rendered"
    bash -n "$rendered" || { echo "ERROR: the $platform runner does not parse" >&2; return 1; }
    shellcheck -S style -s bash "$rendered" || { echo "ERROR: the $platform runner has shellcheck findings" >&2; return 1; }
    echo "  ok  $platform"
done

# Every profile must define the same keys: a key missing from one is a
# StrictUndefined failure on that platform only, on its first apply.
echo "==> Platform profile keys agree"
"$TENON_PY" - roles/core/vars/platform/*.yml <<'PY'
import sys, yaml
def keys(d, p=""):
    out = set()
    for k, v in d.items():
        out.add(p + k)
        # package_managers is a per-platform list of candidates, not a schema.
        if isinstance(v, dict) and k != "package_managers":
            out |= keys(v, p + k + ".")
    return out
sets = {f: keys(yaml.safe_load(open(f))["tenon_platform"]) for f in sys.argv[1:]}
ref = set.union(*sets.values())
rc = 0
for f, s in sets.items():
    if s != ref:
        print(f"  ERROR: {f} lacks {sorted(ref - s)}", file=sys.stderr)
        rc = 1
sys.exit(rc)
PY
echo "  ok  every profile defines the same keys"

# The sed above cannot see a template Jinja itself refuses to parse — and the
# syntaxes collide: `${#arr[@]}` contains Jinja's comment-open `{#`. Parse each
# template with the same Jinja2 Ansible uses.
echo "==> Template parses as Jinja"
"$TENON_PY" - <<'PY'
import sys, pathlib
from jinja2 import Environment
env = Environment()
rc = 0
for p in sorted(pathlib.Path("roles").glob("*/templates/*.j2")):
    try:
        env.parse(p.read_text())
        print(f"  ok  {p}")
    except Exception as e:
        print(f"  ERROR: {p}: {e}", file=sys.stderr)
        rc = 1
sys.exit(rc)
PY

# The callback plugin is the only Python here, and it runs inside every single
# ansible-pull — including the unattended ones. A syntax error in it would first
# surface at 09:00 inside a LaunchAgent. Compiled with ANSIBLE's interpreter,
# which is the one that will actually import it.
echo "==> Callback plugin"
"$TENON_PY" -m py_compile callback_plugins/tenon_state.py
"$TENON_PY" -c 'import ast; ast.parse(open("scripts/tenon-orphans").read()); ast.parse(open("scripts/tenon_machine.py").read()); ast.parse(open("scripts/tenon_runstate.py").read())'
"$TENON_PY" - <<'PY'
import sys
sys.path.insert(0, "callback_plugins")
import tenon_state as m

cb = m.CallbackModule
assert cb.CALLBACK_TYPE == "aggregate", "must not replace the stdout callback"
assert cb.CALLBACK_NAME == "tenon_state", "name must match the filename"
assert cb.CALLBACK_NEEDS_ENABLED is True, "must be opt-in via callbacks_enabled"
assert isinstance(m.STATE_SCHEMA_VERSION, int)
print("  ok  aggregate, opt-in, schema_version =", m.STATE_SCHEMA_VERSION)
PY
}

section_syntax() {
echo "==> Ansible syntax"
ansible-playbook --syntax-check local.yml
ansible-playbook --syntax-check tests/failure.yml

echo "==> Inventory"
ansible-inventory --list >/dev/null

echo "==> Tags"
ansible-playbook --list-tags local.yml >/dev/null

echo "==> Default task graph"
ansible-playbook --list-tasks local.yml >/dev/null

echo "==> Repository task graph"
ansible-playbook --list-tasks --tags repositories local.yml >/dev/null

echo "==> Upgrade task graph"
ansible-playbook --list-tasks --tags upgrade local.yml >/dev/null
}

# The merge outputs of a three-layer fixture, compared byte for byte with tests/fixtures/merge-pin/expected.json.
# GOLDEN_UPDATE=1 rewrites the expected file; review the diff.
section_merge_pin() {
echo "==> Layer merge pinned"
mp_root="$(mktemp -d "$TENON_TMP/merge-pin.XXXXXX")"
ANSIBLE_ROLES_PATH="$PWD/roles" run_quiet "merge-pin playbook failed" \
    ansible-playbook tests/merge-pin.yml -e pin_home_root="$mp_root" -e pin_out="$mp_root/got.json"
if [[ -n "${GOLDEN_UPDATE:-}" ]]; then
    cp "$mp_root/got.json" tests/fixtures/merge-pin/expected.json
    echo "  ok  expected.json rewritten"
    return 0
fi
if ! mp_diff="$(diff -u tests/fixtures/merge-pin/expected.json "$mp_root/got.json")"; then
    printf '%s\n' "$mp_diff" >&2
    echo "ERROR: the layer merge output changed (GOLDEN_UPDATE=1 to accept)" >&2
    return 1
fi
echo "  ok  merge output matches tests/fixtures/merge-pin/expected.json"

lb_dir="$(mktemp -d "$TENON_TMP/lock-bypass.XXXXXX")"
ANSIBLE_ROLES_PATH="$PWD/roles" TENON_RUN_MODE=check TENON_RUN_PARTIAL=0 TENON_RUN_ID=lock-bypass-1 \
    TENON_STATE_FILE="$lb_dir/last-run.json" TENON_HISTORY_FILE="$lb_dir/history.jsonl" \
    ansible-playbook tests/lock-bypass.yml --check -e lock_home="$lb_dir/home" > "$lb_dir/play.txt" 2>&1 || {
    cat "$lb_dir/play.txt" >&2
    echo "ERROR: the --check play over a lock bypass failed" >&2
    return 1
}
"$TENON_PY" scripts/tenon_runstate.py status --last-run "$lb_dir/last-run.json" --manifest "$lb_dir/none" --progress "$lb_dir/none" --lock "$lb_dir/none" \
    --last-success "$lb_dir/none" --upgrade-success "$lb_dir/none" --stale-after-days 3 > "$lb_dir/status.txt"
cs_py "$lb_dir" <<'PYEOF'
play = open(os.path.join(d, "play.txt")).read()
report = play.split("Report locks a higher layer or an answer bypassed", 1)[1].split("TASK [", 1)[0].split("\n", 1)[1]
assert report.startswith("ok: [localhost]") and "changed:" not in report, report
assert "repositories[/r/a]" in report and "low locked" in report, report
last = load("last-run.json")
assert last["mode"] == "check" and last["merge"]["lock_bypass"] == ["repositories[/r/a]"], last
assert all("Report locks" not in e["task"] for e in last["changed"]), last["changed"]
assert "Locks bypassed: 1" in open(os.path.join(d, "status.txt")).read()
print("  ok  --check play over a lock bypass: report task ok, last-run.json merge.lock_bypass, status shows Locks bypassed: 1")
PYEOF
}

# Schema 3 semantics over tests/fixtures/merge-v3: `ok` is a stack that merges cleanly, `bad` trips every lint rule.
section_merge_v3() {
echo "==> Schema 3 layer merge"
v3_run() {
    local stack="$1"
    shift
    "$TENON_PY" scripts/tenon_machine.py "$@" --manifest "tests/fixtures/merge-v3/$stack/machine.yml" --cache "tests/fixtures/merge-v3/$stack/layers_cache" --schema-version 3
}
v3_out="$TENON_TMP/merge-v3.json"
v3_run ok engine-layers --platform Darwin --out "$v3_out" >/dev/null
"$TENON_PY" - "$v3_out" <<'PY'
import json, sys
merged = json.load(open(sys.argv[1]))["tenon_merged_vars"]
assert merged == {
    "repositories": [{"folder": "/r/two", "remote": "git@x:two-fork.git"}, {"folder": "/r/three", "remote": "git@x:three-override.git"}],
    "zsh_env": {"A": "9", "B": "2"},
    "opencode_permissions": [
        {"action": "shell", "resource": "git push *", "effect": "ask"},
        {"action": "shell", "resource": "rm *", "effect": "deny"},
        {"action": "shell", "resource": "make *", "effect": "allow"}],
    "packages_baseline": {"brew": ["curl", "jq", "wget"]},
    "zsh_plugins": ["/p/first.zsh", "/p/auto.zsh", "/p/syntax.zsh"],
    "git_config_sections": {"pull": {"rebase": "true", "ff": "only"}},
    "scalar": "user",
}, merged
assert list(merged) == ["repositories", "zsh_env", "opencode_permissions", "packages_baseline", "zsh_plugins", "git_config_sections", "scalar"], list(merged)
PY
echo "  ok  a stack merges as one model: override, tombstone, ordered permissions, sets, nested maps"

v3_explain() {
    v3_run "$1" explain "$2" --layers-script unused --platform Darwin --homebrew-prefix /unused
}
for expect in \
    "ok|repositories[/r/one]|* org  vars.yml  disable|base  vars.yml  set" \
    "ok|zsh_env[C]|* user  vars.yml  disable|org  vars.yml  set" \
    "ok|opencode_permissions[shell:rm *]|* org  vars.yml  override|base  vars.yml  set" \
    "bad|repositories[/r/a]|* high  vars.yml  lock-bypass|low  vars.yml  set"
do
    IFS='|' read -r v3_stack v3_key v3_first v3_second <<<"$expect"
    v3_text="$(v3_explain "$v3_stack" "$v3_key")"
    [[ "$v3_text" == *"$v3_first"* && "$v3_text" == *"$v3_second"* ]] \
        || { echo "ERROR: explain $v3_key did not show '$v3_first' and '$v3_second': $v3_text" >&2; exit 1; }
done
echo "  ok  explain shows disable, override and lock-bypass per registry entry"

v3_lint() {
    "$TENON_PY" scripts/tenon_machine.py lint --cache "tests/fixtures/merge-v3/$1/layers_cache" --machine "tests/fixtures/merge-v3/$1/machine.yml" --schema-version 3 2>&1
}
v3_ok_lint="$(v3_lint ok)" \
    || { echo "ERROR: lint rejected the clean stack: $v3_ok_lint" >&2; exit 1; }
[[ "$v3_ok_lint" != *ERROR* && "$v3_ok_lint" != *"repositories entry"* ]] \
    || { echo "ERROR: a layer overriding with override: true should lint clean: $v3_ok_lint" >&2; exit 1; }
v3_bad_lint="$(v3_lint bad)" && {
    echo "ERROR: lint accepted the broken v3 stack" >&2
    exit 1
}
for expect in \
    "ERROR: [high] vars.yml sets 'ai_model' to null" \
    "ERROR: [high] vars.yml zsh_env entry 1 sets 'value' to null" \
    "ERROR: [high] vars.yml zsh_env entry 2 has unknown key 'bogus'" \
    "ERROR: [high] vars.yml var 'my_list' is a list or dict with no merge type" \
    "ERROR: [high] vars.yml repositories '/r/a' overrides the entry low locked" \
    "ERROR: repositories entry '/r/b' from low is overridden by high without override: true" \
    "ERROR: [high] vars.yml repositories '/r/stale' has override: true but no lower layer defines it" \
    "ERROR: repositories entry '/r/b' is defined differently at the same priority by high (vars.yml) and peer (vars.yml)"
do
    [[ "$v3_bad_lint" == *"$expect"* ]] || { echo "ERROR: lint did not report: $expect: $v3_bad_lint" >&2; exit 1; }
done
echo "  ok  lint: override missing and stale, lock bypass, null, unknown key, unregistered var and same-priority conflict are errors"

# engine-layers refuses what is malformed (shape errors) but applies despite advisory findings (override, stale, lock, same priority).
v3_stack() {
    local dir="$TENON_TMP/v3-$1" layer
    mkdir -p "$dir/cache"
    printf -- '---\nlayers:\n' > "$dir/machine.yml"
    for layer in low high; do
        mkdir -p "$dir/cache/$layer"
        printf 'name: %s\nschema_version: 3\n' "$layer" > "$dir/cache/$layer/layer.yml"
        printf -- '  - name: %s\n    repo: git@github.com:example/%s.git\n    priority: %s\n' "$layer" "$layer" "$([[ $layer == low ]] && echo 10 || echo 20)" >> "$dir/machine.yml"
    done
    printf -- 'repositories:\n  - {folder: /r/a, remote: a, locked: true}\n' > "$dir/cache/low/vars.yml"
    printf '%s\n' "$2" > "$dir/cache/high/vars.yml"
    "$TENON_PY" scripts/tenon_machine.py engine-layers --manifest "$dir/machine.yml" --cache "$dir/cache" --platform Darwin --schema-version 3 --out "$dir/out.json" 2>&1
}
while IFS='|' read -r v3_name v3_vars v3_expect; do
    v3_text="$(v3_stack "$v3_name" "$(printf '%b' "$v3_vars")")" && { echo "ERROR: engine-layers accepted $v3_name: $v3_text" >&2; exit 1; }
    [[ "$v3_text" == *"$v3_expect"* ]] || { echo "ERROR: engine-layers $v3_name failed without '$v3_expect': $v3_text" >&2; exit 1; }
done <<'CASES'
null|ai_model: null|[high] vars.yml sets 'ai_model' to null
unknown|repositories:\n  - {folder: /r/b, remote: b, bogus: 1}|[high] vars.yml repositories entry 1 has unknown key 'bogus'
missing|repositories:\n  - {remote: b}|[high] vars.yml repositories entry 1 lacks folder
wrongtype|zsh_env:\n  - {name: K, value: "1", enabled: "no"}|[high] vars.yml zsh_env entry 1 enabled must be true or false
notlist|zsh_env: {K: "1"}|[high] vars.yml zsh_env must be a list of entries
retired|opencode_permissions_extra: []|[high] vars.yml uses retired var 'opencode_permissions_extra'
unregistered|my_list: [a]|[high] vars.yml var 'my_list' is a list or dict with no merge type
duplicate|repositories:\n  - {folder: /r/b, remote: b}\n  - {folder: /r/b, remote: c}|[high] vars.yml repositories '/r/b' is declared twice in this layer with different values
CASES
v3_text="$(v3_stack advisory "$(printf 'repositories:\n  - {folder: /r/a, remote: a2, override: true}\n  - {folder: /r/stale, remote: s, override: true}')")" \
    || { echo "ERROR: engine-layers refused advisory-only findings (lock bypass, stale override): $v3_text" >&2; exit 1; }
echo "  ok  engine-layers fails on each shape error and applies with only advisory findings"

# Lock bypasses reach the history summary and status: a higher layer's override, and an answer that changes a locked var.
v3_stack bypass "$(printf 'ai_model: m')" >/dev/null
bypass_question() {
    printf -- 'questions:\n  - id: q\n    type: select\n    default: %s\n    options:\n      - {value: same, set: {repositories: [{folder: /r/a, remote: a}]}}\n      - {value: add, set: {repositories: [{folder: /r/a, remote: a}, {folder: /r/b, remote: b}]}}\n      - {value: change, set: {repositories: [{folder: /r/a, remote: other}, {folder: /r/b, remote: b}]}}\n      - {value: diff, set: {repositories: []}}\n' "$1" > "$TENON_TMP/v3-bypass/cache/low/questions.yml"
}
bypass_question same
v3_stack bypass "$(printf 'ai_model: m')" >/dev/null
"$TENON_PY" - "$TENON_TMP/v3-bypass/out.json" <<'PYEOF'
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["tenon_merge_summary"]["lock_bypass"] == [] and doc["tenon_lock_findings"] == [], doc
PYEOF
bypass_question add
v3_stack bypass "$(printf 'ai_model: m')" >/dev/null
"$TENON_PY" - "$TENON_TMP/v3-bypass/out.json" <<'PYEOF'
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["tenon_merge_summary"]["lock_bypass"] == [] and doc["tenon_lock_findings"] == [], doc
PYEOF
bypass_question change
v3_stack bypass "$(printf 'ai_model: m')" >/dev/null
"$TENON_PY" - "$TENON_TMP/v3-bypass/out.json" <<'PYEOF'
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["tenon_merge_summary"]["lock_bypass"] == ["answer:repositories"], doc["tenon_merge_summary"]
PYEOF
bypass_question diff
v3_stack bypass "$(printf 'ai_model: m')" >/dev/null
"$TENON_PY" - "$TENON_TMP/v3-bypass/out.json" <<'PYEOF'
import json, sys
doc = json.load(open(sys.argv[1]))
summary = doc["tenon_merge_summary"]
assert [l["name"] for l in summary["layers"]] == ["low", "high"], summary
assert summary["lock_bypass"] == ["answer:repositories"], summary
assert len(doc["tenon_lock_findings"]) == 1 and "low locked" in doc["tenon_lock_findings"][0], doc["tenon_lock_findings"]
PYEOF
v3_stack bypass "$(printf 'repositories:\n  - {folder: /r/a, remote: a2, override: true}')" >/dev/null
"$TENON_PY" - "$TENON_TMP/v3-bypass/out.json" <<'PYEOF'
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["tenon_merge_summary"]["lock_bypass"] == ["repositories[/r/a]", "answer:repositories"], doc["tenon_merge_summary"]
assert doc["tenon_merge_summary"]["overrides"] == 0, doc["tenon_merge_summary"]
assert any(m.startswith("[high] vars.yml overrides repositories[/r/a], which low locked") for m in doc["tenon_lock_findings"]), doc["tenon_lock_findings"]
PYEOF
echo "  ok  engine-layers reports lock bypasses (layer override, answer) as findings and in the merge summary"

# Entry rules over a two-layer scratch stack (`ent_stack NAME`); the caller writes the layers' files under "$ent_dir/cache".
ent_stack() {
    local layer
    ent_dir="$TENON_TMP/ent-$1"
    mkdir -p "$ent_dir/cache/low/files/shell" "$ent_dir/cache/high"
    printf -- '---\nlayers:\n  - {name: low, repo: "git@github.com:example/low.git", priority: 10}\n  - {name: high, repo: "git@github.com:example/high.git", priority: 20}\n' > "$ent_dir/machine.yml"
    for layer in low high; do
        printf 'name: %s\nschema_version: 3\n' "$layer" > "$ent_dir/cache/$layer/layer.yml"
    done
}
ent_lint() {
    "$TENON_PY" scripts/tenon_machine.py lint --cache "$ent_dir/cache" --machine "$ent_dir/machine.yml" --schema-version 3 2>&1
}
ent_apply() {
    "$TENON_PY" scripts/tenon_machine.py engine-layers --manifest "$ent_dir/machine.yml" --cache "$ent_dir/cache" --platform Darwin --schema-version 3 --out "$ent_dir/layers.json" 2>&1
}
ent_expect() {
    local text="$1" expect
    shift
    for expect in "$@"; do
        [[ "$text" == *"$expect"* ]] || { echo "ERROR: expected '$expect' in: $text" >&2; exit 1; }
    done
}

ent_stack override
printf 'capabilities:\n  - {id: c1, desc: low}\n  - {id: c2, desc: low}\n' > "$ent_dir/cache/low/capabilities.yml"
printf 'questions:\n  - {id: q1, type: text, default: low}\n' > "$ent_dir/cache/low/questions.yml"
printf 'presets:\n  - {id: p1, desc: low}\n' > "$ent_dir/cache/low/presets.yml"
printf 'capabilities:\n  - {id: c1, desc: high}\n  - {id: c2, desc: high, override: true}\n  - {id: c3, desc: new, override: true}\n' > "$ent_dir/cache/high/capabilities.yml"
printf 'questions:\n  - {id: q1, type: text, default: high}\n' > "$ent_dir/cache/high/questions.yml"
printf 'presets:\n  - {id: p1, desc: high}\n' > "$ent_dir/cache/high/presets.yml"
ent_out="$(ent_lint)" && { echo "ERROR: lint accepted ids redefined without override: true: $ent_out" >&2; exit 1; }
ent_expect "$ent_out" \
    "capability 'c1' from low is overridden by high without override: true" \
    "question 'q1' from low is overridden by high without override: true" \
    "preset 'p1' from low is overridden by high without override: true" \
    "[high] capabilities.yml capability 'c3' has override: true but no lower layer defines it"
[[ "$ent_out" != *"capability 'c2'"* ]] || { echo "ERROR: lint flagged an override: true entry: $ent_out" >&2; exit 1; }
printf 'capabilities:\n  - {id: c1, desc: high, override: true}\n' > "$ent_dir/cache/high/capabilities.yml"
printf 'questions:\n  - {id: q1, type: text, default: high, override: true}\n' > "$ent_dir/cache/high/questions.yml"
printf 'presets:\n  - {id: p1, desc: high, override: true}\n' > "$ent_dir/cache/high/presets.yml"
ent_out="$(ent_lint)" || { echo "ERROR: lint rejected entries marked override: true: $ent_out" >&2; exit 1; }
ent_apply >/dev/null
"$TENON_PY" scripts/tenon_machine.py engine-registry --manifest "$ent_dir/machine.yml" --cache "$ent_dir/cache" --platform Darwin --out "$ent_dir/registry.json"
"$TENON_PY" -B - "$ent_dir" <<'PY'
import json, sys
registry = json.load(open(f"{sys.argv[1]}/registry.json"))["tenon_capability_registry"]
questions = json.load(open(f"{sys.argv[1]}/layers.json"))["tenon_question_registry"]
assert registry["c1"]["desc"] == "high" and "override" not in registry["c1"], registry
assert questions["q1"]["default"] == "high" and "override" not in questions["q1"], questions
PY
echo "  ok  lint: a capability, question or preset redefined without override: true, or marked with a stale one, is an error; the merged output carries no override"

ent_stack unknown
printf 'capabilities:\n  - {id: u1, desc: d, pakages: {brew: x}}\n' > "$ent_dir/cache/high/capabilities.yml"
printf 'questions:\n  - {id: uq, type: text, defalt: x}\n' > "$ent_dir/cache/high/questions.yml"
printf 'presets:\n  - {id: up, desc: d, capabilites: []}\n' > "$ent_dir/cache/high/presets.yml"
ent_out="$(ent_lint)" && { echo "ERROR: lint accepted unknown entry keys: $ent_out" >&2; exit 1; }
ent_applied="$(ent_apply)" && { echo "ERROR: engine-layers accepted unknown entry keys: $ent_applied" >&2; exit 1; }
for ent_text in "$ent_out" "$ent_applied"; do
    ent_expect "$ent_text" \
        "[high] capability 'u1' has unknown key 'pakages'" \
        "[high] question 'uq' has unknown key 'defalt'" \
        "[high] preset 'up' has unknown key 'capabilites'"
done
echo "  ok  an unknown key in a capability, question or preset is a lint error and fails engine-layers"

ent_stack dest
printf 'x\n' > "$ent_dir/cache/low/files/s"
printf 'questions:\n  - {id: q, type: select, default: first, options: [{value: first, implies: [a]}, {value: second, implies: [b]}]}\n' > "$ent_dir/cache/low/questions.yml"
printf 'capabilities:\n  - {id: a, desc: a, config: [{src: s, dest: "{{ home_dir }}/.d/x"}]}\n' > "$ent_dir/cache/low/capabilities.yml"
printf 'capabilities:\n  - {id: b, desc: b, config: [{src: s, dest: "{{ home_dir }}/.d/x"}]}\n' > "$ent_dir/cache/high/capabilities.yml"
ent_expect "$("$TENON_PY" scripts/tenon_machine.py lint --cache "$ent_dir/cache" --schema-version 3 2>&1)" \
    "both deploy config to \$HOME/.d/x on Darwin and Linux; fine if they are alternatives"
ent_out="$(ent_lint)" || { echo "ERROR: lint rejected alternatives with only one active: $ent_out" >&2; exit 1; }
ent_apply >/dev/null || { echo "ERROR: engine-layers rejected alternatives with only one active" >&2; exit 1; }
printf 'selected_capabilities:\n  - a\n  - b\n' >> "$ent_dir/machine.yml"
ent_out="$(ent_lint)" && { echo "ERROR: lint accepted two active capabilities deploying to one dest: $ent_out" >&2; exit 1; }
ent_expect "$ent_out" "ERROR: [low] capability 'a' and [high] capability 'b' both deploy config to \$HOME/.d/x on Darwin"
ent_applied="$(ent_apply)" && { echo "ERROR: engine-layers accepted two active capabilities deploying to one dest: $ent_applied" >&2; exit 1; }
ent_expect "$ent_applied" "two active capabilities deploy to one file" "[low] capability 'a' and [high] capability 'b' both deploy config to \$HOME/.d/x on Darwin"
printf 'questions: []\n' > "$ent_dir/cache/low/questions.yml"
printf 'capabilities:\n  - {id: a, desc: a, config: [{src: s, dest: "{{ home_dir }}/.d/x", platform: Darwin}]}\n' > "$ent_dir/cache/low/capabilities.yml"
printf 'capabilities:\n  - {id: b, desc: b, config: [{src: s, dest: "{{ home_dir }}/.d/x", platform: Linux}]}\n' > "$ent_dir/cache/high/capabilities.yml"
ent_out="$(ent_lint)" || { echo "ERROR: lint rejected one dest on different platforms: $ent_out" >&2; exit 1; }
echo "  ok  two capabilities deploying to one rendered dest: a warning in a layer lint, an error in lint and engine-layers only when both are active on the machine"

ent_stack snippet
printf 'alias a=b\n' > "$ent_dir/cache/low/files/shell/10-a.zsh"
printf 'alias c=d\n' > "$ent_dir/cache/low/files/shell/20-b.zsh"
printf 'shell_snippets:\n  - {name: 10-a.zsh, enabled: false}\n' > "$ent_dir/cache/high/vars.yml"
ent_out="$(ent_lint)" || { echo "ERROR: lint rejected a disabled snippet: $ent_out" >&2; exit 1; }
ent_apply >/dev/null
"$TENON_PY" -B - "$ent_dir/layers.json" <<'PY'
import json, sys
disabled = json.load(open(sys.argv[1]))["tenon_disabled_snippets"]
assert disabled == ["10-a.zsh"], disabled
PY
ent_explained="$("$TENON_PY" scripts/tenon_machine.py explain snippet:10-a.zsh --manifest "$ent_dir/machine.yml" --cache "$ent_dir/cache" \
    --layers-script unused --schema-version 3 --platform Darwin --homebrew-prefix /unused)"
ent_expect "$ent_explained" "* high  vars.yml  disable" "low  files/shell/10-a.zsh  set"

ent_stack snippet-order
mkdir -p "$ent_dir/cache/high/files/shell"
printf 'alias e=f\n' > "$ent_dir/cache/high/files/shell/30-c.zsh"
printf 'shell_snippets:\n  - {name: 30-c.zsh, enabled: false}\n  - {name: 99-none.zsh, enabled: false}\n' > "$ent_dir/cache/low/vars.yml"
ent_out="$(ent_lint)" && { echo "ERROR: lint accepted a lower layer disabling a higher layer's snippet: $ent_out" >&2; exit 1; }
ent_expect "$ent_out" \
    "[low] vars.yml shell_snippets disables '30-c.zsh', but [high] supplies it and ranks higher" \
    "[low] vars.yml shell_snippets disables '99-none.zsh', which no layer supplies"
ent_apply >/dev/null
"$TENON_PY" -B - "$ent_dir/layers.json" <<'PY'
import json, sys
disabled = json.load(open(sys.argv[1]))["tenon_disabled_snippets"]
assert disabled == [], disabled
PY
echo "  ok  a shell_snippets tombstone disables a snippet from its own or a lower layer; a lower layer's disable of a higher snippet, or of none, is a lint error and has no effect"

mg_root="$TENON_TMP/migrate"
mkdir -p "$mg_root"
cp -R tests/fixtures/migrate-v2/. "$mg_root/"
mg_engine() {
    "$TENON_PY" scripts/tenon_machine.py engine-layers --manifest "$mg_root/machine.yml" --cache "$mg_root/cache" --platform Darwin --schema-version 3 --out "$mg_root/out.json" 2>&1
}
mg_refused="$(mg_engine)" && { echo "ERROR: engine-layers accepted a schema 2 layer" >&2; exit 1; }
mg_lint="$("$TENON_PY" scripts/tenon_machine.py lint --cache "$mg_root/cache" --machine "$mg_root/machine.yml" --schema-version 3 2>&1 || true)"
for mg_text in "$mg_refused" "$mg_lint"; do
    [[ "$mg_text" == *"Layer 'old' requires schema_version 2, but this orchestrator supports 3; run \`tenon-layers migrate --layer DIR\`"* ]] \
        || { echo "ERROR: a schema 2 layer was refused without the migrate hint: $mg_text" >&2; exit 1; }
done
echo "  ok  a schema 2 layer is refused by apply and lint, naming tenon-layers migrate"
./scripts/tenon-layers migrate --layer "$mg_root/cache/old" --write >/dev/null
mg_again="$(./scripts/tenon-layers migrate --layer "$mg_root/cache/old" --write)"
[[ "$mg_again" == *"already schema 3"* ]] || { echo "ERROR: migrate is not idempotent: $mg_again" >&2; exit 1; }
mg_engine >/dev/null
"$TENON_PY" -B - "$mg_root/out.json" <<'PY'
import json, sys
merged = json.load(open(sys.argv[1]))["tenon_merged_vars"]
assert merged == {
    "repositories": [{"folder": "/r/x", "remote": "one"}],
    "zsh_env": {"A": "1", "B": "2"},
    "opencode_permissions": [
        {"action": "shell", "resource": "z *", "effect": "allow"},
        {"action": "shell", "resource": "a *", "effect": "deny"}],
    "packages_baseline": {"brew": ["jq", "wget"]},
    "zsh_plugins": ["/p/a.zsh", "/p/b.zsh"],
    "zsh_path_prepend": ["/opt/bin"],
    "git_config_sections": {"pull": {"rebase": "true"}},
    "scalar": "old",
}, merged
PY
echo "  ok  migrate turns a schema 2 layer into schema 3 that merges to the same values (sets sorted), a second run changes nothing"

# Ordered registries sort by (order, declaration across layers); migrate adds no order, and `order: 500` places an entry first.
op_root="$TENON_TMP/order"
mkdir -p "$op_root/v2/pub" "$op_root/v2/wk"
printf -- '---\nlayers:\n  - {name: pub, repo: "git@github.com:e/pub.git", priority: 10}\n  - {name: wk, repo: "git@github.com:e/wk.git", priority: 30}\n' > "$op_root/machine.yml"
printf 'name: pub\nschema_version: 2\n' > "$op_root/v2/pub/layer.yml"
printf 'name: wk\nschema_version: 2\n' > "$op_root/v2/wk/layer.yml"
printf 'opencode_permissions_extra:\n  - {action: shell, resource: "a *", effect: allow}\n  - {action: shell, resource: "z *", effect: allow}\n' > "$op_root/v2/pub/vars.yml"
printf 'opencode_permissions_extra:\n  - {action: shell, resource: "a * --force", effect: deny}\n  - {action: shell, resource: "b *", effect: deny}\n' > "$op_root/v2/wk/vars.yml"
cp -R "$op_root/v2" "$op_root/v3"
for op_layer in pub wk; do ./scripts/tenon-layers migrate --layer "$op_root/v3/$op_layer" --write >/dev/null; done
mkdir -p "$op_root/v3b"
cp -R "$op_root/v3/." "$op_root/v3b/"
printf 'schema_version: 3\nname: wk\n' > "$op_root/v3b/wk/layer.yml"
printf 'opencode_permissions:\n  - {action: shell, resource: "a * --force", effect: deny}\n  - {action: shell, resource: "b *", effect: deny, order: 500}\n' > "$op_root/v3b/wk/vars.yml"
for op_tag in v3 v3b; do
    "$TENON_PY" scripts/tenon_machine.py engine-layers --manifest "$op_root/machine.yml" --cache "$op_root/$op_tag" \
        --platform Darwin --schema-version 3 --out "$op_root/$op_tag.json" >/dev/null
done
"$TENON_PY" -B - "$op_root" <<'PY'
import json, sys
def rules(tag):
    return [rule["resource"] for rule in json.load(open(f"{sys.argv[1]}/{tag}.json"))["tenon_merged_vars"]["opencode_permissions"]]
assert rules("v3") == ["a *", "z *", "a * --force", "b *"], rules("v3")
assert rules("v3b") == ["b *", "a *", "z *", "a * --force"], rules("v3b")
PY
echo "  ok  unordered entries keep their declaration order across migrate; order: 500 in a higher layer sorts first"
}

section_contract() {
echo "==> Layer contract"
ANSIBLE_ROLES_PATH="$PWD/roles" ansible-playbook tests/contract.yml >/dev/null

# An agent DELETED from a layer (as opposed to disabled) used to be unreachable:
# the teardown set was built from agents still declared, so nothing could name
# it, and its plist stayed loaded across reboots — the job kept running long
# after the machine stopped declaring it.
echo "==> Scheduled agent teardown"
ANSIBLE_ROLES_PATH="$PWD/roles" run_quiet \
    "a scheduled agent deleted from a layer was not torn down" \
    ansible-playbook tests/scheduled-agents.yml
echo "  ok  an agent deleted from a layer is torn down, not orphaned"

echo "==> Shell snippets"
sh_scratch="$(mktemp -d "$TENON_TMP/shell.XXXXXX")"
for sh_phase in 1 2 3; do
    ANSIBLE_ROLES_PATH="$PWD/roles" run_quiet "shell snippet test failed in phase $sh_phase" \
        ansible-playbook tests/shell.yml -e shell_scratch="$sh_scratch" -e shell_phase="$sh_phase"
done
echo "  ok  copy, render, gate, a shadowed snippet, a disabled snippet, a deleted snippet, a missing directory and an old-format name are handled"

# Two roles declaring the SAME directory with DIFFERENT modes is invisible until
# it ships: one role sets the mode, the other reports drift on it, forever. That
# is exactly what happened to ~/.local/state/tenon -- 0755 from the
# 09:00 upgrade, 0700 from the 10:00 check, drifting daily for a week before
# `tenon status` named the task and made it obvious.
#
# Textual, so it only catches divergence when both spell the path the same way.
# That is the point: writing one directory as two expressions (the original bug
# aliased it through `| dirname`) is itself the thing to avoid.
echo "==> Directory mode agreement"
"$TENON_PY" - <<'CSPY'
import re, pathlib, collections, sys

decls = collections.defaultdict(set)
for f in sorted(pathlib.Path("roles").glob("*/tasks/*.yml")):
    for m in re.finditer(
        r'path:\s*"([^"]+)"\s*\n\s*state:\s*directory\s*\n\s*mode:\s*"([0-7]{4})"',
        f.read_text(),
    ):
        decls[m.group(1)].add((m.group(2), str(f)))

rc = 0
for path, entries in sorted(decls.items()):
    if len({mode for mode, _ in entries}) > 1:
        rc = 1
        print("ERROR: %s is declared with conflicting modes:" % path, file=sys.stderr)
        for mode, f in sorted(entries):
            print("         %s  %s" % (mode, f), file=sys.stderr)
if rc:
    sys.exit(rc)
print("  ok  %d managed directories, no conflicting modes" % len(decls))
CSPY
}

# `tenon-machine` is git plumbing that only runs by hand or on a fresh
# machine, which is where bit-rot hides. Driven against a LOCAL bare repo — no
# network, no gh, no GitHub account — so the gate works on a fresh machine and
# in CI. `init` is the only subcommand not covered: it needs an authenticated gh.
section_machine() {
echo "==> Machine backup round-trip"
cs_m_tmp="$(mktemp -d "$TENON_TMP/machine.XXXXXX")"
mkdir -p "$cs_m_tmp/cfg"
# -b main: see tests/bootstrap-prompts.sh; the host's init.defaultBranch must not matter.
git init -q -b main --bare "$cs_m_tmp/remote.git"
git init -q -b main "$cs_m_tmp/seed"
(
    cd "$cs_m_tmp/seed"
    echo "# state" > README.md
    git add -A
    git -c user.email=t@t -c user.name=t commit -qm init
    git push -q "$cs_m_tmp/remote.git" HEAD:main
)
cp tests/fixtures/machine.yml "$cs_m_tmp/cfg/machine.yml"
printf -- '---\nrepo: "%s"\nmachine: "alpha"\n' "$cs_m_tmp/remote.git" > "$cs_m_tmp/cfg/backup.yml"
# Flags only — the SUBCOMMAND has to come first on the real command line.
cs_m_flags=(--config "$cs_m_tmp/cfg/backup.yml"
            --repo-dir "$cs_m_tmp/clone"
            --machine-file "$cs_m_tmp/cfg/machine.yml")
cs_m() { scripts/tenon-machine "$@" "${cs_m_flags[@]}"; }

# A refusal has to name its reason: a bare non-zero exit also happens when the
# guard is deleted and a later command fails on its own.
cs_m_expect_failure() {
    local expect="$1" out
    shift
    if out="$(scripts/tenon-machine "$@" 2>&1)"; then
        echo "ERROR: accepted, expected a refusal: $*" >&2
        return 1
    fi
    if [[ "$out" != *"$expect"* ]]; then
        echo "ERROR: '$*' failed, but not for the expected reason" >&2
        echo "       expected to find: $expect" >&2
        echo "       got: $out" >&2
        return 1
    fi
}

# An unconfigured machine must say so, not traceback.
cs_m_expect_failure "No backup configured" push --config "$cs_m_tmp/nope.yml" \
    --repo-dir "$cs_m_tmp/clone" --machine-file "$cs_m_tmp/cfg/machine.yml"

# Captured into variables rather than piped into `grep -q`. `grep -q` exits the
# moment it matches, SIGPIPE-ing the still-writing producer (141), and this
# script runs `set -o pipefail` — so a PASSING assertion fails the build,
# racily. Cost an afternoon; do not reintroduce the pipe.
cs_m push >/dev/null
cs_m_out="$(cs_m push)"
[[ "$cs_m_out" == *"Already up to date"* ]] || {
    echo "ERROR: a second push was not a no-op: $cs_m_out" >&2; exit 1; }
cs_m_out="$(cs_m list)"
[[ "$cs_m_out" == *"alpha"* ]] || {
    echo "ERROR: pushed machine missing from list: $cs_m_out" >&2; exit 1; }

# `names` is what bootstrap builds its restore menu from: one bare name per
# line, nothing else. A stray log line here becomes a menu entry there.
cs_m_out="$(cs_m names)"
[[ "$cs_m_out" == "alpha" ]] || {
    echo "ERROR: names emitted more than the bare name: [$cs_m_out]" >&2; exit 1; }

cs_m pull alpha "$cs_m_tmp/out.yml" >/dev/null

# The whole premise: a pulled backup is a valid `--answers` file, layers and
# all. If this stops being true, restoring a machine silently produces a
# DIFFERENT machine.
diff -q tests/fixtures/machine.yml "$cs_m_tmp/out.yml" >/dev/null || {
    echo "ERROR: pulled backup does not match the pushed declaration" >&2; exit 1; }

# Never clobber: a bad restore must always be recoverable.
cs_m_expect_failure "Refusing to overwrite" pull alpha "$cs_m_tmp/out.yml" "${cs_m_flags[@]}"
cs_m_expect_failure "No backup named" pull nonexistent "$cs_m_tmp/x.yml" "${cs_m_flags[@]}"
echo "  ok  push, idempotent re-push, list, names, pull, and both refusals"
}

# The one writer of machine.yml (tenon_machine.py) and the commands over it, through
# the rendered runner; see the header of tests/machine-cli.sh.
section_watchdog() {
echo "==> section watchdog"
./tests/check-watchdog.sh
}

section_machine_cli() {
echo "==> machine.yml writer and commands"
TENON_PY="$TENON_PY" ./tests/machine-cli.sh
}

# What bootstrap --events leaves behind is the command alone: the cli-tagged play is run for
# real with no machine.yml and no layer cache, and the commands the UI uses first are run on it.
section_cli_first_run() {
echo "==> The command on a machine with no machine.yml"
TENON_PY="$TENON_PY" ./tests/cli-first-run.sh
}

# The read-only run-state views (tenon_runstate.py): the rules that need a clock or a
# held lock are tested in-process, the commands end to end in the runner section.
section_runstate() {
echo "==> Run-state views: progress ownership, thresholds, history rows"
"$TENON_PY" tests/runstate.py
}

# The state file is a consumed interface (`tenon status`, and a UI later).
# Diffs carry before/after payloads, so the plugin must record only task, action and dest.
section_run_state() {
echo "==> Run state contract"
cs_sscratch="$(mktemp -d "$TENON_TMP/state-scratch.XXXXXX")/cs-state-contract"
cs_state="$(mktemp -d "$TENON_TMP/state.XXXXXX")/last-run.json"
TENON_STATE_FILE="$cs_state" TENON_HISTORY_FILE="${cs_state%/*}/history.jsonl" TENON_RUN_MODE=check \
    ansible-playbook tests/state.yml -e "state_scratch=$cs_sscratch" --check --diff >/dev/null
if [[ ! -f "$cs_state" ]]; then
    echo "ERROR: the callback plugin wrote no state file" >&2
    exit 1
fi
cs_py "$cs_state" "$cs_sscratch" <<'PY'
path = sys.argv[1]
scratch = sys.argv[2]
raw = open(path).read()
d = json.loads(raw)

# The canary from tests/state.yml. If this ever appears, the plugin started
# recording diff payloads and is now leaking managed file contents to disk.
assert "CANARY-DO-NOT-RECORD-a3f9" not in raw, "FILE CONTENT LEAKED INTO STATE FILE"
for banned in ("before", "after", "before_header", "after_header", "stdout"):
    assert banned not in raw, f"state file carries a {banned!r} payload"

assert d["schema_version"] == 1, d["schema_version"]
assert d["mode"] == "check", d["mode"]
assert d["result"] == "ok", d["result"]
assert d["truncated"] is False
assert d["partial"] is False, "a full run must not be marked partial"
assert "merge" not in d, "a run with no merge fact wrote one"
assert "merge" not in json.loads(open(os.path.join(os.path.dirname(path), "history.jsonl")).read().splitlines()[-1]), "a history row has a merge without a merge fact"

# Ansible's temp render dir. A template's diff `after_header` points here, so
# recording it yields a path that does not survive the run. Shipped once.
assert "ansible-local-" not in raw, "a temporary render path was recorded as dest"

# Every changed entry resolves to the REAL destination: a plain copy, a
# template (dest must not be the temp .j2), and a loop CREATING files, whose
# paths exist neither in the task args (unrendered) nor in a diff header
# (nothing to diff against). One entry per item, not one per task.
by_dest = {e.get("dest"): e for e in d["changed"]}
for expected in (
    f"{scratch}.txt",
    f"{scratch}-template.txt",
    f"{scratch}-loop-a.txt",
    f"{scratch}-loop-b.txt",
):
    assert expected in by_dest, f"{expected} missing from {sorted(by_dest)}"
assert d["totals"]["changed"] == 4, d["totals"]
assert len(d["changed"]) == 6, "a looped task must contribute one entry per item"

# A looped task with no path must still say WHICH item, via the loop label.
# Two missing credentials would otherwise be two identical lines.
by_item = {e.get("item"): e for e in d["changed"] if "item" in e}
for expected in ("alpha-item", "beta-item"):
    assert expected in by_item, f"{expected} missing; got {sorted(by_item)}"
assert "dest" not in by_item["alpha-item"], "item and dest should not both be set"
assert by_dest[f"{scratch}.txt"]["action"] == "ansible.builtin.copy"

# Bare task name: `get_name()` would return "role : name", duplicating `role`
# and making every consumer strip a prefix to display one.
for e in d["changed"]:
    assert " : " not in e["task"], f"task name carries a role prefix: {e}"
assert isinstance(d["duration_seconds"], float), d.get("duration_seconds")

# 0600: it describes this machine's files.
mode0600(path)
print("  ok  shape, 0600, and no file contents recorded")
PY
}

# The manifest is the basis for deciding a path is no longer managed, so what it
# OMITS matters as much as what it lists. Each omission below is deliberate and
# would be invisible if it regressed.
section_manifest() {
echo "==> Manifest contract"
cs_mdir="$(mktemp -d "$TENON_TMP/manifest.XXXXXX")"
cs_mscratch="$cs_mdir/scratch"
cs_run apply 0 contract-1 TENON_MANIFEST_FILE="$cs_mdir/managed-paths.json" TENON_LAYER_CACHE="$PWD/tests/fixtures/layers_cache" \
    TENON_HISTORY_FILE="$cs_mdir/history.jsonl" tests/manifest.yml -e "m=$cs_mscratch"
# A second run with the SAME run id: ansible-pull can reach the callback's final
# hook more than once per invocation, and history is appended, so without a key
# one run would leave two lines.
cs_run apply 0 contract-1 TENON_MANIFEST_FILE="$cs_mdir/managed-paths.json" TENON_LAYER_CACHE="$PWD/tests/fixtures/layers_cache" \
    TENON_HISTORY_FILE="$cs_mdir/history.jsonl" tests/manifest.yml -e "m=$cs_mscratch"
# A third, with a new id and narrowed — the shape of a `--tags` run.
cs_run check 1 contract-2 TENON_MANIFEST_FILE="$cs_mdir/managed-paths.json" \
    TENON_HISTORY_FILE="$cs_mdir/history.jsonl" tests/manifest.yml -e "m=$cs_mscratch"
cs_py "$cs_mdir" <<'PY'
m = load("managed-paths.json")
base = os.path.join(d, "scratch")

assert m["schema_version"] == 1, m["schema_version"]
files = {e["path"] for e in m["files"]}
dirs = {e["path"] for e in m["directories"]}
backups = {e["path"] for e in m["backups"]}

# An inventory is a STATE: the third run changed nothing, and every managed file
# must still be listed. A manifest that empties itself on a converged machine
# would be useless exactly when it matters.
for expected in (f"{base}/managed.conf", f"{base}/looped-a.conf", f"{base}/looped-b.conf"):
    assert expected in files, f"{expected} missing from {sorted(files)}"
assert base in dirs, f"{base} missing from {sorted(dirs)}"
assert base not in files and f"{base}/managed.conf" not in dirs, "file/directory confusion"

# A loop's rendered per-item path, not the bare `item.dest` filename.
assert all(p.startswith("/") for p in files), f"relative path recorded: {sorted(files)}"

# Recording a removal has a collection step re-deleting what it just deleted.
assert f"{base}/removed.conf" not in files | dirs, "a `state: absent` path entered the manifest"

# A skipped task no longer manages its path — that is the signal collection
# needs, so it must NOT appear.
assert f"{base}/skipped.conf" not in files, "a skipped task's path entered the manifest"

# The checksum is of the bytes on disk after the last write (v2, not v1), and a
# source under the layer cache names its layer.
import hashlib
by_path = {e["path"]: e for e in m["files"]}
disk = hashlib.sha256(open(f"{base}/managed.conf", "rb").read()).hexdigest()
assert by_path[f"{base}/managed.conf"]["sha256"] == disk, by_path[f"{base}/managed.conf"]
assert by_path[f"{base}/layered.conf"]["layer"] == "base", by_path[f"{base}/layered.conf"]
assert "layer" not in by_path[f"{base}/managed.conf"], "a file with no layer source named one"
for partial in ("partial.conf", "noforce.conf"):
    assert "sha256" not in by_path[f"{base}/{partial}"], f"{partial} was stamped: {by_path[f'{base}/{partial}']}"

# The known blind spot, asserted so it stays known rather than being rediscovered.
assert f"{base}/invisible.txt" not in files, "command side effects are not knowable here"

# `backup: true` residue: named by the module, never removed by anything else.
assert len(backups) == 1, f"expected one backup, got {sorted(backups)}"
assert next(iter(backups)).startswith(f"{base}/managed.conf."), sorted(backups)
assert not (backups & files), "a backup must not also be listed as a live file"

# The third run was PARTIAL, and must not have been written at all: it saw a
# fraction of the machine, and replacing a full inventory with a fraction gives
# a wrong answer to "what does this own" until the next full run. The previous
# complete manifest is the better answer, so it survives untouched.
assert m["complete"] is True, "a partial run overwrote the manifest"
assert m["partial"] is False, m["partial"]
assert m["mode"] == "apply", "the partial check run clobbered the manifest"
assert f"{base}/looped-a.conf" in files, "the partial run truncated the inventory"

mode0600(os.path.join(d, "managed-paths.json"))

# History: appended, one line per RUN and not per play.
lines = jsonl("history.jsonl")
assert len(lines) == 2, f"expected 2 runs, got {len(lines)}: {lines}"
assert [l["run_id"] for l in lines] == ["contract-1", "contract-2"]
last = lines[-1]
for key in ("schema_version", "finished", "mode", "result", "changed", "failed",
            "ok", "duration_seconds"):
    assert key in last, f"history line missing {key}: {last}"
# Versioned per LINE: a JSONL file has no header, and lines written months
# apart can legitimately differ in shape because old ones are never rewritten.
assert last["schema_version"] == 1, last["schema_version"]
assert last["partial"] is True, last
assert last["merge"] == {"layers": [{"name": "base", "sha": "abc123"}], "overrides": 1, "disabled": 0, "lock_bypass": ["repositories[/r/a]"]}, last
mode0600(os.path.join(d, "history.jsonl"))
print("  ok  inventory, omissions, backups, partial flag, merge summary, and one line per run")
PY

# Phase 1b: the SAME playbook under --check against a directory that does not
# exist yet — a fresh machine. Creating a file in check mode yields neither a
# result `dest` nor a diff header, so a loop's rendered item is the only thing
# left that names it. Without that fallback the first manifest a new machine
# wrote was missing every loop-created file: eight shell snippets among them.
cs_fresh="$(mktemp -d "$TENON_TMP/fresh.XXXXXX")"
cs_run check 0 fresh-1 TENON_MANIFEST_FILE="$cs_fresh/managed-paths.json" \
    tests/manifest.yml --check -e "m=$cs_fresh/scratch"
cs_py "$cs_fresh" <<'PYEOF'
m = load("managed-paths.json")
files = {e["path"] for e in m["files"]}
base = os.path.join(d, "scratch")

for expected in (f"{base}/abs-a.conf", f"{base}/abs-b.conf"):
    assert expected in files, f"{expected} missing from a check-mode manifest: {sorted(files)}"
assert f"{base}/managed.conf" in files, sorted(files)
# A check run wrote nothing, so it has no bytes to checksum.
assert all("sha256" not in e for e in m["files"]), "a check run recorded checksums"
print("  ok  a fresh machine's manifest includes loop-created files")
PYEOF

# Phase two: a path that STOPS being managed. Same fixture directory, fewer
# declared files — so what tests/manifest.yml wrote (the same `m` scratch dir;
# this phase depends on it) is now unmanaged and still on disk. Report-only;
# nothing here deletes anything.
cs_run apply 0 contract-3 TENON_MANIFEST_FILE="$cs_mdir/managed-paths.json" tests/orphans.yml -e "m=$cs_mscratch"
# Twice, because an orphan must SURVIVE the next run. A naive
# previous-minus-current diff reports it once and then silently forgets it,
# while the file is still sitting there.
cs_run apply 0 contract-4 TENON_MANIFEST_FILE="$cs_mdir/managed-paths.json" tests/orphans.yml -e "m=$cs_mscratch"
cs_py "$cs_mdir" <<'PYEOF'
m = load("managed-paths.json")
base = os.path.join(d, "scratch")
orphans = {e["path"]: e for e in m["orphans"]}

# Dropped from the declaration, still on disk, and still reported after a
# SECOND run — the property a one-shot diff does not have.
for expected in (f"{base}/looped-a.conf", f"{base}/looped-b.conf",
                 f"{base}/abs-a.conf", f"{base}/abs-b.conf"):
    assert expected in orphans, f"{expected} missing from {sorted(orphans)}"

# Still declared, so not an orphan however many runs go by.
assert f"{base}/managed.conf" not in orphans, "a managed file was reported as an orphan"

# Never existed on disk: `state: absent` and skipped paths must not be
# resurrected as orphans by the diff.
for never in (f"{base}/removed.conf", f"{base}/skipped.conf"):
    assert never not in orphans, f"{never} was invented as an orphan"

# Directories are deliberately untracked: ~/Library/Logs and ~/.local/bin are
# both managed directories and neither is ours to delete.
assert base not in orphans, "a directory was reported as an orphan"

# Attribution survives the file falling out of management — "which role used to
# own this" is what someone asks when deciding whether to delete it.
assert orphans[f"{base}/looped-a.conf"].get("since"), "an orphan carries no `since`"
# What tenon last wrote travels with the orphan: it is what `safe` is judged by.
import hashlib
assert orphans[f"{base}/looped-a.conf"]["sha256"] == hashlib.sha256(b"x\n").hexdigest(), orphans[f"{base}/looped-a.conf"]
assert orphans[f"{base}/layered.conf"]["layer"] == "base", orphans[f"{base}/layered.conf"]
print("  ok  orphans found, carried across runs, and not invented")
PYEOF

# Phase three: an orphan that gets DEALT WITH must stop being reported. Without
# this the list only ever grows, and a report that never shrinks is one nobody
# reads. The check is `lexists`, so a broken symlink still counts as present.
rm -f -- "$cs_mscratch/looped-a.conf"
cs_run apply 0 contract-5 TENON_MANIFEST_FILE="$cs_mdir/managed-paths.json" tests/orphans.yml -e "m=$cs_mscratch"
cs_py "$cs_mdir" <<'PYEOF'
m = load("managed-paths.json")
base = os.path.join(d, "scratch")
orphans = {e["path"] for e in m["orphans"]}

assert f"{base}/looped-a.conf" not in orphans, "a deleted orphan is still reported"
# The one still on disk must survive, or the rule is "forget everything" rather
# than "forget what is gone".
assert f"{base}/looped-b.conf" in orphans, "deleting one orphan dropped the others"
print("  ok  an orphan removed from disk stops being reported")
PYEOF

# The failure to read a previous manifest is swallowed, so one of the wrong SHAPE
# would otherwise block every later manifest without a word.
for cs_garbage in '[]' '{"files": null, "orphans": "x"}'; do
    printf '%s\n' "$cs_garbage" > "$cs_mdir/managed-paths.json"
    cs_run apply 0 contract-6 TENON_MANIFEST_FILE="$cs_mdir/managed-paths.json" tests/orphans.yml -e "m=$cs_mscratch"
    cs_py "$cs_mdir" "$cs_garbage" <<'PYEOF'
m = load("managed-paths.json")
assert isinstance(m, dict) and m["files"], \
    f"a previous manifest {sys.argv[2]} blocked the next one: {m}"
PYEOF
done
echo "  ok  a malformed previous manifest does not stop the next one being written"

# Packages: the desired brew/cask set is recorded by complete real runs only, and
# what drops out is carried forward. A partial, check or failed run must neither
# create orphans nor erase the last complete record.
cs_pdir2="$(mktemp -d "$TENON_TMP/pkgs.XXXXXX")"
mkdir "$cs_pdir2/bin"
printf '%s\n' '#!/bin/bash' 'case "$*" in' '  "list --formula"*) printf "jq\nofff\n" ;;' '  "list --cask"*) printf "appa\noffc\n" ;;' 'esac' > "$cs_pdir2/bin/brew"
chmod +x "$cs_pdir2/bin/brew"
cs_pk() { # ID PARTIAL PACKAGES_JSON [extra ansible args]
    local id="$1" partial="$2" pk="$3"
    shift 3
    cs_run apply "$partial" "$id" ANSIBLE_ROLES_PATH="$PWD/roles" PATH="$cs_pdir2/bin:$PATH" TENON_MANIFEST_FILE="$cs_pdir2/managed-paths.json" \
        tests/packages-record.yml -e "m=$cs_pdir2/scratch" -e "{\"tenon_packages\": $pk}" "$@"
}
cs_pk pk-1 0 '{"brew": ["jq", "wget"], "cask": ["appa"]}'
cs_pk pk-2 0 '{"brew": ["jq"], "cask": []}'
cs_py "$cs_pdir2" <<'PYEOF'
m = load("managed-paths.json")
want = [
    {"manager": "brew", "name": "jq", "layer": "lay", "capability": "cap-a"},
]
assert m["packages"] == want, m["packages"]
# Baseline names have no capability; the orphans keep the attribution they had.
assert [(o["manager"], o["name"], o["layer"], o["capability"]) for o in m["package_orphans"]] == \
    [("brew", "wget", None, None), ("cask", "appa", "lay", "cap-a")], m["package_orphans"]
assert all(o["since"] for o in m["package_orphans"]), m["package_orphans"]
# Installed, declared only by an unselected capability, not desired: offf and offc.
# Not installed (notinstalled) or a manager not detected (pacman) never appear.
assert [(u["manager"], u["name"], u["layer"], u["capability"]) for u in m["unselected_packages"]] == \
    [("brew", "offf", "lay", "cap-off"), ("cask", "offc", "lay", "cap-off")], m["unselected_packages"]
PYEOF
cs_pk pk-3 1 '{"brew": [], "cask": []}'
cs_pk pk-4 0 '{"brew": [], "cask": []}' --check
if cs_pk pk-5 0 '{"brew": [], "cask": []}' -e fail_after=true >/dev/null 2>&1; then
    echo "ERROR: tests/packages-record.yml was expected to fail and did not" >&2
    exit 1
fi
cs_py "$cs_pdir2" <<'PYEOF'
m = load("managed-paths.json")
assert [p["name"] for p in m["packages"]] == ["jq"], f"a partial, check or failed run changed the record: {m['packages']}"
assert [o["name"] for o in m["package_orphans"]] == ["wget", "appa"], m["package_orphans"]
assert [u["name"] for u in m["unselected_packages"]] == ["offf", "offc"], "a non-complete run changed the unselected list"
PYEOF
cs_py "$cs_pdir2" <<'PYEOF'
import hashlib
p = os.path.join(d, "managed-paths.json")
m = load("managed-paths.json")
m["forgotten"] = [hashlib.sha256(b"package\0brew\0offf").hexdigest()[:12]]
json.dump(m, open(p, "w"))
PYEOF
cs_pk pk-6 0 '{"brew": ["jq", "wget"], "cask": []}'
cs_py "$cs_pdir2" <<'PYEOF'
m = load("managed-paths.json")
assert [o["name"] for o in m["package_orphans"]] == ["appa"], f"a re-desired package stayed an orphan: {m['package_orphans']}"
assert [u["name"] for u in m["unselected_packages"]] == ["offc"], f"a forgotten package came back: {m['unselected_packages']}"
assert len(m["forgotten"]) == 1, m["forgotten"]
print("  ok  package set recorded, orphans carried, unchanged by partial/check/failed runs, cleared when desired again")
PYEOF
}

# A progress file is only useful if a reader can distinguish "running" from
# "finished" from "died half way", and if the file describes THIS run rather
# than an interleaving of two. Both are easy to get wrong and invisible when
# wrong: the run still succeeds either way.
section_progress() {
echo "==> Live progress"
cs_pdir="$(mktemp -d "$TENON_TMP/progress.XXXXXX")"
cs_run apply 0 prog-1 TENON_PROGRESS_FILE="$cs_pdir/progress.jsonl" \
    TENON_HISTORY_FILE="$cs_pdir/history.jsonl" tests/manifest.yml -e "m=$cs_pdir/scratch"
# A second run must REPLACE the file, not append to it. Appending would leave a
# reader seeing the previous run's tasks as this run's, and a progress bar that
# starts at 100%.
cs_run apply 0 prog-2 TENON_PROGRESS_FILE="$cs_pdir/progress.jsonl" \
    TENON_HISTORY_FILE="$cs_pdir/history.jsonl" tests/manifest.yml -e "m=$cs_pdir/scratch"
cs_py "$cs_pdir" <<'PYEOF'
lines = jsonl("progress.jsonl")

head = lines[0]
assert head["event"] == "start", head
assert head["schema_version"] == 1, head
assert head["mode"] == "apply", head
assert head["run_id"] == "prog-2", f"the file describes an earlier run: {head}"

tasks = [l for l in lines if l.get("event") == "task"]
assert tasks, "no task lines"
# Monotonic from 1: a reader divides by the estimate, so a gap or a repeat
# renders as a bar that jumps or goes backwards.
assert [t["n"] for t in tasks] == list(range(1, len(tasks) + 1)), \
    f"task numbers are not 1..n: {[t['n'] for t in tasks][:10]}"
assert all(t.get("task") for t in tasks), "a task line carries no name"

end = lines[-1]
assert end["event"] == "end", f"the last line is not an end marker: {end}"
assert end["result"] == "ok", end
assert end["tasks"] == len(tasks), (end["tasks"], len(tasks))

# The second run's denominator comes from the FIRST run's history entry, which
# is the only reason a bar has a scale at all.
assert head["total_estimate"] == end["tasks"], \
    f"estimate {head['total_estimate']} did not match the previous run's {end['tasks']}"

# It names this machine's tasks and paths.
mode0600(os.path.join(d, "progress.jsonl"))

# history carries the count the next run will read.
hist = jsonl("history.jsonl")
assert hist[-1]["tasks"] == end["tasks"], hist[-1]
print(f"  ok  {len(tasks)} tasks streamed, replaced not appended, end marker present")
PYEOF

# The estimate is the largest task count among the last 5 completed (ok,
# non-partial) runs of the same mode: a failed or narrowed run is short, and a
# single outlier must not set the scale.
cs_py "$cs_pdir" <<'PYEOF'
import json
rows = [("apply", "ok", False, 900)]
rows += [("apply", "ok", False, n) for n in (100, 110, 120, 130, 140)]
rows += [("apply", "ok", True, 999), ("apply", "failed", False, 999), ("check", "ok", False, 777)]
with open(os.path.join(d, "estimate-history.jsonl"), "w") as f:
    for mode, result, partial, tasks in rows:
        f.write(json.dumps({"mode": mode, "result": result, "partial": partial, "tasks": tasks}) + "\n")
PYEOF
cs_run apply 0 prog-3 TENON_PROGRESS_FILE="$cs_pdir/progress-3.jsonl" \
    TENON_HISTORY_FILE="$cs_pdir/estimate-history.jsonl" TENON_LOG_FILE="$cs_pdir/x.log" \
    tests/manifest.yml -e "m=$cs_pdir/scratch"
cs_run upgrade 0 prog-4 TENON_PROGRESS_FILE="$cs_pdir/progress-4.jsonl" \
    TENON_HISTORY_FILE="$cs_pdir/estimate-history.jsonl" tests/manifest.yml -e "m=$cs_pdir/scratch"
cs_py "$cs_pdir" <<'PYEOF'
head = jsonl("progress-3.jsonl")[0]
assert head["total_estimate"] == 140, head
assert head["log"] == os.path.join(d, "x.log"), head
assert head["schema_version"] == 1, head
assert all(l["schema_version"] == 1 for l in jsonl("progress-3.jsonl")), "a progress line is unversioned"
assert jsonl("progress-4.jsonl")[0]["total_estimate"] is None, "a mode with no history got an estimate"
print("  ok  estimate: max of the last 5 completed runs of the mode, null without history; every line versioned")
PYEOF

# MAX_RECORDED had never executed: the run-state contract asserts
# `truncated is False` and nothing drove the other side. It matters on exactly
# the run nobody has watched — a first apply on a fresh machine, where a large
# loop changes everything at once.
echo "==> Run state truncation"
cs_tdir="$(mktemp -d "$TENON_TMP/truncation.XXXXXX")"
cs_tscratch="$(mktemp -d "$TENON_TMP/truncation-scratch.XXXXXX")"
cs_run apply 0 trunc-1 TENON_STATE_FILE="$cs_tdir/last-run.json" \
    TENON_MANIFEST_FILE="$cs_tdir/managed-paths.json" tests/truncation.yml -e "trunc_dir=$cs_tscratch"
cs_py "$cs_tdir" <<'PY'
s = load("last-run.json")
m = load("managed-paths.json")

assert s["truncated"] is True, "250 changes did not trip truncation"
assert len(s["changed"]) == 200, len(s["changed"])

# The whole point of the split. A drift report may be truncated — past 200
# entries the list is a sample and says so. An INVENTORY may not: a manifest
# that silently dropped paths would have collection treat live files as
# orphans, which is the one failure mode worth being paranoid about.
files = {e["path"] for e in m["files"]}
assert len(files) == 250, f"the manifest was capped at {len(files)}"
assert m["complete"] is True, m["complete"]
print("  ok  drift truncates and says so; the inventory does not")
PY
}

# Roles against pre-existing user state, and the rendered runner's scheduled path
# with git/ansible-pull stubbed. Output is captured and re-printed on failure.
section_roles() {
echo "==> Role robustness"
ANSIBLE_ROLES_PATH="$PWD/roles" run_quiet "" ansible-playbook tests/robustness.yml
echo "  ok  git includes survive, empty docker config, bad conditional default"
echo "==> Repositories role"
ANSIBLE_ROLES_PATH="$PWD/roles" run_quiet "" ansible-playbook tests/repositories.yml
echo "  ok  clone once, hook once, local work untouched, inactive skipped"
for ro_case in none empty bare list; do
    ro_dir="$(mktemp -d "$TENON_TMP/override.XXXXXX")"
    mkdir -p "$ro_dir/cfg"
    ANSIBLE_ROLES_PATH="$PWD/roles" run_quiet "repository override case '$ro_case' failed" \
        ansible-playbook tests/repositories-override.yml -e repo_case="$ro_case" -e repo_scratch="$ro_dir"
done
echo "  ok  override file wins only when it declares repositories (none, empty, bare key, list)"
echo "==> Logins and upgrade roles"
for t in logins upgrade; do
    ANSIBLE_ROLES_PATH="$PWD/roles" run_quiet "" ansible-playbook "tests/$t.yml"
done
lu_out="$RQ_OUT"
# The preview names Node only while the nvm capability is active: with it on in
# the preview run and in the apply run, off in the other two.
[[ "$(grep -c 'Node\.js lts' <<<"$lu_out")" == 2 ]] || {
    echo "ERROR: the upgrade preview must mention Node exactly when nvm is active" >&2
    printf '%s\n' "$lu_out" >&2
    exit 1
}
echo "  ok  logins detect/remedy gating, upgrade preview queries only managed packages"
echo "==> uv package manager"
ANSIBLE_ROLES_PATH="$PWD/roles" run_quiet "" ansible-playbook tests/uv.yml
echo "  ok  install once, reinstall a changed directory, no install under --check, upgrade skips directories"
}

section_runner() {
echo "==> Scheduled runner"
./tests/runner.sh

# The macOS failure report lives in local.yml, which no test plays. Lift the real
# task out and feed it fake failures from BOTH sources, so a variable the message
# uses but the task does not define (it happened) fails here rather than at the
# one moment a default is wrong.
echo "==> macOS defaults failure report"
mr_dir="$(mktemp -d "$TENON_TMP/macos-report.XXXXXX")"
yq '[.[0].post_tasks[] | select(.name == "Report macOS defaults that could not be applied")]' local.yml > "$mr_dir/task.yml"
yq -n '[{"hosts":"localhost","connection":"local","gather_facts":false,"vars":{
  "macos_defaults_results":{"results":[
    {"failed":true,"msg":"mismatch-A","item":{"domain":"dom1","key":"key1","type":"bool"}},
    {"failed":true,"msg":"mismatch-B","item":{"domain":"dom2","key":"key2","type":"int"}},
    {"failed":false,"item":{"domain":"fine","key":"fine","type":"int"}}]}},
  "tasks":[]}]' > "$mr_dir/pb.yml"
yq -i ".[0].tasks = load(\"$mr_dir/task.yml\")" "$mr_dir/pb.yml"
mr_out="$(ansible-playbook "$mr_dir/pb.yml" 2>&1 || true)"
for expect in "2 macOS default(s)" "dom1 key1 (declared bool): mismatch-A" "dom2 key2 (declared int): mismatch-B"; do
    [[ "$mr_out" == *"$expect"* ]] || {
        echo "ERROR: the macOS failure report is missing '$expect'" >&2
        printf '%s\n' "$mr_out" >&2
        exit 1
    }
done
[[ "$mr_out" != *"fine fine"* ]] || { echo "ERROR: a SUCCESSFUL default was reported as failed" >&2; exit 1; }
echo "  ok  both failure sources reported, successes not"

# Same lift for the cask report: the merged install loop registers one result
# that this task must still collect failures from.
echo "==> Cask failure report"
cr_dir="$(mktemp -d "$TENON_TMP/cask-report.XXXXXX")"
yq '[.[0].post_tasks[] | select(.name == "Report casks that could not be installed")]' local.yml > "$cr_dir/task.yml"
yq -n '[{"hosts":"localhost","connection":"local","gather_facts":false,"vars":{
  "packages_cask_results":{"results":[
    {"failed":true,"msg":"boom-A","item":"cask-bad-a"},
    {"failed":false,"item":"cask-fine"},
    {"failed":true,"msg":"boom-B","item":"cask-bad-b"}]}},
  "tasks":[]}]' > "$cr_dir/pb.yml"
yq -i ".[0].tasks = load(\"$cr_dir/task.yml\")" "$cr_dir/pb.yml"
cr_out="$(ansible-playbook "$cr_dir/pb.yml" 2>&1 || true)"
for expect in "2 cask(s) could not be installed" "cask-bad-a: boom-A" "cask-bad-b: boom-B"; do
    [[ "$cr_out" == *"$expect"* ]] || {
        echo "ERROR: the cask failure report is missing '$expect'" >&2
        printf '%s\n' "$cr_out" >&2
        exit 1
    }
done
[[ "$cr_out" != *"cask-fine:"* ]] || { echo "ERROR: a SUCCESSFUL cask was reported as failed" >&2; exit 1; }
echo "  ok  failed casks collected and reported, successes not"
}

# `result` was derived from a stats key Ansible does not emit ("failed" rather
# than "failures"), so every failed run reported itself as ok. `complete` is
# derived from the same total, which would have authorised collection after a
# run that never finished.
section_negative() {
echo "==> Failure is reported as failure"
cs_fdir="$(mktemp -d "$TENON_TMP/failure.XXXXXX")"
cs_fscratch="$(mktemp -d "$TENON_TMP/failure-scratch.XXXXXX")"
if cs_run apply 0 fail-1 TENON_STATE_FILE="$cs_fdir/last-run.json" \
    TENON_MANIFEST_FILE="$cs_fdir/managed-paths.json" TENON_HISTORY_FILE="$cs_fdir/history.jsonl" \
    tests/failure.yml -e "f=$cs_fscratch" >/dev/null 2>&1; then
    echo "ERROR: tests/failure.yml was expected to fail and did not" >&2
    exit 1
fi
cs_py "$cs_fdir" <<'PYEOF'
s = load("last-run.json")
h = jsonl("history.jsonl")

assert s["result"] == "failed", f"a failed run reported result={s['result']!r}"
assert s["totals"]["failed"] == 1, s["totals"]
assert len(s["failed"]) == 1, s["failed"]
assert h[-1]["result"] == "failed", h[-1]
assert h[-1]["failed"] == 1, h[-1]

# A failed run writes NO manifest. The task after the failure never ran, so its
# path would be missing from the inventory — and the next run would then report
# a file the machine still manages as an orphan. Both the run summary and the
# history still record the failure; only the inventory abstains.
assert not os.path.exists(os.path.join(d, "managed-paths.json")), \
    "a failed run wrote a manifest"
print("  ok  failed runs say so, and write no inventory at all")
PYEOF

# A state file that cannot be written must not turn a failed run into an ok one:
# history and the end marker are derived from the same totals.
: > "$cs_fdir/blocker"
if cs_run apply 0 fail-2 TENON_STATE_FILE="$cs_fdir/blocker/last-run.json" \
    TENON_HISTORY_FILE="$cs_fdir/history.jsonl" tests/failure.yml -e "f=$cs_fscratch" >/dev/null 2>&1; then
    echo "ERROR: tests/failure.yml was expected to fail and did not" >&2
    exit 1
fi
cs_py "$cs_fdir" <<'PYEOF'
h = jsonl("history.jsonl")
assert h[-1].get("run_id") == "fail-2", h[-1]
assert h[-1]["result"] == "failed" and h[-1]["failed"] == 1, \
    f"an unwritable state file hid a failed run: {h[-1]}"
print("  ok  an unwritable state file does not hide a failed run")
PYEOF

# A guard whose expression always evaluates false looks exactly like a passing
# suite. Assert the run FAILS, and for the right reason.
echo "==> Layer contract (negative paths)"
expect_layer_failure() {
    local case="$1" expect="$2" machine="${3:-machine.yml}" out
    out="$(ANSIBLE_ROLES_PATH="$PWD/roles" ansible-playbook tests/negative.yml \
        -e tenon_layer_cache="$PWD/tests/fixtures/negative/$case/layers_cache" \
        -e tenon_machine_file="$PWD/tests/fixtures/negative/${machine}" 2>&1)" && {
        echo "ERROR: negative case '$case' was ACCEPTED — the guard is not enforcing" >&2
        return 1
    }
    if ! grep -q "$expect" <<<"$out"; then
        echo "ERROR: negative case '$case' failed, but not for the expected reason" >&2
        echo "       expected to find: $expect" >&2
        return 1
    fi
    echo "  ok  $case rejected"
}
expect_layer_failure reserved "defines reserved key"
expect_layer_failure schema "requires schema_version 99"
expect_layer_failure schema-old "requires schema_version 1"
# An explicit null is no schema_version, not a default of 1.
expect_layer_failure schema-null "non-integer schema_version"
# Reserved by PREFIX, not by name: the engine's scheduled jobs read these keys.
expect_layer_failure drift-prefix "defines reserved key"
# Ansible's execution controls are reserved as a NAMESPACE. Enumerating five of
# them left ansible_become_password and ansible_ssh_common_args reachable.
expect_layer_failure ansible-prefix "defines reserved key"
expect_layer_failure cs-prefix "defines reserved key"
# Must fail ATTRIBUTED to the layer: a mis-shaped `capabilities:` key aborts
# pre_tasks, which every entry point runs.
expect_layer_failure capabilities "malformed capabilities.yml"
# The registry is built by tenon_machine.py, whose errors must still stop the play and name layer, file or id.
expect_layer_failure capabilities-yaml "Layer 'bad' has an invalid capabilities.yml"
expect_layer_failure vars-yaml "Layer 'bad' has an invalid vars.yml"
expect_layer_failure capabilities-requires "capability ''multi'': requires must be an id"
expect_layer_failure capabilities-platforms "capability ''scalar'': platforms must be a list"

# A marker default with gh logged out is empty, so the validate assert names the question instead of an undefined variable.
expect_layer_failure github-marker "Answer '' for question 'git-name' does not match"

# A question's `set:` payload lands in play scope exactly as a layer var does,
# so it is an escalation path AROUND the reserved-key guard unless it clears the
# same one. Assert a layer cannot reach the orchestrator's own repo URL through
# a question.
expect_layer_failure question "question setting reserved key"

# The machine tier widens what a QUESTION may set. It must not widen what a
# layer var may set, or the tier becomes a hole rather than a door.
expect_layer_failure machine-tier "defines reserved key"

# A malformed machine declaration must abort, not continue with defaults.
expect_layer_failure malformed-machine "YAML parsing failed" malformed-machine/machine.yml
}

# A pinned layer must stay put while origin moves, and unpinning must return it
# to the branch. Real local repos, no network. Captured, never piped into grep -q.
section_layers() {
echo "==> Layer sync (pinned ref)"
_pd="$(mktemp -d "$TENON_TMP/pin.XXXXXX")"
git init -q -b main "$_pd/src"
printf 'name: pinme\nschema_version: 3\n' > "$_pd/src/layer.yml"
echo one > "$_pd/src/marker"
git -C "$_pd/src" add -A
git -C "$_pd/src" -c user.email=t@t -c user.name=t commit -qm one
git -C "$_pd/src" tag v1
_pd_sha="$(git -C "$_pd/src" rev-parse HEAD)"
pin_manifest() { printf 'layers:\n  - name: pinme\n    repo: "%s"\n    priority: 10\n%b' "$_pd/src" "${1:-}" > "$_pd/m.yml"; }
pin_sync() { ./scripts/tenon-layers sync --manifest "$_pd/m.yml" --cache "$_pd/cache" 2>&1; }
# For the cases that must succeed: show why when they do not.
pin_ok() { pin_out="$(pin_sync)" || { echo "ERROR: pinned sync failed: $pin_out" >&2; exit 1; }; }
pin_manifest '    ref: v1\n'; pin_ok
echo two > "$_pd/src/marker"
git -C "$_pd/src" -c user.email=t@t -c user.name=t commit -qam two
pin_ok
[[ "$(cat "$_pd/cache/pinme/marker")" == one ]] || { echo "ERROR: a tag-pinned layer moved with origin" >&2; exit 1; }
pin_manifest "    ref: $_pd_sha\n"; pin_ok
[[ "$(cat "$_pd/cache/pinme/marker")" == one ]] || { echo "ERROR: a sha-pinned layer moved with origin" >&2; exit 1; }
pin_manifest ''; pin_ok
[[ "$(cat "$_pd/cache/pinme/marker")" == two ]] || { echo "ERROR: unpinning did not return the layer to the branch" >&2; exit 1; }
pin_manifest '    ref: v1\n'; pin_ok
[[ "$(cat "$_pd/cache/pinme/marker")" == one ]] || { echo "ERROR: re-pinning a followed layer did not take" >&2; exit 1; }
pin_manifest '    ref: "--upload-pack=x"\n'
pin_out="$(pin_sync)" && { echo "ERROR: a ref starting with '-' was ACCEPTED" >&2; exit 1; }
[[ "$pin_out" == *"is invalid"* ]] || { echo "ERROR: bad ref rejected for the wrong reason: $pin_out" >&2; exit 1; }
pin_manifest '    ref: no-such-tag\n'
pin_out="$(pin_sync)" && { echo "ERROR: an unknown ref was ACCEPTED" >&2; exit 1; }
[[ "$pin_out" == *"could not fetch ref"* ]] || { echo "ERROR: unknown ref failed for the wrong reason: $pin_out" >&2; exit 1; }
echo "  ok  tag and sha pins hold, unpin follows the branch, bad refs rejected"

# Cross-references (capability, question and preset ids) fail silently when wrong; the linter makes them loud.
# `lint --machine`: an unknown selected id is an error, a known one is not.
echo "==> Layer lint (machine selections)"
lm_out="$(./scripts/tenon-layers lint --cache tests/fixtures/layers_cache \
    --machine tests/fixtures/machine.yml 2>&1)" && {
    echo "ERROR: lint --machine accepted the fixture's ghost" >&2
    exit 1
}
[[ "$lm_out" == *"selected_capabilities names 'ghost'"* && "$lm_out" != *"names 'nvm'"* ]] || {
    echo "ERROR: lint --machine reported the wrong ids: $lm_out" >&2
    exit 1
}
echo "  ok  unknown selection rejected, known ones accepted"

# A manifest repo URL starting with '-' would be parsed by `git clone` as an
# option. Reject it before any git call; capture the output (no pipe into grep -q).
echo "==> Layer sync (hostile manifest repo)"
_hm="$(mktemp -d "$TENON_TMP/hostile.XXXXXX")"
printf 'layers:\n  - name: evil\n    repo: "--upload-pack=touch %s/pwned"\n    priority: 10\n' "$_hm" > "$_hm/manifest.yml"
sync_out="$(./scripts/tenon-layers sync --manifest "$_hm/manifest.yml" --cache "$_hm/cache" 2>&1)" && {
    echo "ERROR: a manifest repo starting with '-' was ACCEPTED" >&2
    exit 1
}
[[ "$sync_out" == *"must not start with '-'"* ]] && [[ ! -e "$_hm/pwned" ]] || {
    echo "ERROR: hostile manifest repo rejected for the wrong reason: $sync_out" >&2
    exit 1
}
echo "  ok  repo URL starting with '-' rejected"

echo "==> Layer lint (reference layer)"
./scripts/tenon-layers lint --layer examples/example-layer

# ...and it has to actually reject. Same standard as the negative layer contract
# cases: a linter that cannot fail looks exactly like a clean layer.
echo "==> Layer lint (negative)"
lint_out="$(./scripts/tenon-layers lint --cache "$PWD/tests/fixtures/lint" 2>&1)" && {
    echo "ERROR: the broken lint fixture was ACCEPTED — the linter is not enforcing" >&2
    exit 1
}
for expect in \
    "Layer 'oldschema' requires schema_version 1, but this orchestrator supports 3" \
    "capability id declared twice" \
    "capability requires 'nonexistent'" \
    "capability 'oldshape' uses removed key 'type:'" \
    "capability 'oldshape' packages: must be a mapping" \
    "capability 'oldtap' uses removed key 'tap:'" \
    "capability 'badmgr' packages: key 'apt' must be one of" \
    "capability 'baduv' packages: uv spec 'ruff==0.5' must be a bare PyPI name" \
    "vars.yml sets 'homebrew_baseline_formulae', which no role reads" \
    "vars.yml sets 'upgrade_casks_exclude', which no role reads" \
    "vars.yml sets 'upgrade_casks_greedy', which no role reads" \
    "vars.yml sets 'packages_pacman_baseline', which no role reads" \
    "vars.yml sets 'packages_aur_baseline', which no role reads" \
    "vars.yml sets 'packages_flatpak_baseline', which no role reads" \
    "vars/Darwn.yml names no platform" \
    "preset selects capability 'does-not-exist'" \
    "preset answers question 'no-such-question'" \
    "question implies capability 'ghost-capability'" \
    "has a config: entry missing src: or dest:" \
    "config: uses mode:" \
    "config: has a non-boolean executable:" \
    "config: has a platform: that is not Darwin or Linux" \
    "shell_config_files key 'no-such-shell-file' matches no files/" \
    "config src 'no-such-config-file' matches no files/" \
    "capability 'deadreq' is offerable on no platform" \
    "preset selects capability 'deadreq', which is offerable on no platform" \
    "capability 'badplatforms' platforms: must be a non-empty list" \
    "requires cycle: cyc-a -> cyc-b -> cyc-a" \
    "question 'yesno' value yes is unquoted" \
    "question 'yesno' value 1.50 is unquoted" \
    "question 'yesno' value 012 is unquoted" \
    "question 'yesno' value 1_000 is unquoted" \
    "question 'yesno' value 1:30 is unquoted"
do
    if ! grep -qF "$expect" <<<"$lint_out"; then
        echo "ERROR: linter did not report: $expect" >&2
        exit 1
    fi
done
echo "  ok  all 31 broken references rejected"
for unflagged in "value no is unquoted" "value 2.50 is unquoted" "value fine is unquoted" "value 42 is unquoted" "value 010 is unquoted"; do
    if grep -qF "$unflagged" <<<"$lint_out"; then
        echo "ERROR: the linter flagged a quoted or plain string: $unflagged" >&2
        exit 1
    fi
done
echo "  ok  only unquoted bool-like and float-like question values are flagged"

# One malformed file is one error, not one per projection read from it.
malformed_count="$(grep -cF "malformed/capabilities.yml is not valid YAML" <<<"$lint_out" || true)"
if [[ "$malformed_count" -ne 1 ]]; then
    echo "ERROR: malformed capabilities.yml reported $malformed_count times, expected 1" >&2
    exit 1
fi
echo "  ok  malformed YAML reported once"

# Layer order comes from machine.yml: the higher layer's declaration of an id replaces the lower one's,
# platforms included, and an override without `override: true` is an error.
order_out="$(./scripts/tenon-layers lint --cache "$PWD/tests/fixtures/lint-order/cache" --machine tests/fixtures/lint-order/machine.yml 2>&1)" && {
    echo "ERROR: lint accepted a capability that its winning layer leaves offerable nowhere" >&2
    exit 1
}
for expect in \
    "capability 'y' is offerable on no platform" \
    "capability 'x' from low is overridden by high" \
    "question 'q' from low is overridden by high"
do
    [[ "$order_out" == *"$expect"* ]] || { echo "ERROR: ordered lint did not report: $expect: $order_out" >&2; exit 1; }
done
unordered_out="$(./scripts/tenon-layers lint --cache "$PWD/tests/fixtures/lint-order/cache" 2>&1)" || true
[[ "$unordered_out" == *"layer order is unknown"* && "$unordered_out" != *"is overridden by"* && "$unordered_out" != *"offerable on no platform"* ]] \
    || { echo "ERROR: lint without --machine did not say the order is unknown, noted overrides, or judged an ambiguous id's platforms: $unordered_out" >&2; exit 1; }
echo "  ok  machine.yml orders the layers: winner's platforms, override errors; without it the order is reported unknown and shared ids skip the platform check"

# `tenon explain` and the override report read what the merge recorded, here from the three merge-pin layers.
pin_explain() {
    "$TENON_PY" scripts/tenon_machine.py explain "$1" --manifest tests/fixtures/merge-pin/machine.yml \
        --cache tests/fixtures/merge-pin/layers_cache --layers-script unused --schema-version 3 --platform Darwin --homebrew-prefix /unused "${@:2}"
}
for expect in \
    "cap-a|capability 'cap-a'|* mid  capabilities.yml  override|low  capabilities.yml  set" \
    "pin-choice|question 'pin-choice'|* high  questions.yml  override|low  questions.yml  set" \
    "pin_scalar|var 'pin_scalar' = \"high\"|* high  vars.yml  override|mid  vars.yml  override|low  vars.yml  set" \
    "git_global_gitignore_entries|var 'git_global_gitignore_entries'|* high  vars/Darwin.yml  append|high  vars.yml  append|mid  vars.yml  append|low  vars.yml  set" \
    "file:promoted.conf|file 'file:promoted.conf'|* high  files/promoted.conf  override|low  templates/promoted.conf.j2  set" \
    "snippet:10-shared.zsh|snippet 'snippet:10-shared.zsh'|* high  files/shell/10-shared.zsh  override|low  files/shell/10-shared.zsh  set"
do
    explain_key="${expect%%|*}"
    explain_out="$(pin_explain "$explain_key")"
    while IFS= read -r part; do
        [[ "$explain_out" == *"$part"* ]] || { echo "ERROR: explain $explain_key did not show '$part': $explain_out" >&2; exit 1; }
    done < <(tr '|' '\n' <<<"${expect#*|}")
done
"$TENON_PY" - "$(pin_explain pin_scalar --json)" <<'PY'
import json, sys
document = json.loads(sys.argv[1])
assert document["schema"] == 1 and document["key"] == "pin_scalar", document
(match,) = document["matches"]
assert match["kind"] == "var" and match["value"] == "high", match
assert [(d["layer"], d["file"], d["action"], d["value"]) for d in match["definitions"]] == [
    ("high", "vars.yml", "override", "high"), ("mid", "vars.yml", "override", "mid"), ("low", "vars.yml", "set", "low")], match
PY
explain_out="$(pin_explain no-such-key 2>&1)" && { echo "ERROR: explain accepted an unknown key" >&2; exit 1; } || explain_rc=$?
[[ "$explain_rc" -eq 64 && "$explain_out" == *"nothing named 'no-such-key'"* ]] \
    || { echo "ERROR: explain of an unknown key exited $explain_rc: $explain_out" >&2; exit 1; }
echo "  ok  explain shows the winner and each overridden definition (capability, question, scalar and list var; --json; unknown key exits 64)"

pin_lint_out="$("$TENON_PY" scripts/tenon_machine.py lint --cache tests/fixtures/merge-pin/layers_cache \
    --machine tests/fixtures/merge-pin/machine.yml --schema-version 3 2>&1 || true)"
[[ "$pin_lint_out" == *"warn:  var 'pin_scalar' from low, mid is overridden by high"* ]] \
    || { echo "ERROR: lint did not warn about the scalar override: $pin_lint_out" >&2; exit 1; }
[[ "$pin_lint_out" != *"var 'git_global_gitignore_entries'"* && "$pin_lint_out" != *"same priority"* && "$pin_lint_out" != *"without override: true"* && "$pin_lint_out" != *"no lower layer"* ]] \
    || { echo "ERROR: lint warned about a set var, found a same-priority conflict or an override problem in merge-pin: $pin_lint_out" >&2; exit 1; }
for dated in dated_var:2026-01-31 stamped_var:"2026-01-31 10:20:30"; do
    dated_out="$("$TENON_PY" scripts/tenon_machine.py explain "${dated%%:*}" --json --manifest tests/fixtures/lint-conflict/machine.yml \
        --cache tests/fixtures/lint-conflict/cache --layers-script unused --schema-version 3 --platform Darwin --homebrew-prefix /unused 2>&1)" \
        && [[ "$dated_out" == *"\"value\": \"${dated#*:}\""* ]] \
        || { echo "ERROR: explain --json failed on a YAML date or datetime var: $dated_out" >&2; exit 1; }
done
conflict_out="$("$TENON_PY" scripts/tenon_machine.py lint --cache tests/fixtures/lint-conflict/cache \
    --machine tests/fixtures/lint-conflict/machine.yml --schema-version 3 2>&1)" && {
    echo "ERROR: lint accepted two layers of one priority defining a capability and a var differently" >&2
    exit 1
}
for expect in \
    "capability 'clash' is defined differently at the same priority by first (capabilities.yml) and second (capabilities.yml)" \
    "var 'clash_var' is defined differently at the same priority by first (vars.yml) and second (vars.yml)"
do
    [[ "$conflict_out" == *"$expect"* ]] || { echo "ERROR: lint did not report: $expect: $conflict_out" >&2; exit 1; }
done
[[ "$conflict_out" != *"question 'same' is defined differently"* ]] \
    || { echo "ERROR: lint reported an identical duplicate as a conflict: $conflict_out" >&2; exit 1; }
echo "  ok  an override of an id without override: true is an error; overrides of scalar vars warn; a same-priority conflict is an error naming both layers and files, an identical duplicate is not"

# An explicit null or false schema_version is refused, by lint and by the sync check alike.
for version in null false '"3"'; do
    layer_dir="$(mktemp -d "$TENON_TMP/schema.XXXXXX")"
    printf 'name: sv\nschema_version: %s\n' "$version" > "$layer_dir/layer.yml"
    check_out="$("$TENON_PY" scripts/tenon_machine.py check-layer sv "$layer_dir" --schema-version 3 2>&1)" && {
        echo "ERROR: check-layer accepted schema_version: $version" >&2
        exit 1
    }
    lint_sv_out="$(./scripts/tenon-layers lint --layer "$layer_dir" 2>&1)" && {
        echo "ERROR: lint accepted schema_version: $version" >&2
        exit 1
    }
    [[ "$check_out" == *"non-integer schema_version: '$version'"* && "$lint_sv_out" == *"non-integer schema_version: '$version'"* ]] \
        || { echo "ERROR: schema_version: $version rejected for the wrong reason: $check_out / $lint_sv_out" >&2; exit 1; }
done
echo "  ok  an explicit null or false schema_version is rejected"

# A malformed `requires` or `platforms` is a lint error naming the capability, never a traceback.
shape_out="$(./scripts/tenon-layers lint --layer "$PWD/tests/fixtures/lint-shape" 2>&1)" && {
    echo "ERROR: lint accepted a list requires and a scalar platforms" >&2
    exit 1
}
[[ "$shape_out" == *"capability 'multi' requires: must be a single capability id"* \
    && "$shape_out" == *"capability 'scalar' platforms: must be a non-empty list"* && "$shape_out" != *Traceback* ]] \
    || { echo "ERROR: malformed requires/platforms reported wrongly: $shape_out" >&2; exit 1; }
echo "  ok  malformed requires and platforms are reported by lint"
}

# The highest supported layer schema_version is stated in three places that
# cannot import from each other: bootstrap.sh runs before the runtime exists,
# and the sync helper is deployed standalone. Duplication
# is therefore forced — but disagreement is not. A bump that updates only one
# would let bootstrap accept a layer the engine then rejects, on a fresh machine,
# mid-provision. Assert them equal instead of documenting that they should be.
section_agreement() {
echo "==> Schema version agreement"
sv_bootstrap="$(sed -n 's/^SCHEMA_VERSION_MAX=\([0-9]*\)$/\1/p' bootstrap.sh)"
sv_playbook="$(yq -r '.[0].vars.tenon_schema_version' local.yml)"
sv_sync="$(sed -n 's/.*schema_version_max=\([0-9]*\)$/\1/p' scripts/tenon-layers)"
if [[ -z "$sv_bootstrap" || -z "$sv_playbook" || -z "$sv_sync" ]]; then
    echo "ERROR: could not read the schema version from all three sources" >&2
    echo "       bootstrap.sh='$sv_bootstrap' local.yml='$sv_playbook' sync='$sv_sync'" >&2
    exit 1
fi
# Not the "always true" pattern SC2055 targets: this compares ONE variable
# against TWO others, so it is false exactly when all three agree.
# shellcheck disable=SC2055
if [[ "$sv_bootstrap" != "$sv_playbook" || "$sv_bootstrap" != "$sv_sync" ]]; then
    echo "ERROR: schema version disagreement" >&2
    echo "       bootstrap.sh SCHEMA_VERSION_MAX      = $sv_bootstrap" >&2
    echo "       local.yml tenon_schema_version = $sv_playbook" >&2
    echo "       scripts/tenon-layers default = $sv_sync" >&2
    exit 1
fi
echo "  ok  all three agree on schema_version $sv_bootstrap"

# bootstrap.sh clones the orchestrator before the playbook has ever run, so it
# cannot read the play var. If the two spellings drift, bootstrap clones into one
# directory and every subsequent run re-clones into another — which looks like a
# slow first run, not like a bug, so nothing would ever report it.
echo "==> Pull directory agreement"
# shellcheck disable=SC2016  # $HOME is matched literally in the source line, not expanded
pull_bootstrap="$(sed -n 's|^PULL_DIR="\$HOME/\(.*\)"$|\1|p' bootstrap.sh)"
pull_playbook="$(yq -r '.[0].vars.tenon_pull_dir' local.yml \
    | sed 's|^{{ home_dir }}/||')"
if [[ -z "$pull_bootstrap" || -z "$pull_playbook" ]]; then
    echo "ERROR: could not read the pull directory from both sources" >&2
    echo "       bootstrap.sh='$pull_bootstrap' local.yml='$pull_playbook'" >&2
    exit 1
fi
if [[ "$pull_bootstrap" != "$pull_playbook" ]]; then
    echo "ERROR: pull directory disagreement" >&2
    echo "       bootstrap.sh PULL_DIR                 = \$HOME/$pull_bootstrap" >&2
    echo "       local.yml tenon_pull_dir     = {{ home_dir }}/$pull_playbook" >&2
    exit 1
fi
echo "  ok  bootstrap.sh and local.yml agree on ~/$pull_bootstrap"

# Same reason for the data directory: bootstrap spells it per subdirectory.
echo "==> Data directory agreement"
data_playbook="$(yq -r '.[0].vars.tenon_data_dir' local.yml | sed 's|^{{ home_dir }}/||')"
for v in LAYER_CACHE RUNTIME_DIR BACKUP_REPO_DIR; do
    # shellcheck disable=SC2016  # $HOME is matched literally in the source line
    d="$(sed -n "s|^${v}=\"\\\$HOME/\(.*\)/[a-z]*\"\$|\1|p" bootstrap.sh)"
    if [[ -z "$data_playbook" || "$d" != "$data_playbook" ]]; then
        echo "ERROR: $v in bootstrap.sh ('$d') disagrees with tenon_data_dir ('$data_playbook')" >&2
        exit 1
    fi
done
echo "  ok  bootstrap.sh and local.yml agree on ~/$data_playbook"

# A re-bootstrap takes the lock the runner takes: same file, same snippet. The runner
# is rendered from a template and bootstrap runs before it exists, so the snippet is
# written twice.
echo "==> Run lock agreement"
state_playbook="$(yq -r '.[0].vars.tenon_state_dir' local.yml | sed 's|^{{ home_dir }}/||')"
# shellcheck disable=SC2016  # $HOME is matched literally in the source line
state_bootstrap="$(sed -n 's|^STATE_DIR="\$HOME/\(.*\)"$|\1|p' bootstrap.sh)"
if [[ -z "$state_playbook" || "$state_bootstrap" != "$state_playbook" ]]; then
    echo "ERROR: STATE_DIR in bootstrap.sh ('$state_bootstrap') disagrees with tenon_state_dir ('$state_playbook')" >&2
    exit 1
fi
lock_bootstrap="$(sed -n "/^LOCK_TAKE='/,/'\$/p" bootstrap.sh)"
lock_runner="$(sed -n "/^LOCK_TAKE='/,/'\$/p" roles/drift_correction/templates/tenon.j2)"
if [[ -z "$lock_bootstrap" || "$lock_bootstrap" != "$lock_runner" ]]; then
    echo "ERROR: LOCK_TAKE differs between bootstrap.sh and roles/drift_correction/templates/tenon.j2" >&2
    exit 1
fi
# shellcheck disable=SC2016  # $STATE_DIR is matched literally in the source line
if ! grep -q '^LOCK_FILE="\$STATE_DIR/run.lock"$' bootstrap.sh; then
    echo "ERROR: bootstrap.sh does not lock \$STATE_DIR/run.lock, the runner's lock file" >&2
    exit 1
fi
echo "  ok  bootstrap.sh and the runner take the same lock the same way"

# Every git network call bootstrap makes, or makes through the scripts it runs, uses
# the one exported GIT_SSH_COMMAND, whose ControlPath=none keeps an ssh master from
# inheriting the run lock. A call that sets its own ssh command would bypass it.
echo "==> Git ssh command coverage"
if ! grep -qE '^export GIT_SSH_COMMAND=".*-o ControlPath=none' bootstrap.sh; then
    echo "ERROR: bootstrap.sh does not export a top-level GIT_SSH_COMMAND with ControlPath=none" >&2
    exit 1
fi
git_net="$(grep -nE '\bgit( -C [^ ]+)? (clone|fetch|pull|push|ls-remote)\b' bootstrap.sh scripts/tenon-layers scripts/tenon-machine || true)"
if [[ -z "$git_net" ]]; then
    echo "ERROR: no git network call found in bootstrap.sh and its scripts; this check is stale" >&2
    exit 1
fi
git_override="$(grep -nE 'GIT_SSH=|core\.sshCommand|GIT_SSH_COMMAND=' bootstrap.sh scripts/tenon-layers scripts/tenon-machine scripts/tenon_machine.py | grep -v '^bootstrap.sh:[0-9]*:export GIT_SSH_COMMAND=' || true)"
if [[ -n "$git_override" ]]; then
    echo "ERROR: something sets its own ssh command, bypassing ControlPath=none:" >&2
    printf '%s\n' "$git_override" >&2
    exit 1
fi
echo "  ok  $(grep -c . <<<"$git_net") git network calls, all under the exported GIT_SSH_COMMAND"

# bootstrap.sh expands {{ homebrew_prefix }} in adopt_if_present before any
# profile can be read, so it keeps a copy per platform.
echo "==> Homebrew prefix agreement"
for platform in Darwin Linux; do
    hp_profile="$(yq -r '.tenon_platform.homebrew_prefix' "roles/core/vars/platform/$platform.yml")"
    if [[ "$(sed -n 's/^    HOMEBREW_PREFIX="\(.*\)"$/\1/p' bootstrap.sh)" != *"$hp_profile"* ]]; then
        echo "ERROR: bootstrap.sh has no HOMEBREW_PREFIX=\"$hp_profile\" for $platform" >&2
        exit 1
    fi
done
echo "  ok  bootstrap.sh and the platform profiles agree"
}

# A gate, not an advisory: .ansible-lint waives the two rules that contradict
# this architecture, so any finding is real. Missing ansible-lint is a FAILURE —
# a fresh machine is where the tool is absent and where "passed" must mean it.
section_ansible_lint() {
echo "==> ansible-lint"
if ! command -v ansible-lint >/dev/null 2>&1; then
    echo "ERROR: ansible-lint is not installed, so this gate cannot run." >&2
    echo "       Install it:  brew install ansible-lint" >&2
    echo "       (it is also the 'ansible-lint' capability in the public layer)" >&2
    exit 1
fi
# Runs with the caller's PATH: ansible-lint imports its own ansible-core and
# refuses to run when the runtime's ansible CLI on PATH is a different version.
PATH="$ORIGINAL_PATH" ansible-lint -q
echo "  ok  no findings"
}

for section in "${selected[@]}"; do
    run_section "$section"
done

echo "Checks passed"
