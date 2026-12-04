#!/bin/bash
# The command the `cli`-tagged play renders must work on a machine that has only the
# command: no machine.yml and no layer cache (what bootstrap --events leaves behind). The
# play is run for real into a scratch HOME, then the commands the UI uses before
# anything exists are run through the deployed command. Needs the runtime's Python in
# $TENON_PY and yq. Nothing outside the scratch directory is touched.
set -euo pipefail
cd "$(dirname "$0")/.."
PY="${TENON_PY:?TENON_PY must name the runtime python}"
export PYTHONDONTWRITEBYTECODE=1

T="$(mktemp -d)"
trap 'rm -rf -- "$T"' EXIT
fail() { echo "ERROR: $*" >&2; exit 1; }

H="$T/home"
REAL_HOME="$HOME"
MACHINE="$H/.config/tenon/machine.yml"
CACHE="$H/.local/share/tenon/layers"
mkdir -p "$H/.local/share/tenon/runtime/tools/ansible-core/bin"
printf '#!/bin/bash\nexec "%s" "$@"\n' "$PY" > "$H/.local/share/tenon/runtime/tools/ansible-core/bin/python"
chmod +x "$H/.local/share/tenon/runtime/tools/ansible-core/bin/python"

git init -q -b main "$T/layer-src"
printf 'name: lay\nschema_version: 2\n' > "$T/layer-src/layer.yml"
printf 'capabilities:\n  - {id: cap-a, desc: A, platforms: [Darwin, Linux]}\n' > "$T/layer-src/capabilities.yml"
printf 'questions:\n  - id: editor\n    type: select\n    desc: Editor\n    default: vim\n    options: [{value: vim}, {value: zed}]\n' > "$T/layer-src/questions.yml"
printf 'presets:\n  - {id: starter, desc: Starter, capabilities: [cap-a], answers: {editor: zed}}\n' > "$T/layer-src/presets.yml"
git -C "$T/layer-src" add -A
git -C "$T/layer-src" -c user.email=t@t -c user.name=t commit -qm layer
git clone -q --bare "$T/layer-src" "$T/layer.git"

echo "==> cli-tagged play with no machine.yml and no layer cache"
HOME="$H" ANSIBLE_COLLECTIONS_PATH="$REAL_HOME/.ansible/collections:$PWD/.ansible/collections" ansible-playbook local.yml --tags cli \
    -e "tenon_machine_file=$MACHINE" -e "tenon_layer_cache=$CACHE" \
    -e tenon_repo_url=git@example.invalid:o/tenon.git -e tenon_repo_branch=main > "$T/play.log" 2>&1 \
    || { cat "$T/play.log" >&2; fail "the cli-tagged play failed without a machine.yml"; }
[[ -x "$H/.local/bin/tenon" ]] || fail "the play rendered no tenon command"
[[ -f "$H/.local/bin/tenon_runstate.py" ]] || fail "the play deployed no tenon_runstate.py for the read-only commands"
[[ ! -e "$MACHINE" && ! -e "$CACHE" ]] || fail "the cli-tagged play created machine.yml or the layer cache"
PLATFORM_DIR="$H/.local/share/tenon/platform"
[[ "$(stat -f %Lp "$PLATFORM_DIR" 2>/dev/null || stat -c %a "$PLATFORM_DIR")" == 755 ]] || fail "$PLATFORM_DIR is not mode 0755"
for profile in roles/core/vars/platform/*.yml; do
    deployed="$PLATFORM_DIR/$(basename "$profile")"
    [[ "$(stat -f %Lp "$deployed" 2>/dev/null || stat -c %a "$deployed")" == 644 ]] || fail "$deployed is missing or not mode 0644"
    cmp -s "$profile" "$deployed" || fail "$deployed differs from $profile"
done
[[ ! -e "$H/.local/bin/tenon-platform" ]] || fail "profiles were deployed onto PATH"
echo "  ok  the play deploys the command and the platform profiles (0755/0644) and creates neither machine.yml nor a layer cache"

tn() { HOME="$H" "$H/.local/bin/tenon" "$@"; }
# expect_rc WANT CMD...: the exit code, with the combined output left in $out.
expect_rc() {
    local want="$1" rc=0
    shift
    out="$(tn "$@" 2>&1)" || rc=$?
    [[ "$rc" == "$want" ]] || fail "expected exit $want, got $rc from: tenon $* -> $out"
}
field() { printf '%s' "$out" | yq -p json -r "$1"; }

echo "==> the command before any layer exists"
expect_rc 0 status --json
[[ "$(field '.schema')|$(field '.current_run')" == "1|null" ]] || fail "status --json on an empty machine: $out"
expect_rc 0 questions --json
[[ "$(field '.schema')|$(field '.questions | length')" == "1|0" ]] || fail "questions --json with no layers: $out"
expect_rc 0 presets --json
[[ "$(field '.schema')|$(field '.presets | length')" == "1|0" ]] || fail "presets --json with no layers: $out"
expect_rc 0 layers list --json
[[ "$(field '.layers | length')" == 0 && ! -e "$MACHINE" ]] || fail "layers list --json with no machine.yml: $out"
echo "  ok  status, questions, presets and layers list answer with no machine.yml and no layer cache, and write nothing"

expect_rc 0 status
[[ "$out" == "No run recorded yet. Run \`tenon check\` to populate it." ]] || fail "status on an empty machine: $out"
expect_rc 0 version --json
[[ "$(field '.schema')|$(field '.engine.branch')|$(field '.runtime.behind')|$(field '.layer_schema_version')" == "1|main|null|2" ]] || fail "version --json before any checkout: $out"
expect_rc 0 version
[[ "$out" == *"Layer schema: 2"* ]] || fail "version on an empty machine: $out"
expect_rc 0 history --json
[[ "$(field '.schema')|$(field '.entries | length')" == "1|0" ]] || fail "history --json on an empty machine: $out"
expect_rc 0 progress --json
[[ "$(field '.schema')|$(field '.current_run')|$(field '.head')|$(field '.last')" == "1|null|null|null" ]] || fail "progress --json on an empty machine: $out"
expect_rc 0 log --list --json
[[ "$(field '.schema')|$(field '.logs | length')" == "1|0" ]] || fail "log --list --json on an empty machine: $out"
echo "  ok  status, version, history, progress and log answer on a fresh install"

expect_rc 0 layers add lay "$T/layer.git" --json
[[ "$(field '.layer.name')|$(field '.layer.synced')" == "lay|true" && -f "$MACHINE" && -f "$CACHE/lay/layer.yml" ]] || fail "layers add on an empty machine: $out"
expect_rc 0 layers list --json
[[ "$(field '[.layers[].name] | join(",")')" == lay ]] || fail "layers list after add: $out"
expect_rc 0 questions --json
[[ "$(field '[.questions[].id] | join(",")')" == editor ]] || fail "questions --json after add: $out"
expect_rc 0 presets --json
[[ "$(field '[.presets[].id] | join(",")')" == starter ]] || fail "presets --json after add: $out"
expect_rc 0 capabilities --json
[[ "$(field '[.capabilities[].id] | join(",")')" == cap-a ]] || fail "capabilities --json after add: $out"
[[ "$(HOME="$H" TENON_RUNTIME_PY="$PY" "$H/.local/bin/tenon-layers" capabilities list --manifest "$MACHINE" --cache "$CACHE" | yq -p json -r '.capabilities[0].id')" == cap-a ]] \
    || fail "tenon-layers called directly cannot read the deployed profiles"
echo "  ok  layers add syncs and creates machine.yml; questions, presets and capabilities then see the layer"

printf 'answers:\n  editor: zed\nselected_capabilities: [cap-a]\n' > "$T/answers.yml"
expect_rc 0 setup --json --answers "$T/answers.yml"
[[ "$(field '.schema')|$(field '.written')|$(field '.answers.editor')" == "1|true|zed" ]] || fail "setup --json --answers: $out"
[[ "$(yq -r '.answers.editor' "$MACHINE")|$(yq -r '.selected_capabilities[0]' "$MACHINE")" == "zed|cap-a" ]] || fail "setup did not record the answers: $(cat "$MACHINE")"
echo "  ok  setup --json --answers records the answers on top of the added layer"
