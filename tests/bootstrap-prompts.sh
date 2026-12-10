#!/bin/bash
# Regression tests for what bootstrap.sh still owns: the engine clone, the run lock,
# the restore offer, the hand-offs to the module and to the `tenon` command (layers
# stage, setup, apply), the fork override and the events stream. The prompts
# themselves live in `tenon setup` and are tested by tests/setup.py.

# The assertions run in subshells; shellcheck cannot see their globals consumed
# by the sourced functions. File-scoped, so it must stay above the first command.
# shellcheck disable=SC2034,SC2030,SC2031
# shellcheck source-path=SCRIPTDIR/..

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
REPO_ROOT="$PWD"

# Source bootstrap.sh for its functions without running the installer.
export TENON_BOOTSTRAP_LIB=1
# shellcheck source=bootstrap.sh
source "$REPO_ROOT/bootstrap.sh"
# bootstrap.sh sets -e; the harness needs to inspect failures rather than die.
set +e

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

FAILURES=0
pass() { printf '  ok  %s\n' "$1"; }
fail() { printf '  FAIL %s\n     %s\n' "$1" "$2" >&2; FAILURES=$((FAILURES + 1)); }

# Octal permission bits; BSD and GNU stat spell it differently.
file_mode() {
    if [[ "$(uname -s)" == Darwin ]]; then stat -f '%OLp' "$1"; else stat -c '%a' "$1"; fi 2>/dev/null
}

assert_eq() {
    local label="$1" expected="$2" actual="$3"
    if [[ "$expected" == "$actual" ]]; then
        pass "$label"
    else
        fail "$label" "expected [$expected], got [$actual]"
    fi
}

echo "==> bootstrap hand-offs"
printf -- '---\nanswers:\n  editor: "zed"\n' > "$WORK/answers.yml"

# The layer prompts and setup are the module's and the command's; bootstrap only forwards --answers.
(
    run_module() { echo "run_module $*"; }
    ANSWERS_FILE=""; choose_layers
    ANSWERS_FILE="$WORK/answers.yml"; choose_layers
) > "$WORK/layers.out"
assert_eq "the layers stage runs the module's setup --stage layers with a plan file, forwarding --answers" \
    "run_module setup --stage layers --plan-out PLAN|run_module setup --stage layers --answers $WORK/answers.yml --plan-out PLAN" \
    "$(paste -sd'|' "$WORK/layers.out" | sed 's|--plan-out [^| ]*|--plan-out PLAN|g')"

# run_module itself: the module's flags come after its subcommand and carry the layer cache and platform.
mkdir -p "$WORK/fake-bin"
# shellcheck disable=SC2016 # the stub's $* and $MODULE_ARGS expand when it runs, not here
printf '#!/bin/bash\necho "$*" > "$MODULE_ARGS"\n' > "$WORK/fake-bin/python"
chmod +x "$WORK/fake-bin/python"
( RUNTIME_PY="$WORK/fake-bin/python" MODULE_ARGS="$WORK/module.args" MACHINE_FILE=/m.yml LAYER_CACHE=/cache PULL_DIR="$REPO_ROOT" \
    run_module setup --stage layers ) >/dev/null 2>&1
assert_eq "run_module passes the subcommand first, then manifest, cache, platform and schema version" "1|1|1|1" \
    "$(a="$(<"$WORK/module.args")"
       printf '%s|%s|%s|%s' \
        "$([[ "$a" == "$REPO_ROOT/scripts/tenon_machine.py setup --manifest /m.yml --cache /cache "* ]] && echo 1)" \
        "$([[ "$a" == *"--schema-version $SCHEMA_VERSION_MAX --platform $TENON_OS "* ]] && echo 1)" \
        "$([[ "$a" == *" --stage layers" ]] && echo 1)" \
        "$([[ "$a" == *"--layers-script $REPO_ROOT/scripts/tenon-layers"* ]] && echo 1)")"

# shellcheck disable=SC2016 # the stubs' $* and $PULL_LOG expand when they run, not here
printf '#!/bin/bash\necho "ansible-pull $*" >> "$ORDER"\n' > "$WORK/fake-bin/ansible-pull"
# shellcheck disable=SC2016
printf '#!/bin/bash\necho "$*" >> "$CALLS"\nif [[ "$1" == log ]]; then echo "$LOG_PATH"; exit 0; fi\nif [[ "$1" == check ]]; then exit "${TENON_CHECK_RC:-0}"; fi\necho "tenon $*" >> "$ORDER"\nexit "${TENON_RC:-0}"\n' > "$WORK/fake-bin/tenon"
chmod +x "$WORK/fake-bin/ansible-pull" "$WORK/fake-bin/tenon"
: > "$WORK/run.log"
export ORDER="$WORK/order.log" CALLS="$WORK/calls.log" LOG_PATH="$WORK/run.log"

( RUNTIME_BIN="$WORK/fake-bin" MACHINE_FILE=/m.yml render_cli ) >"$WORK/render.out" 2>&1
assert_eq "render_cli renders only the command, with the repo, branch, pull dir and repo URL" "1|1|1|1|1" \
    "$(l="$(head -n 1 "$ORDER")"
       printf '%s|%s|%s|%s|%s' \
        "$([[ "$l" == "ansible-pull -U $REPO_URL -C $REPO_BRANCH "* ]] && echo 1)" \
        "$([[ "$l" == *"-d $PULL_DIR "* ]] && echo 1)" \
        "$([[ "$l" == *"-e tenon_repo_url=$REPO_URL"* ]] && echo 1)" \
        "$([[ "$l" == *" --tags cli local.yml" ]] && echo 1)" \
        "$([[ "$(wc -l < "$ORDER" | tr -d ' ')" == 1 ]] && echo 1)")"
# A tag-pinned bootstrap stays pinned: the tag reaches the play, which renders it into the command (tests/runner.sh).
: > "$ORDER"
( RUNTIME_BIN="$WORK/fake-bin" MACHINE_FILE=/m.yml REPO_BRANCH=v1.2.3 render_cli ) >/dev/null 2>&1
assert_eq "  a tag pin reaches ansible-pull as -C and as tenon_repo_branch" "1|1" \
    "$(l="$(head -n 1 "$ORDER")"
       printf '%s|%s' "$([[ "$l" == *" -C v1.2.3 "* ]] && echo 1)" "$([[ "$l" == *"-e tenon_repo_branch=v1.2.3 "* ]] && echo 1)")"

# Runs a function in a subshell against the stub `tenon`; sets hs_rc, hs_out, hs_calls.
hand_off() {
    local fn="$1" answers="$2"
    : > "$CALLS"; : > "$ORDER"
    hs_rc=0
    hs_out="$( TENON_BIN_DIR="$WORK/fake-bin" RUNTIME_BIN="$WORK/fake-bin" ANSWERS_FILE="$answers" MACHINE_FILE=/m.yml "$fn" 2>&1 )" || hs_rc=$?
    hs_calls="$(paste -sd'|' "$CALLS")"
}
hand_off run_setup ""
assert_eq "run_setup runs plain \`tenon setup\` when asking" "0|setup" "$hs_rc|$hs_calls"
hand_off run_setup "$WORK/answers.yml"
assert_eq "  and forwards --answers" "0|setup --answers $WORK/answers.yml" "$hs_rc|$hs_calls"
TENON_RC=75 hand_off run_setup ""
assert_eq "  a busy lock (75) stops with 75 and says so" "75|1" \
    "$hs_rc|$([[ "$hs_out" == *"Another tenon run is in progress"* ]] && echo 1)"
TENON_RC=64 hand_off run_setup ""
assert_eq "  any other failure stops with its code" "64|1" \
    "$hs_rc|$([[ "$hs_out" == *"tenon setup failed (exit 64)"* ]] && echo 1)"

# The whole sequence: engine, restore, layers, clone, render, setup, backup offer, apply.
main_order() {
    : > "$ORDER"; : > "$CALLS"
    (
        reattach_stdin() { INTERACTIVE=0; }
        install_xcode_clt() { :; }; install_homebrew() { :; }; ensure_prereqs() { :; }
        install_runtime() { :; }; install_galaxy_collections() { :; }; ensure_gh_auth() { :; }
        take_run_lock() { echo "take_run_lock" >> "$ORDER"; }
        sync_engine() { echo "sync_engine" >> "$ORDER"; }
        release_run_lock() { echo "release_run_lock" >> "$ORDER"; }
        offer_restore() { echo "offer_restore" >> "$ORDER"; }
        choose_layers() { echo "choose_layers" >> "$ORDER"; }
        clone_layers() { echo "clone_layers" >> "$ORDER"; }
        offer_backup() { echo "offer_backup" >> "$ORDER"; }
        TENON_BIN_DIR="$WORK/fake-bin" RUNTIME_BIN="$WORK/fake-bin" MACHINE_FILE=/m.yml
        main "$@" >/dev/null 2>&1
    )
    paste -sd'|' "$ORDER" | sed 's/ansible-pull [^|]*/render_cli/'
}
assert_eq "main hands off in order: engine under the lock, prompts unlocked, clone and render under it, setup, backup offer, apply" \
    "take_run_lock|sync_engine|release_run_lock|offer_restore|choose_layers|take_run_lock|clone_layers|render_cli|release_run_lock|tenon setup --answers $WORK/answers.yml|offer_backup|tenon apply" \
    "$(main_order --answers "$WORK/answers.yml")"

# The layer prompt waits on a person, so run.lock is free then; only its write takes the lock.
LK="$WORK/lk"; mkdir -p "$LK/state"
lock_state() {
    # shellcheck disable=SC2153 # TENON_PY comes from check.sh
    "$TENON_PY" -c 'import fcntl, sys
f = open(sys.argv[1], "a")
try:
    fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    print("free")
except BlockingIOError:
    print("held")' "$LOCK_FILE"
}
printf -- '---\nlayers:\n  - name: "lay"\n    repo: "r"\n    priority: 10\n' > "$LK/machine.yml"
(
    STATE_DIR="$LK/state"; LOCK_FILE="$STATE_DIR/run.lock"; RUNTIME_PY="$TENON_PY"; MACHINE_FILE="$LK/machine.yml"
    PULL_DIR="$REPO_ROOT"; LAYER_CACHE="$LK/cache"; ANSWERS_FILE=""
    run_module() {
        local plan="" a prev=""
        for a in "$@"; do [[ "$prev" == --plan-out || "$prev" == --plan ]] && plan="$a"; prev="$a"; done
        case "$1" in
            setup)
                echo "prompt:$(lock_state)" >> "$LK/states"
                digest="$("$TENON_PY" -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$MACHINE_FILE")"
                printf '{"stage":"layers","digest":"%s","layers":[{"name":"new","repo":"r2","priority":20,"ref":null}]}' "$digest" > "$plan" ;;
            setup-commit)
                echo "commit:$(lock_state)" >> "$LK/states"
                "$TENON_PY" "$REPO_ROOT/scripts/tenon_machine.py" setup-commit --manifest "$MACHINE_FILE" --cache "$LK/cache" \
                    --layers-script x --schema-version 2 --platform Darwin --homebrew-prefix x --plan "$plan" ;;
        esac
    }
    choose_layers
    echo "after:$(lock_state)" >> "$LK/states"
) >/dev/null 2>&1
assert_eq "the layer prompt runs with run.lock free; its write holds the lock, then releases it" "prompt:free|commit:held|after:free" "$(paste -sd'|' "$LK/states")"
assert_eq "  and the write landed" "new" "$(yq -r '.layers[0].name' "$LK/machine.yml")"

# The first apply goes through the rendered `tenon` command. $1 = ANSWERS_FILE, stdin = the prompt answers.
# Sets pb_rc, and pb_out (stdout+stderr) and pb_calls (every `tenon` call).
pb_run() {
    local answers="$1"
    rm -f "$WORK/calls.log"; : > "$WORK/calls.log"
    pb_rc=0
    pb_out="$( RUNTIME_BIN="$WORK/fake-bin" TENON_BIN_DIR="$WORK/fake-bin" \
        ANSWERS_FILE="$answers" MACHINE_FILE=/m.yml run_playbook 2>&1 )" || pb_rc=$?
    pb_calls="$(<"$WORK/calls.log")"
}
printf 'TAILMARK\n' > "$WORK/run.log"

# Another run holds the lock: apply says so and stops before reading the log.
TENON_RC=75 pb_run x < /dev/null
assert_eq "apply exit 75: stops with 75" "75" "$pb_rc"
assert_eq "  apply exit 75: says another run is in progress" "1" "$([[ "$pb_out" == *"Another tenon run is in progress"* ]] && echo 1)"
assert_eq "  apply exit 75: nothing runs after the refusal" "apply" "$pb_calls"

# Same for the dry-run: no apply prompt, no apply.
TENON_CHECK_RC=75 pb_run "" <<< "y"
assert_eq "  check exit 75: stops with 75" "75" "$pb_rc"
assert_eq "  check exit 75: says another run is in progress" "1" "$([[ "$pb_out" == *"Another tenon run is in progress"* ]] && echo 1)"
assert_eq "  check exit 75: no apply after the refusal" "check" "$pb_calls"

# Any other apply failure: its code and the log tail reach the caller.
TENON_RC=1 pb_run x < /dev/null
assert_eq "  apply exit 1: exits 1" "1" "$pb_rc"
assert_eq "  apply exit 1: prints the log tail and the failure" "1|1" \
    "$([[ "$pb_out" == *TAILMARK* ]] && echo -n 1)|$([[ "$pb_out" == *"tenon apply failed (exit 1)"* ]] && echo -n 1)"

# A dry-run that merely warns does not stop the apply.
TENON_CHECK_RC=1 pb_run "" <<< $'y\ny\n\n'
assert_eq "  check exit 1: only warns, apply still runs and succeeds" "0|1|1" \
    "$pb_rc|$([[ "$pb_out" == *"Dry-run completed with warnings"* ]] && echo -n 1)|$([[ "$pb_calls" == *apply* ]] && echo -n 1)"

# main must refuse before installing anything when there is neither a terminal
# nor an --answers file. Every first Phase 0 step (macOS: Xcode CLT; Linux:
# prerequisites) is stubbed so a missing guard shows up as "reached phase 0"
# instead of running an installer.
no_tty_main() {
    (
        reattach_stdin() { INTERACTIVE=0; }
        install_xcode_clt() { echo "reached phase 0"; exit 0; }
        ensure_prereqs() { echo "reached phase 0"; exit 0; }
        main "$@" 2>&1
    )
}
out="$(no_tty_main)"; rc=$?
assert_eq "no terminal and no --answers exits 1 with the hint, before phase 0" "1|1" \
    "$rc|$([[ "$out" == *"No terminal available for prompts."* && "$out" != *"reached phase 0"* ]] && echo 1 || echo "$out")"
out="$(no_tty_main --answers "$WORK/answers.yml")"; rc=$?
assert_eq "  --answers needs no terminal" "0|reached phase 0" \
    "$rc|$([[ "$out" == *"reached phase 0"* ]] && echo "reached phase 0" || echo "$out")"

# ── offer_restore / offer_backup ─────────────────────────────────────────────
# Runs only on a genuinely fresh machine; each guard below is a way it could
# wrongly fire and hijack a working setup.
echo "==> bootstrap machine restore"

# A real bare repo with one backup in it, so `names` and `pull` are exercised
# for real rather than stubbed.
RBACKUP="$WORK/restore"; mkdir -p "$RBACKUP/cfg"
# -b main: the push below targets main, and a bare repo's HEAD follows
# init.defaultBranch, so on a host that defaults to master the clone gets nothing.
git init -q -b main --bare "$RBACKUP/remote.git"
git init -q -b main "$RBACKUP/seed"
(
    cd "$RBACKUP/seed"
    mkdir -p machines
    cp "$REPO_ROOT/tests/fixtures/machine.yml" machines/beta.yml
    git add -A
    git -c user.email=t@t -c user.name=t commit -qm init
    git push -q "$RBACKUP/remote.git" HEAD:main
)
printf -- '---\nrepo: "%s"\nmachine: "here"\n' "$RBACKUP/remote.git" > "$RBACKUP/cfg/backup.yml"

run_restore() {
    (
        INTERACTIVE="${2:-1}"
        ANSWERS_FILE="${3:-}"
        CONFIG_DIR="$RBACKUP/cfg"
        PULL_DIR="$REPO_ROOT"
        BACKUP_CONFIG="$RBACKUP/cfg/backup.yml"
        BACKUP_REPO_DIR="$RBACKUP/clone-$RANDOM"
        MACHINE_FILE="${4:-$WORK/restored-$RANDOM.yml}"
        offer_restore < "$1" >/dev/null 2>&1
        printf '%s' "$ANSWERS_FILE"
    )
}

# An unreadable backup repo: the restore offer warns and carries on.
#   prints "<rc>|<ANSWERS_FILE set?>|<output>"
run_restore_unreachable() {
    (
        INTERACTIVE=1
        ANSWERS_FILE=""
        PULL_DIR="$REPO_ROOT"
        printf -- '---\nrepo: "%s"\nmachine: "here"\n' "$WORK/no-such-repo.git" > "$WORK/broken-backup.yml"
        BACKUP_CONFIG="$WORK/broken-backup.yml"
        BACKUP_REPO_DIR="$WORK/broken-clone"
        MACHINE_FILE="$WORK/restored-$RANDOM.yml"
        offer_restore < "$WORK/pick-1" > "$WORK/dl-out" 2>&1; rc=$?
        printf '%s|%s|%s' "$rc" "${ANSWERS_FILE:+set}" "$(<"$WORK/dl-out")"
    )
}

printf '1\n' > "$WORK/pick-1"
printf '0\n' > "$WORK/pick-0"

got="$(run_restore "$WORK/pick-1")"
if [[ -n "$got" && -f "$got" ]]; then
    pass "choosing a backup sets ANSWERS_FILE to the fetched declaration"
    assert_eq "  the restored file carries the layers" "2" \
        "$(yq -r '.layers | length' "$got" 2>/dev/null)"
    assert_eq "  and is private" "600" "$(file_mode "$got")"
else
    fail "choosing a backup sets ANSWERS_FILE to the fetched declaration" "got [$got]"
fi

assert_eq "choosing 0 starts fresh and sets no answers file" "" \
    "$(run_restore "$WORK/pick-0")"

# Guards. Each must return WITHOUT consuming the answer file, so a stray prompt
# here would show up as a restore that should never have been offered.
assert_eq "a non-interactive run is never offered a restore" "" \
    "$(run_restore "$WORK/pick-1" 0)"
assert_eq "--answers wins over a restore prompt" "supplied.yml" \
    "$(run_restore "$WORK/pick-1" 1 "supplied.yml")"

printf -- '---\nlayers: []\n' > "$WORK/already.yml"
assert_eq "an already-declared machine is not offered a restore" "" \
    "$(run_restore "$WORK/pick-1" 1 "" "$WORK/already.yml")"

got="$(run_restore_unreachable)"
dl_rc="${got%%|*}"; got="${got#*|}"; dl_set="${got%%|*}"; dl_out="${got#*|}"
assert_eq "an unreadable backup repo warns and continues, never fails" "0||warned" \
    "$dl_rc|$dl_set|$([[ "$dl_out" == *"Could not read the machine backup repo"* ]] && echo warned || echo "$dl_out")"

# ─── Running a fork ──────────────────────────────────────────────────────────
# BOOTSTRAP_OWNER must move the clone URL and the branch together; a half-applied
# override would clone one repo and fetch from another.
echo "==> bootstrap owner override"
# shellcheck disable=SC2016 # the single-quoted program is for the inner bash, which expands it
fork="$(BOOTSTRAP_OWNER=acme BOOTSTRAP_BRANCH=v9 bash -c 'source "$1"; printf "%s|%s" "$REPO_URL" "$REPO_BRANCH"' _ "$REPO_ROOT/bootstrap.sh")"
assert_eq "a fork owner and ref reach the clone URL and branch" "git@github.com:acme/tenon.git|v9" "$fork"
# shellcheck disable=SC2016 # the single-quoted program is for the inner bash, which expands it
dflt="$(env -u BOOTSTRAP_OWNER -u BOOTSTRAP_BRANCH bash -c 'source "$1"; printf "%s" "$REPO_URL"' _ "$REPO_ROOT/bootstrap.sh")"
assert_eq "no override keeps the default owner" "git@github.com:mauro-lanza/tenon.git" "$dflt"
# The value must also reach the play, or the scheduled agents would keep following the original repo.
# shellcheck disable=SC2016 # a literal pattern: the ${...} must NOT expand here
if grep -qF -- '-e "tenon_repo_url=${REPO_URL}"' "$REPO_ROOT/bootstrap.sh"; then
    pass "the repo URL is passed to the play"
else
    fail "the repo URL is passed to the play" "extra_args lost tenon_repo_url"
fi

# shellcheck disable=SC2016 # the single-quoted program is for the inner bash, which expands it
sha_out="$(BOOTSTRAP_BRANCH=0123456789abcdef0123456789abcdef01234567 TENON_BOOTSTRAP_LIB=1 bash -c 'source "$1"; main' _ "$REPO_ROOT/bootstrap.sh" 2>&1 </dev/null)"; sha_rc=$?
assert_eq "a commit sha as BOOTSTRAP_BRANCH is refused with a clear error, before anything runs" "64|1" \
    "$sha_rc|$([[ "$sha_out" == *"must be a branch or tag"* && "$sha_out" != *"Workstation Setup"* ]] && echo 1)"
# No prompt, writer or download is left behind in bash: the questions, presets and
# the machine.yml writer are the module's, and every engine file comes from the clone.
for gone in manage_layers gather_answers gather_optional_tools choose_preset ask_select ask_text machine_write write_machine load_merged load_answers_file yaml_quote fetch_repo_file run_repo_script resolve_script_dir; do
    if grep -q "^${gone}()" "$REPO_ROOT/bootstrap.sh"; then
        fail "bootstrap.sh no longer defines ${gone}" "it is still defined"
    fi
done
pass "bootstrap.sh defines no prompt, writer or download function"
raw_other="$(grep -n 'raw\.githubusercontent' "$REPO_ROOT/bootstrap.sh" | grep -vc 'Homebrew/install')"
assert_eq "the only raw.githubusercontent URL in bootstrap.sh is Homebrew's" "0" "$raw_other"

# ── --events FILE: one JSON object per line in a file, human output on stdout/stderr ────
echo "==> bootstrap --events"
EV="$WORK/ev-bin"; mkdir -p "$EV" "$WORK/evhome" "$WORK/evtmp"
# Every stub prints junk on stdout, including a forged event line, none of which may reach the events file.
# shellcheck disable=SC2016 # the stubs expand their own variables when they run
{
guard='echo JUNK-from-$(basename "$0"); echo "{\"schema\":1,\"type\":\"done\"}"'
printf '#!/bin/bash\n%s\necho "brew $* askpass=${SUDO_ASKPASS:-} noninteractive=${NONINTERACTIVE:-}" >> "$EV_LOG"\n' "$guard" > "$EV/brew"
printf '#!/bin/bash\n%s\nexit 0\n' "$guard" > "$EV/xcode-select"
printf '#!/bin/bash\n%s\n[[ "${TENON_SUDO_PASSWORD:-}" == bad ]] && exit 1\nexit 0\n' "$guard" > "$EV/sudo"
printf '#!/bin/bash\n%s\n[[ -f "$EV_LOG.authed" && -f "$EV_LOG.keyed" ]]\n' "$guard" > "$EV/git"
printf '#!/bin/bash\n%s\nf=; y=; while [[ $# -gt 0 ]]; do [[ "$1" == -f ]] && f="$2"; [[ "$1" == -y ]] && y=1; shift; done\nif [[ -n "$y" ]]; then echo "ssh-ed25519 AAAA derived"; else touch "$f" "$f.pub"; fi\n' "$guard" > "$EV/ssh-keygen"
cat > "$EV/gh" <<'STUB'
#!/bin/bash
echo JUNK-from-gh
if [[ "$1" == ssh-key ]]; then echo "$3" >> "$EV_LOG.added"; [[ -n "${GH_NOADD:-}" ]] || touch "$EV_LOG.keyed"; exit 0; fi
if [[ "$1" == auth && "$2" == login ]]; then
    echo $$ > "$EV_LOG.ghpid"
    if [[ -n "${GH_OLD:-}" ]]; then
        echo "! First copy your one-time code: ABCD-1234"
    else
        echo "! One-time code (463F-8C99) copied to clipboard"
    fi
    echo "Open this URL to continue in your web browser: https://github.com/login/device"
    sleep "${GH_SLEEP:-0.5}"; touch "$EV_LOG.authed"; [[ -n "${GH_NOKEY:-}" ]] || touch "$EV_LOG.keyed"; exit 0
fi
if [[ "$1" == auth && "$2" == status ]]; then [[ -f "$EV_LOG.authed" ]]; exit; fi
if [[ "$1" == auth && "$2" == setup-git ]]; then echo "$*" >> "$EV_LOG.setupgit"; exit 0; fi
exit 0
STUB
}
chmod +x "$EV"/*
# Runs main --events against the stubs; the events file is ev.out, the human output ev.human
# (stdout) and ev.err (stderr). Sets ev_rc. events_bg leaves it running and sets ev_pid.
events_body() {
    set -e
    PATH="$EV:/usr/bin:/bin"; EV_LOG="$WORK/ev.log"; export EV_LOG
    HOME="$WORK/evhome"; TMPDIR="$WORK/evtmp"; export HOME TMPDIR
    TENON_OS="${EV_OS:-Darwin}"; GH_TIMEOUT="${EV_GH_TIMEOUT:-900}"
    # Every path under the scratch dir: nothing here may reach the real engine, runtime or lock.
    PULL_DIR="$WORK/evpull"; STATE_DIR="$WORK/evstate"; LOCK_FILE="$STATE_DIR/run.lock"
    RUNTIME_PY="$WORK/ev-runtime-absent"; LAYER_CACHE="$WORK/evlayers"
    uname() { if [[ "${1:-}" == -m ]]; then echo arm64; else command uname "$@"; fi; }
    sync_engine() { :; }
    install_runtime() {
        [[ -z "${EV_FAIL_RUNTIME:-}" ]] || { error "$EV_FAIL_RUNTIME"; exit 1; }
        # shellcheck disable=SC2016 # the single-quoted program is for the inner bash, which expands it
        [[ -z "${EV_SLEEP_RUNTIME:-}" ]] || bash -c 'echo $$ > "$1"; exec sleep 300' _ "$EV_LOG.sleeppid"
        # shellcheck disable=SC2016 # the single-quoted program is for the inner bash, which expands it
        [[ -z "${EV_SELFKILL_RUNTIME:-}" ]] || bash -c 'kill -TERM $$' || exit $?
    }
    install_galaxy_collections() { [[ -z "${EV_STALE:-}" ]] || error "stale warning"; }
    # Events mode must stop at the command: none of these may run.
    offer_restore() { echo offer_restore >> "$EV_LOG.called"; }; choose_layers() { echo choose_layers >> "$EV_LOG.called"; }
    clone_layers() { echo clone_layers >> "$EV_LOG.called"; }; run_setup() { echo run_setup >> "$EV_LOG.called"; }
    offer_backup() { echo offer_backup >> "$EV_LOG.called"; }; run_playbook() { echo run_playbook >> "$EV_LOG.called"; }
    render_cli() {
        [[ -z "${EV_STALE:-}" ]] || exit 1
        echo "${SUDO[*]}" > "$EV_LOG.sudo"; cat | wc -c | tr -d ' ' > "$EV_LOG.stdin"
    }
    MACHINE_FILE="${EV_MACHINE:-$WORK/no-such-machine.yml}"
    main "$@"
}
events_run() {
    rm -f "$WORK"/ev.log*; : > "$WORK/ev.log"
    ev_rc=0
    ( events_body --events "$WORK/ev.out" "$@" ) >"$WORK/ev.human" 2>"$WORK/ev.err" <<< "typed input" || ev_rc=$?
}
events_bg() {
    rm -f "$WORK"/ev.log*; : > "$WORK/ev.log"
    ( events_body --events "$WORK/ev.out" ) >"$WORK/ev.human" 2>"$WORK/ev.err" < /dev/null &
    ev_pid=$!
}
# "summary": one token per event; "error": the last error event's message. Fails on any non-JSON line or schema != 1.
ev_read() {
    "${TENON_PY:-python3}" - "$1" "$WORK/ev.out" <<'PY'
import json, sys
mode, path = sys.argv[1:]
events = [json.loads(line) for line in open(path, encoding="utf-8").read().splitlines()]
assert events and all(e["schema"] == 1 for e in events), events
if mode == "error":
    print([e["message"] for e in events if e["type"] == "error"][-1], end="")
else:
    tokens = []
    for e in events:
        if e["type"] == "step": tokens.append(f"{e['id']}/{e['status']}")
        elif e["type"] == "needs-user": tokens.append(f"needs-user/{e['kind']}/{e['code']}/{e['url']}")
        elif e["type"] == "error": tokens.append(f"error/{e['exit']}")
        else: tokens.append(e["type"])
    print(" ".join(tokens), end="")
PY
}
steps="sudo clt homebrew prereqs"
expected=""
for s in $steps; do expected="$expected $s/start $s/ok"; done
expected="${expected# } github/start needs-user/gh-device-code/463F-8C99/https://github.com/login/device github/ok"
for s in engine runtime collections cli; do expected="$expected $s/start $s/ok"; done
events_run
assert_eq "--events FILE: every line of the file is JSON with schema 1, steps in order ending at cli, the real gh 2.106 device code parsed, then one done (a stub's forged done on stdout is not in it)" "0|$expected done" "$ev_rc|$(ev_read summary)"
assert_eq "  gh auth setup-git ran once after login, for github.com" "auth setup-git --hostname github.com" "$(cat "$WORK/ev.log.setupgit" 2>/dev/null)"
assert_eq "  it ran with no machine.yml and no answers, and never reached layers, setup, apply or the backup offer" "0|none" \
    "$([[ -e "$WORK/no-such-machine.yml" ]] && echo 1 || echo 0)|$([[ -e "$WORK/ev.log.called" ]] && cat "$WORK/ev.log.called" || echo none)"
assert_eq "  human output is on stdout, none of it in the events file; the file is private and ends on a complete line" "1|0|600|" \
    "$([[ "$(<"$WORK/ev.human")" == *"Workstation Setup"* ]] && echo 1)|$(grep -c 'Workstation Setup' "$WORK/ev.out")|$(file_mode "$WORK/ev.out")|$(tail -c 1 "$WORK/ev.out")"
assert_eq "  a child's junk on stdout (and a forged event) stays out of the events file" "1|0" \
    "$([[ "$(<"$WORK/ev.human")" == *JUNK-from-brew* ]] && echo 1)|$(grep -c JUNK "$WORK/ev.out")"
printf 'stale junk\n' > "$WORK/ev.out"; chmod 644 "$WORK/ev.out"
events_run
assert_eq "  an existing file is truncated and made 0600" "0|600" "$ev_rc|$(file_mode "$WORK/ev.out")"
assert_eq "  no terminal input: stdin is /dev/null, and sudo is -n without an askpass" "0|sudo -n" "$(<"$WORK/ev.log.stdin")|$(<"$WORK/ev.log.sudo")"
rm -rf "$WORK/evhome/.ssh"
GH_NOKEY=1 events_run
assert_eq "  gh without a key (it uploads none without a terminal): bootstrap generates one and uploads it" "1|1" \
    "$([[ -f "$WORK/evhome/.ssh/id_ed25519.pub" ]] && echo 1)|$([[ -f "$WORK/ev.log.keyed" ]] && echo 1)"
rm -rf "$WORK/evhome/.ssh"

# Key selection: only the default identities, an existing private key is never replaced.
mkdir -p "$WORK/evhome/.ssh"; printf 'PRIVATE' > "$WORK/evhome/.ssh/id_ed25519"
GH_NOKEY=1 events_run
assert_eq "  an existing private key without .pub: the .pub is derived, the key untouched" "1|PRIVATE|$WORK/evhome/.ssh/id_ed25519.pub" \
    "$([[ "$(<"$WORK/evhome/.ssh/id_ed25519.pub")" == *derived* ]] && echo 1)|$(<"$WORK/evhome/.ssh/id_ed25519")|$(<"$WORK/ev.log.added")"
rm -rf "$WORK/evhome/.ssh"; mkdir -p "$WORK/evhome/.ssh"
printf 'PRIVATE' > "$WORK/evhome/.ssh/id_rsa"; printf 'ssh-rsa AAAA mine' > "$WORK/evhome/.ssh/id_rsa.pub"
GH_NOKEY=1 events_run
assert_eq "  an existing default key is used as it is, nothing generated" "$WORK/evhome/.ssh/id_rsa.pub|ssh-rsa AAAA mine|no" \
    "$(<"$WORK/ev.log.added")|$(<"$WORK/evhome/.ssh/id_rsa.pub")|$([[ -e "$WORK/evhome/.ssh/id_ed25519" ]] && echo yes || echo no)"
rm -rf "$WORK/evhome/.ssh"; mkdir -p "$WORK/evhome/.ssh"
printf 'ssh-ed25519 AAAA cert' > "$WORK/evhome/.ssh/id_ed25519-cert.pub"; printf 'ssh-ed25519 AAAA work' > "$WORK/evhome/.ssh/work.pub"
GH_NOKEY=1 events_run
assert_eq "  a non-default or certificate .pub is ignored: a default key is generated and uploaded" "$WORK/evhome/.ssh/id_ed25519.pub" "$(<"$WORK/ev.log.added")"
rm -rf "$WORK/evhome/.ssh"
GH_NOKEY=1 GH_NOADD=1 events_run
assert_eq "  SSH still refused after the upload: github fails, naming the key path" "1|1" \
    "$([[ "$(ev_read summary)" == *"github/fail error/1" ]] && echo 1)|$([[ "$(ev_read error)" == *"$WORK/evhome/.ssh/id_ed25519"* ]] && echo 1)"
rm -rf "$WORK/evhome/.ssh"
GH_OLD=1 events_run
assert_eq "  the older gh line (First copy your one-time code: X) still parses" "1" \
    "$([[ "$(ev_read summary)" == *"needs-user/gh-device-code/ABCD-1234/https://github.com/login/device"* ]] && echo 1)"
assert_eq "  complete_lines drops a half-written last line" "x" "$(printf 'x\nOne-time code (AB' > "$WORK/partial"; complete_lines "$WORK/partial")"

# SIGTERM while waiting for the device code: gh stopped, log removed, exactly one error event.
GH_SLEEP=30 events_bg
for _ in $(seq 1 100); do grep -q needs-user "$WORK/ev.out" 2>/dev/null && break; sleep 0.1; done
ghpid="$(<"$WORK/ev.log.ghpid")"
kill -TERM "$ev_pid"; ev_rc=0; wait "$ev_pid" || ev_rc=$?
sleep 0.3
assert_eq "  SIGTERM during the device-code wait exits 130 with one error event, gh gone, log removed" "130|1|gone|0" \
    "$ev_rc|$(grep -c '"type":"error"' "$WORK/ev.out")|$(kill -0 "$ghpid" 2>/dev/null && echo alive || echo gone)|$(find "$WORK/evtmp" -type f | wc -l | tr -d ' ')"

# The wait is capped (15 minutes by default): gh is killed and the step fails.
GH_SLEEP=30 EV_GH_TIMEOUT=1 events_run
ghpid="$(<"$WORK/ev.log.ghpid")"
assert_eq "  an unentered code times out: github fails, error 1, gh killed" "1|1|gone" \
    "$ev_rc|$([[ "$(ev_read summary)" == *"github/fail error/1" ]] && echo 1)|$(kill -0 "$ghpid" 2>/dev/null && echo alive || echo gone)"

SUDO_ASKPASS=/ui/askpass TENON_SUDO_PASSWORD=good events_run
assert_eq "  SUDO_ASKPASS and NONINTERACTIVE=1 reach the installers" "1" \
    "$([[ "$(<"$WORK/ev.log")" == *"brew install yq askpass=/ui/askpass noninteractive=1"* ]] && echo 1)"
SUDO_ASKPASS=/ui/askpass TENON_SUDO_PASSWORD=bad events_run
assert_eq "  a wrong sudo password exits 65 with an error event, before anything is installed" "65|sudo/start sudo/fail error/65|0" \
    "$ev_rc|$(ev_read summary)|$(wc -c < "$WORK/ev.log" | tr -d ' ')"

events_run --answers "$WORK/answers.yml"
assert_eq "  --events with --answers is refused: exit 64, message on stderr, no step" "64|1" "$ev_rc|$([[ "$(<"$WORK/ev.err")" == *"takes no --answers"* ]] && echo 1)"

EV_FAIL_RUNTIME=$'bad "quote" \\ back\nnew line\ttab' events_run
assert_eq "  a failing step reports fail, then error with the exit code, and exits non-zero" "1|1" \
    "$ev_rc|$([[ "$(ev_read summary)" == *"runtime/start runtime/fail error/1" ]] && echo 1)"
assert_eq "  a message with quotes, backslashes, newlines and tabs stays valid JSON and round-trips" \
    $'bad "quote" \\ back\nnew line\ttab' "$(ev_read error)"
EV_FAIL_RUNTIME=$'bad \xff byte' events_run
assert_eq "  invalid UTF-8 in a message is dropped, so the line stays valid JSON" "bad  byte" "$(ev_read error)"
EV_STALE=1 events_run
assert_eq "  an error from an earlier step is not reported for a later failure" "Installing the tenon command failed" "$(ev_read error)"
assert_eq "  the clt step emits skip only when the tools are missing" "1" \
    "$(printf '#!/bin/bash\nexit 1\n' > "$EV/xcode-select"; events_run; [[ "$(ev_read summary)" == *"sudo/ok clt/skip homebrew/start"* ]] && echo 1)"
printf '#!/bin/bash\nexit 0\n' > "$EV/xcode-select"

# Refusals before any events file exists go to stderr with exit 64.
( events_body --events "$WORK/no-such-dir/ev.out" ) >"$WORK/ev.human" 2>"$WORK/ev.err" </dev/null; rc_dir=$?
( events_body --events ) >"$WORK/ev.human" 2>"$WORK/ev.err" </dev/null; rc_arg=$?
assert_eq "--events with a missing directory or no file exits 64 on stderr, creating nothing" "64|64|1" \
    "$rc_dir|$rc_arg|$([[ ! -e "$WORK/no-such-dir" ]] && echo 1)"
rm -f "$WORK/ev.out"
EV_OS=Linux events_run
assert_eq "--events on Linux exits 64 with a clear message and writes no events file" "64|1|1" \
    "$ev_rc|$([[ "$(<"$WORK/ev.err")" == *"only supported on macOS"* ]] && echo 1)|$([[ ! -e "$WORK/ev.out" ]] && echo 1)"

# Cancel: the UI starts bootstrap as a session (process-group) leader and sends SIGTERM to the group. A
# foreground child (a long sleep) dies with it, bootstrap exits 130 with exactly one terminal error event
# (and no done), and nothing in the group survives.
{ echo 'export TENON_BOOTSTRAP_LIB=1'; echo "source '$REPO_ROOT/bootstrap.sh'"; echo 'set +e'; declare -f events_body; echo 'events_body "$@"'; } > "$WORK/launch.sh"
rm -f "$WORK"/ev.log*; : > "$WORK/ev.log"
export EV WORK
cancel="$(EV_SLEEP_RUNTIME=1 "$TENON_PY" - "$WORK/launch.sh" "$WORK/ev.out" "$WORK/answers.yml" "$WORK/ev.log.sleeppid" "$WORK/ev.human" <<'PY'
import json, os, signal, subprocess, sys, time
launch, events, answers, sleepfile, human = sys.argv[1:]
proc = subprocess.Popen(["bash", launch, "--events", events], start_new_session=True,
                        stdin=subprocess.DEVNULL, stdout=open(human, "w"), stderr=subprocess.STDOUT)
deadline = time.time() + 30
child = None
while time.time() < deadline:
    if os.path.exists(sleepfile):
        text = open(sleepfile).read()
        if text.endswith("\n") and text.strip().isdigit():
            child = int(text)
            break
    time.sleep(0.1)
if child is None:
    proc.kill()
    sys.exit(f"the stub child never wrote a complete pid file at {sleepfile}")
os.killpg(proc.pid, signal.SIGTERM)
rc = proc.wait(timeout=30)

def gone(check):
    for _ in range(50):
        try:
            check()
        except ProcessLookupError:
            return "gone"
        time.sleep(0.1)
    return "alive"

child_state = gone(lambda: os.kill(child, 0))
group_state = gone(lambda: os.killpg(proc.pid, 0))
types = [json.loads(line)["type"] for line in open(events).read().splitlines()]
print(f"{rc}|{child_state}|{group_state}|{types.count('error')}|{types.count('done')}|{types[-1]}", end="")
PY
)"
assert_eq "cancel: SIGTERM to the process group exits 130, kills the foreground child, leaves one error event and no done" "130|gone|gone|1|0|error" "$cancel"

# A child that dies of SIGTERM by itself (no cancel) is a real failure with its own status, not a cancel.
EV_SELFKILL_RUNTIME=1 events_run
assert_eq "a child killed by SIGTERM without a cancel reports its real status (143), not 130" "143|1" \
    "$ev_rc|$([[ "$(ev_read summary)" == *"runtime/start runtime/fail error/143" ]] && echo 1)"

# The events path itself: a symlink, a file someone else owns, or a place that cannot be written is exit 64 on stderr.
ln -sf "$WORK/elsewhere" "$WORK/ev-link"
( events_body --events "$WORK/ev-link" ) >"$WORK/ev.human" 2>"$WORK/ev.err" </dev/null; rc_link=$?
link_msg="$([[ "$(<"$WORK/ev.err")" == *"is a symlink"* ]] && echo 1)"
( events_body --events /etc/hosts ) >"$WORK/ev.human" 2>"$WORK/ev.err" </dev/null; rc_foreign=$?
foreign_msg="$([[ "$(<"$WORK/ev.err")" == *"regular file you own"* ]] && echo 1)"
mkdir -p "$WORK/ro-dir"; chmod 555 "$WORK/ro-dir"
( events_body --events "$WORK/ro-dir/ev.out" ) >"$WORK/ev.human" 2>"$WORK/ev.err" </dev/null; rc_ro=$?
ro_msg="$([[ "$(<"$WORK/ev.err")" == *"Cannot write the events file"* ]] && echo 1)"
chmod 755 "$WORK/ro-dir"
assert_eq "a symlinked, foreign-owned or unwritable events path exits 64 with a message, writing nothing" "64|1|64|1|64|1|1" \
    "$rc_link|$link_msg|$rc_foreign|$foreign_msg|$rc_ro|$ro_msg|$([[ ! -e "$WORK/elsewhere" ]] && echo 1)"
# ── The admin password reaches only the commands that need it ──
echo "==> bootstrap sudo password scope"
PWB="$WORK/pw-bin"; mkdir -p "$PWB" "$WORK/hb/bin" "$WORK/pwhome"
export PW_LOG="$WORK/pw.log"
# shellcheck disable=SC2016 # the stubs expand their own variables when they run
{
rec='echo "$(basename "$0")=${TENON_SUDO_PASSWORD-UNSET}" >> "$PW_LOG"'
for n in git gh uv sudo ansible-pull yq; do printf '#!/bin/bash\n%s\nexit 0\n' "$rec" > "$PWB/$n"; done
printf '#!/bin/bash\necho "tenon-$1=${TENON_SUDO_PASSWORD-UNSET}" >> "$PW_LOG"\nexit 0\n' > "$PWB/tenon"
printf '#!/bin/bash\n%s\necho '"'"'echo "installer=${TENON_SUDO_PASSWORD-UNSET}" >> "$PW_LOG"; sudo -A true'"'"'\n' "$rec" > "$PWB/curl"
printf '#!/bin/bash\nexit 0\n' > "$WORK/hb/bin/brew"
}
chmod +x "$PWB"/* "$WORK/hb/bin/brew"
# The real install_homebrew, check_askpass, render_cli and run_playbook against recording stubs, with the
# password in bootstrap's environment as the UI (events) or a caller (terminal) would pass it.
pw_main() {
    (
        export TENON_SUDO_PASSWORD=envpw SUDO_ASKPASS=/ui/askpass
        PATH="$PWB:/usr/bin:/bin"; HOME="$WORK/pwhome"; export HOME
        TENON_OS=Darwin; HOMEBREW_PREFIX="$WORK/hb"; TENON_BIN_DIR="$PWB"; RUNTIME_BIN="$PWB"
        MACHINE_FILE="$WORK/no-such-pw.yml"
        uname() { if [[ "${1:-}" == -m ]]; then echo arm64; else command uname "$@"; fi; }
        reattach_stdin() { INTERACTIVE=1; }; install_xcode_clt() { :; }
        ensure_prereqs() { git --version; gh --version; uv --version; }
        sync_engine() { git clone x; }; install_runtime() { uv tool install x; }; install_galaxy_collections() { :; }
        take_run_lock() { :; }; release_run_lock() { :; }
        offer_restore() { :; }; choose_layers() { :; }; clone_layers() { :; }; offer_backup() { :; }
        main "$@"
    ) >"$WORK/pw.human" 2>&1
}
pw_report() { printf '%s|%s' "$(grep -v '=UNSET$' "$PW_LOG" | sort -u | paste -sd, -)" "$(grep '=UNSET$' "$PW_LOG" | sed 's/=UNSET//' | sort -u | paste -sd, -)"; }
: > "$PW_LOG"; rm -f "$WORK/pw.ev"
pw_main --events "$WORK/pw.ev" </dev/null || fail "events run with a password in the environment failed: $(<"$WORK/pw.human")"
assert_eq "events: only sudo and Homebrew's installer receive the password; curl, git, gh, uv and ansible-pull do not" \
    "installer=envpw,sudo=envpw|ansible-pull,curl,gh,git,uv" "$(pw_report)"
: > "$PW_LOG"
printf 'n\ntyped\n' | pw_main || fail "terminal run with a password in the environment failed: $(<"$WORK/pw.human")"
assert_eq "terminal: the installer and sudo get the inherited password, apply the typed one, nothing else gets any" \
    "installer=envpw,sudo=envpw,tenon-apply=typed|ansible-pull,curl,gh,git,tenon-log,tenon-setup,uv" "$(pw_report)"

# ── The engine from one SSH clone, against a fork, with raw.githubusercontent unreachable ──
echo "==> bootstrap engine clone and run lock"
FX="$WORK/fx"; mkdir -p "$FX/bin" "$FX/seed"
FXCORE="$(yq -r '.ansible_core' "$REPO_ROOT/runtime.yml")"
git init -q -b main "$FX/seed"
mkdir -p "$FX/seed/scripts"
cp "$REPO_ROOT/runtime.yml" "$REPO_ROOT/requirements.yml" "$REPO_ROOT/local.yml" "$FX/seed/"
cp "$REPO_ROOT/scripts/tenon_machine.py" "$REPO_ROOT/scripts/tenon-layers" "$REPO_ROOT/scripts/tenon-machine" "$FX/seed/scripts/"
fx_commit() { git -C "$FX/seed" add -A; git -C "$FX/seed" -c user.email=t@t -c user.name=t commit -qm "$1"; git -C "$FX/seed" push -q "$FX/fork.git" HEAD:main; }
git init -q -b main --bare "$FX/fork.git"
fx_commit one
git -C "$FX/seed" tag v1; git -C "$FX/seed" push -q "$FX/fork.git" v1
git init -q -b main "$FX/layer-seed"
printf 'name: lay\nschema_version: 2\n' > "$FX/layer-seed/layer.yml"
git -C "$FX/layer-seed" add -A; git -C "$FX/layer-seed" -c user.email=t@t -c user.name=t commit -qm layer
git clone -q --bare "$FX/layer-seed" "$FX/layer.git"
# Stubs for everything that would touch the network, the system or the real machine.
# shellcheck disable=SC2016 # the stubs expand their own variables when they run
{
printf '#!/bin/bash\necho "curl $*" >> "$FX_LOG.curl"\nexit 22\n' > "$FX/bin/curl"
printf '#!/bin/bash\necho "brew $*" >> "$FX_LOG"\n' > "$FX/bin/brew"
printf '#!/bin/bash\nexit 0\n' > "$FX/bin/gh"
printf '#!/bin/bash\nexit 0\n' > "$FX/bin/xcode-select"
cat > "$FX/bin/uv" <<STUB
#!/bin/bash
echo "uv \$* engine=\$([[ -f "\$HOME/.ansible/pull/tenon/runtime.yml" ]] && echo yes || echo no)" >> "\$FX_LOG"
if [[ "\$1 \$2" == "tool install" ]]; then
    mkdir -p "\$UV_TOOL_BIN_DIR" "\$UV_TOOL_DIR/ansible-core/bin"
    printf '#!/bin/bash\nexec "%s" "\$@"\n' "$TENON_PY" > "\$UV_TOOL_DIR/ansible-core/bin/python"
    printf '#!/bin/bash\necho "ansible [core $FXCORE]"\n' > "\$UV_TOOL_BIN_DIR/ansible"
    printf '#!/bin/bash\necho "ansible-pull \$*" >> "%s"\n' "\$FX_LOG" > "\$UV_TOOL_BIN_DIR/ansible-pull"
    printf '#!/bin/bash\necho "ansible-galaxy \$*" >> "%s"\n' "\$FX_LOG" > "\$UV_TOOL_BIN_DIR/ansible-galaxy"
    chmod +x "\$UV_TOOL_DIR/ansible-core/bin/python" "\$UV_TOOL_BIN_DIR"/*
fi
STUB
}
chmod +x "$FX"/bin/*
# One bootstrap run in a scratch HOME (bootstrap computes every path from it): the fork is
# git@github.com:acme/tenon.git, redirected to the local bare repo; any proxied request dies.
# Env: FX_HOME, FX_BRANCH. Sets fx_rc; stdout -> fx.out, stderr -> fx.err.
fx_run() {
    mkdir -p "$FX_HOME/.local/bin" "$FX_HOME/.config/tenon"
    # shellcheck disable=SC2016
    [[ -x "$FX_HOME/.local/bin/tenon" ]] || printf '#!/bin/bash\necho "tenon $*" >> "$FX_LOG"\n' > "$FX_HOME/.local/bin/tenon"
    chmod +x "$FX_HOME/.local/bin/tenon"
    [[ -f "$FX_HOME/.config/tenon/machine.yml" ]] || printf -- '---\nlayers:\n  - name: "lay"\n    repo: "%s"\n    priority: 10\n' "$FX/layer.git" > "$FX_HOME/.config/tenon/machine.yml"
    fx_rc=0
    # shellcheck disable=SC2016 # the single-quoted program is for the inner bash, which expands it
    env HOME="$FX_HOME" PATH="$FX/bin:$PATH" FX_LOG="$FX_HOME/fx.log" HTTPS_PROXY=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9 \
        GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$FX/fork.git.insteadOf" GIT_CONFIG_VALUE_0="git@github.com:acme/tenon.git" \
        BOOTSTRAP_OWNER=acme BOOTSTRAP_BRANCH="${FX_BRANCH:-main}" TENON_BOOTSTRAP_LIB=1 \
        bash -c 'source "$1"; shift; TENON_OS=Darwin; HOMEBREW_PREFIX="$HOME/brew"
                 uname() { if [[ "${1:-}" == -m ]]; then echo arm64; else command uname "$@"; fi; }
                 main "$@"' _ "$REPO_ROOT/bootstrap.sh" "$@" >"$WORK/fx.out" 2>"$WORK/fx.err" </dev/null || fx_rc=$?
}
fx_head() { git -C "$1/.ansible/pull/tenon" rev-parse HEAD; }
fx_branch() { git -C "$1/.ansible/pull/tenon" symbolic-ref -q --short HEAD || echo detached; }

FX_HOME="$FX/home1"; FX_LOG="$FX_HOME/fx.log"
fx_run --answers "$WORK/answers.yml"
assert_eq "a fresh bootstrap against a fork reaches the end with raw.githubusercontent unreachable" "0|$(git -C "$FX/fork.git" rev-parse main)" \
    "$fx_rc|$(fx_head "$FX_HOME")"
assert_eq "  nothing was downloaded: no curl call at all (Homebrew is present)" "none" "$([[ -s "$FX_HOME/fx.log.curl" ]] && cat "$FX_HOME/fx.log.curl" || echo none)"
assert_eq "  the runtime and collections came from the clone: it existed when uv ran" "1|1" \
    "$(grep -c 'uv tool install .* engine=yes' "$FX_HOME/fx.log" | tr -d ' ')|$(grep -c "ansible-galaxy collection install -r $FX_HOME/.ansible/pull/tenon/requirements.yml" "$FX_HOME/fx.log" | tr -d ' ')"
assert_eq "  a first install skips the lock at the engine step and says why" "1" \
    "$([[ "$(<"$WORK/fx.out")" == *"First install: no runtime and no scheduled runs yet"* ]] && echo 1)"
assert_eq "  the command is rendered from the clone, then setup and apply run through it" "1|1|1" \
    "$(grep -c 'ansible-pull -U git@github.com:acme/tenon.git -C main -d '"$FX_HOME"'/.ansible/pull/tenon ' "$FX_HOME/fx.log" | tr -d ' ')|$(grep -c "^tenon setup --answers $WORK/answers.yml\$" "$FX_HOME/fx.log" | tr -d ' ')|$(grep -c '^tenon apply$' "$FX_HOME/fx.log" | tr -d ' ')"

# Re-run: idempotent, moves to the new commit, repairs a modified tree, takes the lock, reinstalls nothing.
echo "# local edit" >> "$FX_HOME/.ansible/pull/tenon/local.yml"
printf 'three\n' > "$FX/seed/f"; fx_commit two
installs_before="$(grep -c 'uv tool install' "$FX_HOME/fx.log")"
fx_run --answers "$WORK/answers.yml"
assert_eq "a re-run moves the clone to the fork's new commit and discards a local edit" "0|$(git -C "$FX/fork.git" rev-parse main)|" \
    "$fx_rc|$(fx_head "$FX_HOME")|$(git -C "$FX_HOME/.ansible/pull/tenon" status --porcelain)"
assert_eq "  the runtime is not reinstalled, and no lock-skip line (the lock is taken)" "$installs_before|0" \
    "$(grep -c 'uv tool install' "$FX_HOME/fx.log")|$(grep -c 'First install' "$WORK/fx.out")"
fx_run --answers "$WORK/answers.yml"
assert_eq "  an immediate second re-run changes nothing" "0|$(git -C "$FX/fork.git" rev-parse main)" "$fx_rc|$(fx_head "$FX_HOME")"
assert_eq "  the lock was taken, and is free again afterwards (setup and apply take it themselves)" "1|free" \
    "$([[ -f "$FX_HOME/.local/state/tenon/run.lock" ]] && echo 1)|$("$TENON_PY" -c 'import fcntl, sys
f = open(sys.argv[1], "a")
try:
    fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    print("free")
except BlockingIOError:
    print("held")' "$FX_HOME/.local/state/tenon/run.lock")"

# Re-bootstrap while a run holds the lock: 75, and the engine checkout is not touched.
printf 'four\n' > "$FX/seed/f"; fx_commit three
before="$(fx_head "$FX_HOME")"
"$TENON_PY" -c 'import fcntl, sys, time
f = open(sys.argv[1], "a")
fcntl.flock(f, fcntl.LOCK_EX)
print("held", flush=True)
time.sleep(60)' "$FX_HOME/.local/state/tenon/run.lock" > "$WORK/holder.out" &
holder=$!
for _ in $(seq 1 50); do [[ -s "$WORK/holder.out" ]] && break; sleep 0.1; done
fx_run --events "$WORK/ev.out"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
assert_eq "a re-bootstrap while the lock is held exits 75 with an error event, before touching the checkout" "75|engine/fail error/75|$before" \
    "$fx_rc|$(ev_read summary | sed 's/.*\(engine\/fail error\/75\)$/\1/')|$(fx_head "$FX_HOME")"

# A tag pin stays pinned: the clone is detached at the tag, a re-run keeps it there while
# the fork moves on, and the tag reaches the command's own pull and the play.
FX_HOME="$FX/home2"; FX_LOG="$FX_HOME/fx.log"; FX_BRANCH=v1
fx_run --answers "$WORK/answers.yml"
fx_run --answers "$WORK/answers.yml"
assert_eq "a tag-pinned bootstrap stays on the tag across a re-run" "0|$(git -C "$FX/fork.git" rev-parse 'v1^{commit}')|detached" \
    "$fx_rc|$(fx_head "$FX_HOME")|$(fx_branch "$FX_HOME")"
assert_eq "  and renders the command pinned to it" "2" \
    "$(grep -c -- '-C v1 -d .* -e tenon_repo_branch=v1 ' "$FX_HOME/fx.log" | tr -d ' ')"
FX_BRANCH=main

# A runtime that exists but is broken must not stop bootstrap from repairing it: the lock is skipped with a warning.
FX_HOME="$FX/home1"; FX_LOG="$FX_HOME/fx.log"
rt="$FX_HOME/.local/share/tenon/runtime"
printf '#!/bin/bash\nexit 3\n' > "$rt/tools/ansible-core/bin/python"; rm -f "$rt/bin/ansible"
installs_before="$(grep -c 'uv tool install' "$FX_HOME/fx.log")"
fx_run --answers "$WORK/answers.yml"
assert_eq "a broken runtime is reinstalled, with a warning and no lock, not a hard stop" "0|$((installs_before + 1))|1" \
    "$fx_rc|$(grep -c 'uv tool install' "$FX_HOME/fx.log")|$([[ "$(<"$WORK/fx.out")" == *"is not usable"* ]] && echo 1)"
fx_run --answers "$WORK/answers.yml"
assert_eq "  and the next run is back to normal (lock taken, nothing reinstalled)" "0|$((installs_before + 1))|0" \
    "$fx_rc|$(grep -c 'uv tool install' "$FX_HOME/fx.log")|$(grep -c 'is not usable' "$WORK/fx.out")"

# An interrupted clone leaves a directory without .git: it is replaced, not mistaken for an access problem.
FX_HOME="$FX/home3"; FX_LOG="$FX_HOME/fx.log"
mkdir -p "$FX_HOME/.ansible/pull/tenon"; printf 'junk' > "$FX_HOME/.ansible/pull/tenon/partial"
fx_run --answers "$WORK/answers.yml"
assert_eq "a pull directory without .git is removed and cloned afresh" "0|$(git -C "$FX/fork.git" rev-parse main)|1" \
    "$fx_rc|$(fx_head "$FX_HOME")|$([[ "$(<"$WORK/fx.out")" == *"Removing the incomplete engine checkout"* ]] && echo 1)"

# A ref that is no branch or tag keeps git's own reason, and says a sha is not supported.
FX_HOME="$FX/home4"; FX_LOG="$FX_HOME/fx.log"; FX_BRANCH=nosuch
fx_run --answers "$WORK/answers.yml"
assert_eq "a clone of an unknown ref fails with git's reason and the branch-or-tag hint" "1|1|1" \
    "$fx_rc|$([[ "$(<"$WORK/fx.out")$(<"$WORK/fx.err")" == *"git said:"*"nosuch"* ]] && echo 1)|$([[ "$(<"$WORK/fx.out")$(<"$WORK/fx.err")" == *"a sha is not supported"* ]] && echo 1)"
FX_BRANCH=main

# A fetch that fails is an error with git's reason, and an error event in events mode; a deleted remote branch is pruned.
FX_HOME="$FX/home1"; FX_LOG="$FX_HOME/fx.log"
git -C "$FX/seed" push -q "$FX/fork.git" HEAD:refs/heads/side
fx_run --answers "$WORK/answers.yml"
had="$(git -C "$FX_HOME/.ansible/pull/tenon" branch -r | grep -c 'origin/side')"
git -C "$FX/seed" push -q "$FX/fork.git" --delete side
fx_run --answers "$WORK/answers.yml"
assert_eq "a re-run prunes remote branches the fork deleted" "1|0" \
    "$had|$(git -C "$FX_HOME/.ansible/pull/tenon" branch -r | grep -c 'origin/side')"
printf 'five\n' > "$FX/seed/f"; fx_commit four
touch "$FX_HOME/.ansible/pull/tenon/.git/refs/remotes/origin/main.lock"
fx_run --events "$WORK/ev.out"
rm -f "$FX_HOME/.ansible/pull/tenon/.git/refs/remotes/origin/main.lock"
assert_eq "a failing fetch exits 1 with an engine/fail and an error event naming the fetch" "1|1|1" \
    "$fx_rc|$([[ "$(ev_read summary)" == *"engine/fail error/1" ]] && echo 1)|$([[ "$(ev_read error)" == *"Cannot fetch"* ]] && echo 1)"

# Linux: login and clones need ssh, so the prerequisites install openssh when it is missing (install-only, no -Sy).
LX="$WORK/lx-bin"; mkdir -p "$LX"
# shellcheck disable=SC2016
{
printf '#!/bin/bash\necho "pacman $*" >> "$LX_LOG"\n' > "$LX/pacman"
printf '#!/bin/bash\nexec "$@"\n' > "$LX/sudo"
printf '#!/bin/bash\necho "yq (https://github.com/mikefarah/yq/) version v4"\n' > "$LX/yq"
for tool in git gh uv; do printf '#!/bin/bash\nexit 0\n' > "$LX/$tool"; done
}
chmod +x "$LX"/*
( PATH="$LX"; export LX_LOG="$WORK/lx.log"; TENON_OS=Linux; SUDO=(sudo); ensure_prereqs_pacman ) >"$WORK/lx.out" 2>&1
[[ -f "$WORK/lx.log" ]] || cat "$WORK/lx.out" >&2
assert_eq "Linux prerequisites install openssh when ssh is missing, with --needed and never -Sy" "pacman -S --needed openssh" "$(<"$WORK/lx.log")"
echo
if [[ "$FAILURES" -gt 0 ]]; then
    echo "bootstrap tests: ${FAILURES} failure(s)" >&2
    exit 1
fi
echo "bootstrap tests passed"
