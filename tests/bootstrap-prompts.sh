#!/bin/bash
# Regression tests for what bootstrap.sh still owns: the restore offer, the hand-offs
# to the module and to the `tenon` command (layers stage, setup, apply), the
# checkout detection and the fork override. The prompts themselves live in
# `tenon setup` and are tested by tests/setup.py.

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
assert_eq "the layers stage runs the module's setup --stage layers, forwarding --answers" \
    "run_module setup --stage layers|run_module setup --stage layers --answers $WORK/answers.yml" \
    "$(paste -sd'|' "$WORK/layers.out")"

# run_module itself: the module's flags come after its subcommand and carry the layer cache and platform.
mkdir -p "$WORK/fake-bin"
# shellcheck disable=SC2016 # the stub's $* and $MODULE_ARGS expand when it runs, not here
printf '#!/bin/bash\necho "$*" > "$MODULE_ARGS"\n' > "$WORK/fake-bin/python"
chmod +x "$WORK/fake-bin/python"
( RUNTIME_PY="$WORK/fake-bin/python" MODULE_ARGS="$WORK/module.args" MACHINE_FILE=/m.yml LAYER_CACHE=/cache SCRIPT_DIR="$REPO_ROOT" \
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

# The whole sequence: layers, clone, render, setup, backup offer, apply.
main_order() {
    : > "$ORDER"; : > "$CALLS"
    (
        reattach_stdin() { INTERACTIVE=0; }
        install_xcode_clt() { :; }; install_homebrew() { :; }; ensure_prereqs() { :; }
        install_runtime() { :; }; install_galaxy_collections() { :; }; ensure_gh_auth() { :; }
        offer_restore() { echo "offer_restore" >> "$ORDER"; }
        choose_layers() { echo "choose_layers" >> "$ORDER"; }
        clone_layers() { echo "clone_layers" >> "$ORDER"; }
        offer_backup() { echo "offer_backup" >> "$ORDER"; }
        TENON_BIN_DIR="$WORK/fake-bin" RUNTIME_BIN="$WORK/fake-bin" MACHINE_FILE=/m.yml
        main "$@" >/dev/null 2>&1
    )
    paste -sd'|' "$ORDER" | sed 's/ansible-pull [^|]*/render_cli/'
}
assert_eq "main hands off in order: restore, layers, clone, render, setup --answers, backup offer, apply" \
    "offer_restore|choose_layers|clone_layers|render_cli|tenon setup --answers $WORK/answers.yml|offer_backup|tenon apply" \
    "$(main_order --answers "$WORK/answers.yml")"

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
        BACKUP_CONFIG="$RBACKUP/cfg/backup.yml"
        BACKUP_REPO_DIR="$RBACKUP/clone-$RANDOM"
        MACHINE_FILE="${4:-$WORK/restored-$RANDOM.yml}"
        offer_restore < "$1" >/dev/null 2>&1
        printf '%s' "$ANSWERS_FILE"
    )
}

# The fresh-machine path: no checkout (SCRIPT_DIR empty), so the helper is
# downloaded. file:// stands in for raw.githubusercontent.com.
#   $1 raw base URL; prints "<rc>|<ANSWERS_FILE set?>|<leftover temp files>|<output>"
run_restore_download() {
    mkdir -p "$WORK/dl-tmp"
    (
        INTERACTIVE=1
        ANSWERS_FILE=""
        SCRIPT_DIR=""
        RAW_BASE="$1"
        TMPDIR="$WORK/dl-tmp"
        BACKUP_CONFIG="$RBACKUP/cfg/backup.yml"
        BACKUP_REPO_DIR="$RBACKUP/clone-$RANDOM"
        MACHINE_FILE="$WORK/restored-$RANDOM.yml"
        offer_restore < "$WORK/pick-1" > "$WORK/dl-out" 2>&1; rc=$?
        printf '%s|%s|%s|%s' "$rc" "${ANSWERS_FILE:+set}" \
            "$(find "$WORK/dl-tmp" -type f | wc -l | tr -d ' ')" "$(<"$WORK/dl-out")"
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

# pick-1 is defined above the guards; `run_restore_download` reads it too.
got="$(run_restore_download "file://$REPO_ROOT")"
dl_rc="${got%%|*}"; got="${got#*|}"; dl_set="${got%%|*}"; got="${got#*|}"
dl_tmp="${got%%|*}"; dl_out="${got#*|}"
assert_eq "a downloaded helper restores and leaves no temp file behind" "0|set|0" "$dl_rc|$dl_set|$dl_tmp"
got="$(run_restore_download "file://$WORK/no-such-raw-base")"
dl_rc="${got%%|*}"; got="${got#*|}"; dl_set="${got%%|*}"; got="${got#*|}"
dl_tmp="${got%%|*}"; dl_out="${got#*|}"
assert_eq "an undownloadable helper warns and continues, never fails" "0||0|warned" \
    "$dl_rc|$dl_set|$dl_tmp|$([[ "$dl_out" == *"Could not read the machine backup repo"* ]] && echo warned || echo "$dl_out")"

# ─── Where bootstrap thinks it is running from ───────────────────────────────
# Under `curl | bash` no directory may be trusted (architecture.md, "Bootstrap internals").
assert_eq "a real checkout is trusted" "$REPO_ROOT" \
    "$(resolve_script_dir "$REPO_ROOT/bootstrap.sh")"

# The two invocations with no file behind them. Both must yield nothing, so
# every consumer downloads what it needs instead of reading a stranger's copy.
assert_eq "curl | bash trusts no directory" "" "$(resolve_script_dir "")"
assert_eq "bash <(curl ...) trusts no directory" "" \
    "$(resolve_script_dir "/dev/fd/63")"

# The case that motivated it: a decoy $PWD carrying both marker files. Piping
# from here must still refuse, because nothing was passed to verify.
DECOY="$WORK/decoy"
mkdir -p "$DECOY/scripts"
touch "$DECOY/local.yml" "$DECOY/scripts/tenon-layers" "$DECOY/requirements.yml"
assert_eq "a lookalike \$PWD is not adopted when piped" "" \
    "$(cd "$DECOY" && resolve_script_dir "")"

# A directory missing either marker is not a checkout, however suggestive.
HALF="$WORK/half"
mkdir -p "$HALF/scripts"
touch "$HALF/scripts/tenon-layers"
assert_eq "a directory without local.yml is not a checkout" "" \
    "$(resolve_script_dir "$HALF/bootstrap.sh")"

# ─── Running a fork ──────────────────────────────────────────────────────────
# BOOTSTRAP_OWNER must move the clone URL, the raw-download base and the branch
# together; a half-applied override would clone one repo and fetch from another.
echo "==> bootstrap owner override"
fork="$(BOOTSTRAP_OWNER=acme BOOTSTRAP_BRANCH=v9 bash -c 'source "$1"; printf "%s|%s" "$REPO_URL" "$RAW_BASE"' _ "$REPO_ROOT/bootstrap.sh")"
assert_eq "a fork owner and ref reach every URL" \
    "git@github.com:acme/tenon.git|https://raw.githubusercontent.com/acme/tenon/v9" "$fork"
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

# No prompt or writer is left behind in bash: the questions, presets and the
# machine.yml writer are the module's alone.
for gone in manage_layers gather_answers gather_optional_tools choose_preset ask_select ask_text machine_write write_machine load_merged load_answers_file yaml_quote; do
    if grep -q "^${gone}()" "$REPO_ROOT/bootstrap.sh"; then
        fail "bootstrap.sh no longer defines ${gone}" "it is still defined"
    fi
done
pass "bootstrap.sh defines no prompt or writer function of the old phase 2"

echo
if [[ "$FAILURES" -gt 0 ]]; then
    echo "bootstrap tests: ${FAILURES} failure(s)" >&2
    exit 1
fi
echo "bootstrap tests passed"
