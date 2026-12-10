#!/bin/bash
# The machine.yml writer and the commands built on it (layers list|add|pin|remove,
# questions, answer, presets, capabilities select|deselect), driven through the
# RENDERED runner against a scratch HOME and local git repos: no network, and
# nothing under the real ~/.config/tenon or ~/.local/share/tenon is touched.
# Needs the runtime's Python in $TENON_PY (check.sh sets it) and yq.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
PY="${TENON_PY:?TENON_PY must name the runtime python}"
# The module is imported from scripts/, which check.sh globs.
export PYTHONDONTWRITEBYTECODE=1

T="$(mktemp -d)"
trap 'rm -rf -- "$T"; [[ -z "${holder:-}" ]] || kill "$holder" 2>/dev/null || true' EXIT
fail() { echo "ERROR: $*" >&2; exit 1; }
# `golden NAME` compares the --json output in $out with tests/fixtures/golden/NAME.json
# (scratch paths normalised); GOLDEN_UPDATE=1 rewrites the fixture.
golden() {
    local file="$ROOT/tests/fixtures/golden/$1.json" got
    got="$(printf '%s' "$out" | yq -p json -o json -P 'sort_keys(..)' | sed -e "s|$T|<T>|g")"
    if [[ -n "${GOLDEN_UPDATE:-}" ]]; then mkdir -p "${file%/*}"; printf '%s\n' "$got" > "$file"; return 0; fi
    [[ "$got" == "$(cat "$file")" ]] || fail "golden $1 differs: $got"
}

# Octal permission bits; BSD and GNU stat spell it differently.
file_mode() {
    if [[ "$(uname -s)" == Darwin ]]; then stat -f '%OLp' "$1"; else stat -c '%a' "$1"; fi
}

echo "==> machine.yml writer"
"$PY" - <<'PY'
import dataclasses, os, sys, tempfile
sys.path.insert(0, "scripts")
from pathlib import Path
import yaml
import tenon_machine as m

canonical = Path("tests/fixtures/machine-canonical.yml")
loaded = m.load_machine(canonical)
assert m.emit_machine(loaded) == canonical.read_text(), "the canonical file does not round-trip byte for byte"
assert loaded.answers['yes'] == "quoted key" and loaded.layers[1].ref == "v1.2"

with tempfile.TemporaryDirectory() as scratch:
    target = Path(scratch) / "machine.yml"
    legacy = Path("tests/fixtures/machine-legacy.yml")
    target.write_text(legacy.read_text())
    before = m.load_machine(target)
    m.write_machine(target, before)
    assert m.load_machine(target) == before, "a rewrite changed the data"
    assert yaml.safe_load(target.read_text()) == yaml.safe_load(legacy.read_text()), "a rewrite changed the YAML data"
    assert target.read_text() == m.emit_machine(before) and "bootstrap.sh" not in target.read_text()
    assert oct(target.stat().st_mode & 0o777) == "0o600", oct(target.stat().st_mode)
    assert os.listdir(scratch) == ["machine.yml"], os.listdir(scratch)

    kept = target.read_text()
    try:
        m.write_machine(target, dataclasses.replace(before, answers={"k": "a\nb"}))
    except m.MachineError as error:
        assert error.code == 64 and "control character" in str(error), error
    else:
        raise AssertionError("a control character was written")
    assert target.read_text() == kept and os.listdir(scratch) == ["machine.yml"], "a refused write left something behind"

    empty = Path(scratch) / "new" / "machine.yml"
    m.write_machine(empty, m.Machine((), {}, ()))
    assert yaml.safe_load(empty.read_text()) == {"layers": [], "answers": {}, "selected_capabilities": []}
    assert oct(empty.stat().st_mode & 0o777) == "0o600"

    for key in ("private", "extra"):
        target.write_text(legacy.read_text().replace('    priority: 10\n', f'    priority: 10\n    {key}: false\n', 1))
        try:
            m.load_machine(target)
        except m.MachineError as error:
            assert "unknown key" in str(error) and key in str(error) and f"Remove it from {target}" in str(error), error
        else:
            raise AssertionError(f"unknown layer key {key} accepted")
    target.write_text(legacy.read_text() + "stray: 1\n")
    try:
        m.load_machine(target)
    except m.MachineError as error:
        assert "stray" in str(error) and f"Remove it from {target}" in str(error), error
    else:
        raise AssertionError("unknown top-level key accepted")

    # Values the old bash reader accepted: a numeric ref, a digit-string priority.
    for ref, expected in (("12", "12"), ("1.2", "1.2"), ('"v1"', "v1")):
        target.write_text(f'layers:\n  - {{name: a, repo: r, priority: "30", ref: {ref}}}\n')
        layer = m.load_machine(target).layers[0]
        assert (layer.priority, layer.ref) == (30, expected), layer
    for bad in ('priority: "3x"', "priority: -1", "priority: 1.5"):
        target.write_text(f"layers:\n  - {{name: a, repo: r, {bad}}}\n")
        try:
            m.load_machine(target)
        except m.MachineError as error:
            assert "priority must be a whole number" in str(error), error
        else:
            raise AssertionError(f"{bad} accepted")

    # A symlinked machine.yml is written through: the link stays, its target changes.
    real = Path(scratch) / "real" / "machine.yml"
    real.parent.mkdir()
    real.write_text(canonical.read_text())
    link = Path(scratch) / "link.yml"
    link.symlink_to(real)
    m.write_machine(link, dataclasses.replace(m.load_machine(link), selected_capabilities=("only",)))
    assert link.is_symlink() and link.resolve() == real.resolve(), "the symlink was replaced"
    assert m.load_machine(real).selected_capabilities == ("only",)
    assert oct(real.stat().st_mode & 0o777) == "0o600" and sorted(os.listdir(real.parent)) == ["machine.yml"], os.listdir(real.parent)
PY
echo "  ok  canonical round-trips byte for byte, a legacy file keeps its data, 0600, atomic, symlink written through, bad input refused, old values still accepted"

echo "==> Layer-entry validation: one implementation"
for stale in 'validate_manifest_entry' '^[A-Za-z0-9][A-Za-z0-9._'; do
    copies="$(grep -lF -- "$stale" scripts/tenon-layers roles/drift_correction/templates/tenon.j2 bootstrap.sh || true)"
    [[ -z "$copies" ]] || fail "a second copy of the layer-entry rules ($stale) remains in: $copies"
done
mkdir "$T/parity"
parity() {
    local label="$1" expect="$2" manifest="$3" via_sync via_module
    printf '%s' "$manifest" > "$T/parity/m.yml"
    via_sync="$(TENON_RUNTIME_PY="$PY" ./scripts/tenon-layers sync --manifest "$T/parity/m.yml" --cache "$T/parity/cache" 2>&1)" \
        && fail "tenon-layers sync accepted: $label"
    via_module="$("$PY" scripts/tenon_machine.py validate --manifest "$T/parity/m.yml" 2>&1)" \
        && fail "tenon_machine.py validate accepted: $label"
    [[ "$via_sync" == *"$expect"* ]] || fail "tenon-layers sync rejected '$label' for the wrong reason: $via_sync"
    [[ "$via_module" == *"$expect"* ]] || fail "the module rejected '$label' for the wrong reason: $via_module"
    [[ ! -e "$T/parity/cache" ]] || fail "sync touched the cache before rejecting: $label"
}
parity "bad name" "Layer name '../x' is invalid" $'layers:\n  - {name: "../x", repo: r, priority: 1}\n'
parity "dotdot name" "must not contain '..'" $'layers:\n  - {name: "a..b", repo: r, priority: 1}\n'
parity "repo starting with a dash" "repo must not start with '-'" $'layers:\n  - {name: a, repo: "--upload-pack=x", priority: 1}\n'
parity "missing repo" "Layer 'a' is missing repo" $'layers:\n  - {name: a, priority: 1}\n'
parity "text priority" "priority must be a whole number" $'layers:\n  - {name: a, repo: r, priority: high}\n'
parity "bad ref" "ref '--upload-pack=x' is invalid" $'layers:\n  - {name: a, repo: r, priority: 1, ref: "--upload-pack=x"}\n'
parity "unknown key" "unknown key 'private'" $'layers:\n  - {name: a, repo: r, priority: 1, private: true}\n'
parity "duplicate name" "Duplicate layer name in manifest: a" $'layers:\n  - {name: a, repo: r, priority: 1}\n  - {name: a, repo: s, priority: 2}\n'
echo "  ok  tenon-layers sync and the module reject the same 8 bad manifests, the same way, before any git call"

echo "==> machine.yml commands (rendered runner, scratch HOME)"
mkdir -p "$T/bin" "$T/state" "$T/logs" "$T/home" "$T/tools/ansible-core/bin" "$T/src"
"$PY" tests/render-runner.py "$(uname -s)" "$T" "$T/bin/tenon" "$T/cache"
printf '#!/bin/bash\nexec "%s" "$@"\n' "$PY" > "$T/tools/ansible-core/bin/python"
chmod +x "$T/tools/ansible-core/bin/python"
ln -s "$ROOT/scripts/tenon-layers" "$T/bin/tenon-layers"
ln -s "$ROOT/scripts/tenon_machine.py" "$T/bin/tenon_machine.py"
MACHINE="$T/none.yml"
LOCK="$T/state/run.lock"
# Holds the run lock from a background process (pid in $holder); kill it to free the lock.
hold_lock() {
    rm -f "$LOCK"
    ( exec 9>>"$LOCK"; "$PY" -c 'import fcntl, os; fcntl.flock(9, fcntl.LOCK_EX); os.write(9, f"{os.getppid()}\n".encode())'; exec sleep 30 ) &
    holder=$!
    until [[ -s "$LOCK" ]]; do sleep 0.05; done
}

tn() { HOME="$T/home" "$T/bin/tenon" "$@"; }
# expect_rc WANT CMD...: the exit code, with the combined output left in $out.
expect_rc() {
    local want="$1" rc=0
    shift
    out="$("$@" 2>&1)" || rc=$?
    [[ "$rc" == "$want" ]] || fail "expected exit $want, got $rc from: $* -> $out"
}
field() { printf '%s' "$out" | yq -p json -r "$1"; }
unchanged() { cmp -s "$MACHINE" "$T/before.yml" || fail "$1 changed machine.yml"; }
snapshot() { cp "$MACHINE" "$T/before.yml"; }

git_commit() { git -C "$1" -c user.email=t@t -c user.name=t commit -qam "$2"; }
mklayer() {
    local name="$1" dir="$T/src/$1"
    git init -q -b main "$dir"
    printf 'name: %s\nschema_version: 2\n' "$name" > "$dir/layer.yml"
    echo one > "$dir/marker"
    cat > "$dir/capabilities.yml"
    git -C "$dir" add -A
    git_commit "$dir" one
}
mklayer alpha <<'YML'
capabilities:
  - {id: cap-a, desc: A, platforms: [Darwin, Linux]}
  - {id: cap-shared, desc: Shared, platforms: [Darwin, Linux]}
YML
cat > "$T/src/alpha/questions.yml" <<'YML'
questions:
  - id: editor
    type: select
    desc: Editor
    default: vim
    options: [{value: vim}, {value: zed}]
  - {id: email, type: text, desc: Email, default: a@b.c, validate: '^[^ @]+@[^ @]+$'}
  - {id: flag, type: bool, desc: Flag, default: "false"}
YML
printf 'presets:\n  - {id: starter, desc: Starter, capabilities: [cap-a], answers: {editor: zed}}\n' > "$T/src/alpha/presets.yml"
git -C "$T/src/alpha" add -A
git_commit "$T/src/alpha" two
git -C "$T/src/alpha" tag v1
mklayer beta <<'YML'
capabilities:
  - {id: cap-b, desc: B, platforms: [Darwin, Linux]}
  - {id: cap-shared, desc: Shared, platforms: [Darwin, Linux]}
YML
printf 'questions:\n  - {id: beta-q, type: text, desc: Beta, default: x}\n' > "$T/src/beta/questions.yml"
git -C "$T/src/beta" add -A
git_commit "$T/src/beta" two
mklayer gamma </dev/null
echo two > "$T/src/alpha/marker"
git_commit "$T/src/alpha" three

# Read-only commands on a machine with no declaration.
expect_rc 0 tn layers list --json
golden layers-list-empty
[[ "$(field '.schema')|$(field '.layers | length')" == "1|0" ]] || fail "empty layers list: $out"
[[ ! -e "$MACHINE" ]] || fail "a read-only command created machine.yml"

# add: default priority is highest + 10; the layer is synced before it is recorded.
expect_rc 0 tn layers add alpha "$T/src/alpha" --json
golden layers-add
[[ "$(field '.schema')|$(field '.layer.name')|$(field '.layer.priority')|$(field '.layer.ref')|$(field '.layer.synced')" == "1|alpha|10|null|true" ]] \
    || fail "layers add JSON: $out"
[[ -f "$T/cache/alpha/layer.yml" && "$(file_mode "$MACHINE")" == 600 ]] || fail "add did not sync the layer or write 0600"
expect_rc 0 tn layers add beta "$T/src/beta" --json
[[ "$(field '.layer.priority')" == 20 ]] || fail "default priority is not max + 10: $out"
expect_rc 0 tn layers add gamma "$T/src/gamma" --priority 5 --ref main --json
[[ "$(field '.layer.priority')|$(field '.layer.ref')" == "5|main" ]] || fail "add --priority/--ref: $out"
expect_rc 0 tn layers list --json
golden layers-list
[[ "$(field '[.layers[].name] | join(",")')|$(field '[.layers[].synced] | join(",")')" == "gamma,alpha,beta|true,true,true" ]] \
    || fail "layers list order or shape: $out"
[[ "$(file_mode "$MACHINE")" == 600 && -z "$(find "$T" -maxdepth 1 -name '.none.yml.*')" ]] || fail "writer left a temp file or a loose mode"
echo "  ok  layers list/add: JSON shape, default priority, sync before record, 0600"

# add and pin roll back: the entry is never recorded and the cache is restored.
snapshot
expect_rc 1 tn layers add bad "$T/src/nonexistent"
[[ ! -e "$T/cache/bad" ]] || fail "a failed add left its cache directory"
unchanged "a failed add"
expect_rc 1 tn layers add wrongname "$T/src/alpha"
[[ "$out" == *"layer.yml name is 'alpha'"* && ! -e "$T/cache/wrongname" ]] || fail "name mismatch not rolled back: $out"
unchanged "a name-mismatch add"
expect_rc 64 tn layers add alpha "$T/src/alpha"
[[ "$out" == *"already in the manifest"* ]] || fail "duplicate add: $out"
expect_rc 64 tn layers add "../x" "$T/src/alpha"
expect_rc 64 tn layers add evil -- -x
[[ "$out" == *"must not start with '-'"* && ! -e "$T/cache/evil" ]] || fail "dash repo: $out"
expect_rc 64 tn layers add evil "$T/src/alpha" --ref=-bad
[[ "$out" == *"is invalid"* ]] || fail "bad ref on add: $out"
expect_rc 64 tn layers add evil "$T/src/alpha" --priority high
unchanged "a refused add"
expect_rc 1 tn layers pin alpha no-such-tag
[[ "$out" == *"could not fetch ref"* && "$(cat "$T/cache/alpha/marker")" == two ]] || fail "unknown ref pin: $out"
unchanged "a failed pin"
expect_rc 64 tn layers pin alpha
expect_rc 64 tn layers pin nonesuch v1
expect_rc 64 tn layers new "bad name"
unchanged "refused pins"
echo "  ok  failed or refused add/pin: exit code, reason, entry not recorded, cache restored"

# pin and unpin move the checkout.
expect_rc 0 tn layers pin alpha v1 --json
golden layers-pin
[[ "$(field '.layer.ref')|$(field '.layer.synced')" == "v1|true" && "$(cat "$T/cache/alpha/marker")" == one ]] || fail "pin v1: $out"
expect_rc 0 tn layers pin alpha --unpin --json
[[ "$(field '.layer.ref')" == null && "$(cat "$T/cache/alpha/marker")" == two ]] || fail "unpin: $out"
echo "  ok  pin holds the tag, unpin follows the branch"

# questions, presets and answer.
expect_rc 0 tn questions --json
golden questions
[[ "$(field '.schema')|$(field '[.questions[].id] | sort | join(",")')" == "1|beta-q,editor,email,flag" ]] || fail "questions JSON: $out"
[[ "$(field '.questions[] | select(.id == "editor") | .answer')|$(field '.questions[] | select(.id == "editor") | .options | join(",")')" == "null|vim,zed" ]] \
    || fail "questions fields: $out"
expect_rc 0 tn presets --json
golden presets
[[ "$(field '.schema')|$(field '.presets[0].id')|$(field '.presets[0].answers.editor')|$(field '.dropped | length')" == "1|starter|zed|0" ]] || fail "presets JSON: $out"
snapshot
expect_rc 64 tn answer nope x
[[ "$out" == *"No layer declares a question 'nope'"* ]] || fail "unknown question: $out"
expect_rc 64 tn answer editor emacs
[[ "$out" == *"is not one of the options"* ]] || fail "bad select: $out"
expect_rc 64 tn answer flag yes
[[ "$out" == *"true or false"* ]] || fail "bad bool: $out"
expect_rc 64 tn answer email notanemail
[[ "$out" == *"does not match the pattern"* ]] || fail "bad validate: $out"
expect_rc 64 tn answer email $'me@x.org\t'
[[ "$out" == *"control character"* ]] || fail "control character: $out"
unchanged "a refused answer"
expect_rc 0 tn answer email '{{ home_dir }}/x' --json
golden answer
[[ "$(field '.schema')|$(field '.id')|$(field '.value')" == "1|email|{{ home_dir }}/x" ]] || fail "templated answer skips validate: $out"
expect_rc 0 tn answer email me@x.org
expect_rc 0 tn answer editor zed --json
expect_rc 0 tn answer flag true
expect_rc 0 tn answer beta-q hello
expect_rc 0 tn questions --json
[[ "$(field '.questions[] | select(.id == "editor") | .answer')|$(field '.questions[] | select(.id == "email") | .answer')" == "zed|me@x.org" ]] \
    || fail "stored answers not reported: $out"
echo "  ok  questions/presets JSON, answer accepted and refused (64) per type, templated value skips validate"

# capabilities select/deselect go through the module writer; the registry JSON gains schema.
expect_rc 0 tn capabilities --json
golden capabilities-machine
[[ "$(field '.schema')|$(field '.schema_version')" == "1|null" ]] || fail "capabilities --json schema keys: $out"
expect_rc 0 tn capabilities select cap-a cap-b cap-shared
expect_rc 0 tn capabilities select cap-a
expect_rc 64 tn capabilities select no-such-capability
[[ "$(yq -r '.selected_capabilities | join(",")' "$MACHINE")" == "cap-a,cap-b,cap-shared" ]] || fail "selection: $(cat "$MACHINE")"
expect_rc 0 tn capabilities deselect cap-a
[[ "$(yq -r '.selected_capabilities | join(",")' "$MACHINE")" == "cap-b,cap-shared" ]] || fail "deselection: $(cat "$MACHINE")"
expect_rc 0 tn capabilities select cap-a
echo "  ok  capabilities select/deselect rewrite machine.yml through the module; --json carries schema"

# Lock: writers refuse with 75 while a run holds it; readers do not take it.
hold_lock
snapshot
expect_rc 75 tn answer editor vim
[[ "$out" == *"pid $holder"* ]] || fail "busy refusal does not name the holder: $out"
expect_rc 75 tn layers remove beta
expect_rc 75 tn layers add late "$T/src/alpha"
expect_rc 75 tn layers pin alpha v1
expect_rc 75 tn capabilities deselect cap-a
unchanged "a busy writer"
expect_rc 0 tn layers list --json
expect_rc 0 tn questions --json
expect_rc 0 tn presets --json
kill "$holder"
wait "$holder" 2>/dev/null || true
holder=""
echo "  ok  writers exit 75 under a live lock, read-only commands run"

# remove: prunes what only the removed layer declared, deletes its cache, keeps the rest.
"$PY" - "$MACHINE" <<'PY'
import dataclasses, sys
sys.path.insert(0, "scripts")
from pathlib import Path
import tenon_machine as m
path = Path(sys.argv[1])
machine = m.load_machine(path)
m.write_machine(path, dataclasses.replace(machine, answers={**machine.answers, "ghost": "kept"}))
PY
expect_rc 0 tn layers remove beta --json
golden layers-remove
[[ "$(field '.schema')|$(field '.removed')|$(field '.cache_deleted')|$(field '.pruned.answers | join(",")')|$(field '.pruned.capabilities | join(",")')" == "1|beta|true|beta-q|cap-b" ]] \
    || fail "layers remove JSON: $out"
[[ ! -e "$T/cache/beta" && -d "$T/cache/alpha" ]] || fail "remove did not delete exactly the layer's cache"
[[ "$(yq -r '.answers | keys | sort | join(",")' "$MACHINE")|$(yq -r '.selected_capabilities | join(",")' "$MACHINE")|$(yq -r '[.layers[].name] | join(",")' "$MACHINE")" \
    == "editor,email,flag,ghost|cap-shared,cap-a|alpha,gamma" ]] || fail "remove kept the wrong data: $(cat "$MACHINE")"
expect_rc 64 tn layers remove beta
expect_rc 0 tn layers remove gamma --json
[[ "$(field '.pruned.answers | length')|$(field '.pruned.capabilities | length')" == "0|0" && ! -e "$T/cache/gamma" ]] || fail "remove gamma: $out"
echo "  ok  layers remove: cache deleted, only what the layer alone declared pruned (shared capability and unrelated answers stay)"

# remove aborts without writing or deleting when a remaining layer's declarations cannot be read: they would look empty and over-prune.
expect_rc 0 tn layers add beta "$T/src/beta"
expect_rc 0 tn answer beta-q hello
expect_rc 0 tn capabilities select cap-b cap-shared
snapshot
printf 'questions: [unclosed\n' > "$T/cache/alpha/questions.yml"
expect_rc 1 tn layers remove beta
[[ "$out" == *"not valid YAML"* && -d "$T/cache/beta" ]] || fail "remove with an unparsable questions.yml: $out"
unchanged "a remove over an unparsable questions.yml"
git -C "$T/cache/alpha" checkout -q -- questions.yml
printf -- '- not: a mapping\n' > "$T/cache/alpha/capabilities.yml"
expect_rc 1 tn layers remove beta
[[ "$out" == *"has no 'capabilities' list"* && -d "$T/cache/beta" ]] || fail "remove with a malformed capabilities.yml: $out"
unchanged "a remove over a malformed capabilities.yml"
git -C "$T/cache/alpha" checkout -q -- capabilities.yml
expect_rc 0 tn layers remove beta --json
[[ "$(field '.pruned.answers | join(",")')|$(field '.pruned.capabilities | join(",")')" == "beta-q|cap-b" ]] || fail "remove after repair over-pruned: $out"
echo "  ok  layers remove aborts untouched over an unreadable remaining layer, and prunes only beta's ids once it is readable"

# setup: prompting takes no lock, only the write does (the module records its plan under run.lock).
printf 'answers:\n  editor: zed\n  email: set@x.org\nselected_capabilities: [cap-a]\n' > "$T/answers.yml"
expect_rc 64 tn setup < /dev/null
[[ "$out" == *"needs a terminal"* ]] || fail "setup without a terminal or --answers: $out"
expect_rc 0 tn setup --answers "$T/answers.yml" --json < /dev/null
golden setup
[[ "$(field '.schema')|$(field '.written')|$(field '.answers.editor')|$(field '.selected_capabilities | join(",")')" == "1|true|zed|cap-a" ]] || fail "setup --answers --json: $out"
[[ "$(yq -r '.answers.email' "$MACHINE")" == "set@x.org" && "$(file_mode "$MACHINE")" == 600 && -z "$(find "$T" -maxdepth 1 -name '.none.yml.*')" ]] \
    || fail "setup did not record the answers cleanly: $(cat "$MACHINE")"
expect_rc 0 tn setup --answers "$T/answers.yml" --json < /dev/null
[[ "$(field '.written')" == false ]] || fail "an unchanged setup rewrote the file: $out"
printf 'answers:\n  editor: vim\n' > "$T/answers.yml"
hold_lock
snapshot
expect_rc 75 tn setup --answers "$T/answers.yml" < /dev/null
[[ "$out" == *"pid $holder"* ]] || fail "setup under a live lock: $out"
unchanged "a busy setup"
expect_rc 0 tn setup --stage layers --answers "$T/answers.yml" < /dev/null
unchanged "a layers stage with nothing to write (no lock needed)"
kill "$holder"
wait "$holder" 2>/dev/null || true
holder=""
expect_rc 0 tn setup --stage=layers --answers "$T/answers.yml" < /dev/null
[[ "$out" == *"Using existing layer manifest"* ]] || fail "--stage=layers was not taken as the layers stage: $out"
unchanged "the --stage=layers spelling"

# An aborted setup leaves no plan file behind and releases the lock.
mkdir "$T/plans"
"$PY" - "$T/bin/tenon" "$T/home" "$T/plans" "$T/state/run.lock" <<'PY'
import fcntl, os, pty, select, signal, subprocess, sys, time
tenon, home, plans, lock = sys.argv[1:]
master, slave = pty.openpty()
env = {**os.environ, "HOME": home, "TMPDIR": plans}
child = subprocess.Popen([tenon, "setup"], stdin=slave, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, start_new_session=True)
deadline = time.time() + 15
while time.time() < deadline and not os.listdir(plans):
    time.sleep(0.2)
time.sleep(0.5)
assert os.listdir(plans), ("no plan file while prompting", os.listdir(os.path.dirname(plans)), os.environ.get("TMPDIR"))
os.killpg(child.pid, signal.SIGINT)
child.communicate(timeout=15)
assert child.returncode == 130, child.returncode
assert os.listdir(plans) == [], os.listdir(plans)
assert not os.path.exists(lock) or fcntl.flock(open(lock), fcntl.LOCK_EX | fcntl.LOCK_NB) is None
PY
echo "  ok  setup: 64 without a terminal, plan recorded under the lock, no-op run writes nothing, busy lock refuses (75) after prompting, --stage=layers spelling, Ctrl-C leaves no plan file"

# An unknown key in a layer entry is a clear error through the CLI too.
printf -- '---\nlayers:\n  - {name: a, repo: r, priority: 1, private: true}\n' > "$MACHINE"
expect_rc 1 tn layers list
[[ "$out" == *"unknown key 'private'"* && "$out" == *"Remove it from $MACHINE"* ]] || fail "unknown key through the CLI: $out"
echo "  ok  unknown layer key rejected with its name and the file to fix"

# Marker defaults are filled from `gh api user`; --answers records them for questions it leaves out.
mkdir -p "$T/cache/ghl" "$T/ghbin"
printf 'name: ghl\nschema_version: 2\n' > "$T/cache/ghl/layer.yml"
printf 'questions:\n  - {id: gh-name, type: text, desc: Name, default: "{{ github_name }}"}\n  - {id: gh-email, type: text, desc: Email, default: "{{github_noreply_email}}"}\n' > "$T/cache/ghl/questions.yml"
printf -- '---\nlayers:\n  - {name: ghl, repo: r, priority: 1}\n' > "$MACHINE"
printf '#!/bin/sh\necho %s\n' "'{\"login\": \"octo\", \"id\": 42, \"name\": null}'" > "$T/ghbin/gh"
chmod +x "$T/ghbin/gh"
expect_rc 0 env PATH="$T/ghbin:$PATH" HOME="$T/home" "$T/bin/tenon" questions --json
[[ "$(field '[.questions[].default] | join("|")')" == "octo|42+octo@users.noreply.github.com" ]] || fail "gh defaults not filled: $out"
printf '#!/bin/sh\nexit 1\n' > "$T/ghbin/gh"
expect_rc 0 env PATH="$T/ghbin:$PATH" HOME="$T/home" "$T/bin/tenon" questions --json
[[ "$(field '[.questions[].default] | join("|")')" == "|" ]] || fail "logged-out defaults not empty: $out"
printf '#!/bin/sh\necho %s\n' "'{\"login\": \"octo\", \"id\": 42, \"name\": \"Octo Cat\"}'" > "$T/ghbin/gh"
printf 'answers:\n  gh-email: mine@x.org\n' > "$T/answers.yml"
expect_rc 0 env PATH="$T/ghbin:$PATH" HOME="$T/home" "$T/bin/tenon" setup --answers "$T/answers.yml" --json < /dev/null
[[ "$(yq -r '.answers["gh-name"] + "|" + .answers["gh-email"]' "$MACHINE")" == "Octo Cat|mine@x.org" ]] || fail "--answers did not persist the filled default: $(cat "$MACHINE")"
echo "  ok  github marker defaults: filled, login fallback, empty when logged out, persisted by --answers"
