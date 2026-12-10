#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# tenon bootstrap (orchestrator)
#
# Run on a fresh Mac (Apple Silicon) or an Arch-based Linux machine to install
# prerequisites, check out the engine, define/clone content layers, and kick off
# the Ansible playbook. Every engine file comes from one SSH clone of the engine
# repo (`sync_engine`); the only download is Homebrew's installer.
#
#   Phase 0  Prerequisites (Homebrew, yq, git, gh, uv), GitHub login + SSH key, then the engine clone;
#            the pinned runtime and collections are installed from it
#   Phase 1  Layer selection & fetch (`tenon_machine.py setup --stage layers`, then clone to the layer cache)
#   Phase 2  Render the tenon command, then `tenon setup` asks the questions and writes ~/.config/tenon/machine.yml
#   Phase 3  `tenon apply`
#
# Usage: bash <(curl -fsSL <url of this file>)
#    or: ./bootstrap.sh
# ─────────────────────────────────────────────────────────────────────────────

# ─── Locations ────────────────────────────────────────────────────────────────
# Every piece of machine-local state lives under one directory, so "back up this
# machine's answers" is a single `cp -r` and nothing is stranded in $HOME.
CONFIG_DIR="$HOME/.config/tenon"
# THE machine declaration: layers + answers + capability selections. One file
# because it is one decision — capability ids are meaningless without the layer
# registry that defines them, so a backup of half of it restores nothing.
MACHINE_FILE="$CONFIG_DIR/machine.yml"
LAYER_CACHE="$HOME/.local/share/tenon/layers"
# Pinned (ansible-pull's hostname default forks a checkout per network). Must
# match `tenon_pull_dir` in local.yml.
PULL_DIR="$HOME/.ansible/pull/tenon"
# Must match `tenon_runtime_dir` in local.yml; versions come from runtime.yml.
RUNTIME_DIR="$HOME/.local/share/tenon/runtime"
RUNTIME_BIN="$RUNTIME_DIR/bin"
RUNTIME_PY="$RUNTIME_DIR/tools/ansible-core/bin/python"
# Must match `tenon_bin_dir` and `tenon_state_dir` in local.yml; `run.lock` is the lock tenon.j2 takes.
TENON_BIN_DIR="$HOME/.local/bin"
STATE_DIR="$HOME/.local/state/tenon"
LOCK_FILE="$STATE_DIR/run.lock"

# Darwin or Linux; Phase 0 is the only part that differs.
TENON_OS="$(uname -s)"

# Apple silicon prefix (Linuxbrew's elsewhere, matching local.yml). Asserted in
# main() and in the playbook, so this is a constant rather than a `brew --prefix`
# call that must run before Homebrew is installed. Layers reference it as
# `{{ homebrew_prefix }}`.
if [[ "$TENON_OS" == Darwin ]]; then
    HOMEBREW_PREFIX="/opt/homebrew"
else
    HOMEBREW_PREFIX="/home/linuxbrew/.linuxbrew"
fi

# Engine repo, over SSH like every layer: a private fork works once GitHub login
# has put a key on the account. A fork keeps the repo name `tenon` and is selected
# with BOOTSTRAP_OWNER=acme BOOTSTRAP_BRANCH=<branch or tag> bash bootstrap.sh
ORCH_OWNER="${BOOTSTRAP_OWNER:-mauro-lanza}"
ORCH_NAME="tenon"
REPO_URL="git@github.com:${ORCH_OWNER}/${ORCH_NAME}.git"
REPO_BRANCH="${BOOTSTRAP_BRANCH:-main}"

# Highest layer schema_version understood. Duplicates local.yml and
# scripts/tenon-layers, which cannot import from each other;
# check.sh asserts all three agree.
SCHEMA_VERSION_MAX=2

export HOMEBREW_NO_ANALYTICS=1
# One ssh for every git call. ControlPath=none: a ControlPersist master would inherit
# the run lock (fd 9) and outlive bootstrap (docs/architecture.md, "Run lock").
export GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=5 -o ControlPath=none -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o StrictHostKeyChecking=accept-new"

# Mutable run state, declared once so every function can rely on it being set.
INTERACTIVE=1
# --events FILE: never prompt; one JSON object per line appended to FILE, which the UI
# tails. Human output stays on stdout/stderr. See "Bootstrap events" in docs/architecture.md.
EVENTS=0
EVENTS_FILE=""
CANCELLED=0
STEP_ID=""
STEP_MSG=""
ERR_MSG=""
GH_PID=""
GH_LOG=""
SETUP_PLAN=""
# Seconds to wait for the GitHub device code to be entered; the code expires after 15 minutes.
GH_TIMEOUT="${TENON_GH_TIMEOUT:-900}"
# Prefix for the one sudo call bootstrap makes itself: `-A` when the UI supplied an askpass helper, `-n` in events mode without one.
SUDO=(sudo)
# The admin password, never exported: main() moves it out of the environment, and only
# sudo_env hands it to the commands that need it ("Bootstrap events" in docs/architecture.md).
SUDO_PW=""
# Set by --answers, or by offer_restore: skips every prompt (`tenon setup --answers`).
ANSWERS_FILE=""

# Under `curl … | bash` stdin IS the script source, so every `read` would
# consume the unparsed remainder of this file. Re-point stdin at the terminal
# before any prompt. A function, not top-level code, so sourcing this file for
# tests does not hijack the harness's stdin.
reattach_stdin() {
    if [[ ! -t 0 ]]; then
        if [[ -r /dev/tty ]] && { exec < /dev/tty; } 2>/dev/null; then
            :
        else
            INTERACTIVE=0
        fi
    fi
}

# Refuse to guess: a non-interactive run cannot answer "which layers?" or "what
# is your git email?", and defaulting them yields an empty manifest.
require_tty() {
    if [[ "$INTERACTIVE" -eq 0 ]]; then
        error "No terminal available for prompts."
        error "Re-run attached to a terminal: run ./bootstrap.sh, or save the script and run it"
        error "(bash <(curl ...) and --events/--answers are the other ways in)."
        exit 1
    fi
}

# ─── Colors ───────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

info()  { echo -e "${CYAN}▶${NC} $1"; }
ok()    { echo -e "${GREEN}✓${NC} $1"; }
warn()  { echo -e "${YELLOW}⚠${NC} $1"; }
error() { ERR_MSG="$1"; echo -e "${RED}✗${NC} $1" >&2; }

# ─── Events (--events) ───────────────────────────────────────────────────────
# jq does not exist before the runtime is installed, so the encoder is bash.
json_str() {
    local s i ch c
    # Invalid UTF-8 (a tool's raw output) would make the line invalid JSON; iconv ships with macOS and glibc.
    if command -v iconv >/dev/null 2>&1; then
        s="$(printf '%s' "$1" | iconv -c -f UTF-8 -t UTF-8 2>/dev/null; printf x)"
        s="${s%x}"
    else
        s="$1"
    fi
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    if [[ "$s" == *[[:cntrl:]]* ]]; then
        for i in $(seq 1 31); do
            printf -v ch '%b' "\\0$(printf '%03o' "$i")"
            printf -v c '\\u%04x' "$i"
            s="${s//"$ch"/$c}"
        done
    fi
    printf '"%s"' "$s"
}

# emit TYPE [KEY VALUE]...: the `exit` key is a number, every other value a string.
emit() {
    [[ "$EVENTS" -eq 1 ]] || return 0
    local line
    line="{\"schema\":1,\"type\":$(json_str "$1")"
    shift
    while [[ $# -ge 2 ]]; do
        if [[ "$1" == exit ]]; then line+=",\"exit\":$2"; else line+=",$(json_str "$1"):$(json_str "$2")"; fi
        shift 2
    done
    printf '%s\n' "$line}" >> "$EVENTS_FILE"
}

step_close() {
    [[ -z "$STEP_ID" ]] || emit step id "$STEP_ID" status ok message "$STEP_MSG"
    STEP_ID=""
}
step() {
    step_close; ERR_MSG=""; STEP_ID="$1"; STEP_MSG="$2"
    emit step id "$1" status start message "$2"
}
step_skip() { step_close; emit step id "$1" status skip message "$2"; }

# Every exit path: stop background jobs (the gh login) and, in events mode, report the
# failing step, the error and the exit code, or `done`. A cancel arrives as SIGTERM to
# the process group: the children die with it and the trap turns bash's own SIGTERM
# into exit 130. A child that dies of SIGTERM on its own is a real failure and keeps
# its status; only a cancel (CANCELLED, set by the trap) is reported as 130.
on_exit() {
    local rc=$?
    trap '' INT TERM
    [[ -z "$GH_PID" ]] || kill "$GH_PID" 2>/dev/null || true
    [[ -z "$GH_LOG" ]] || rm -f "$GH_LOG"
    [[ -z "$SETUP_PLAN" ]] || rm -f "$SETUP_PLAN"
    [[ "$EVENTS" -eq 1 ]] || return 0
    [[ "$CANCELLED" -ne 1 ]] || rc=130
    if [[ "$rc" -eq 0 ]]; then
        step_close
        emit "done"
    else
        [[ -z "$STEP_ID" ]] || emit step id "$STEP_ID" status fail message "$STEP_MSG"
        emit error message "${ERR_MSG:-${STEP_MSG:-bootstrap} failed}" exit "$rc"
        exit "$rc"
    fi
}

# ─── Helper: yes/no prompt with custom default ───────────────────────────────
ask_yn() {
    local prompt="$1" default="${2:-n}" yn
    if [[ "$default" == "y" ]]; then
        read -rp "$prompt [Y/n]: " yn
        yn="${yn:-y}"
    else
        read -rp "$prompt [y/N]: " yn
        yn="${yn:-n}"
    fi
    [[ "$yn" =~ ^[Yy] ]]
}

# ═════════════════════════════════════════════════════════════════════════════
# PHASE 0 — Prerequisites + GitHub auth
# ═════════════════════════════════════════════════════════════════════════════

# Runs one command with the password in its environment and nowhere else (a variable
# assignment, not `env VAR=…`, so it never shows in a process list).
sudo_env() { TENON_SUDO_PASSWORD="$SUDO_PW" "$@"; }

install_xcode_clt() {
    if xcode-select -p &>/dev/null; then
        step clt "Xcode Command Line Tools"
        ok "Xcode Command Line Tools already installed"
        return
    fi
    if [[ "$EVENTS" -eq 1 ]]; then
        # xcode-select --install opens a dialog; Homebrew's installer (sudo -A) installs them headlessly.
        step_skip clt "Xcode Command Line Tools are installed by Homebrew"
        return
    fi
    info "Installing Xcode Command Line Tools..."
    xcode-select --install
    until xcode-select -p &>/dev/null; do
        sleep 5
    done
    ok "Xcode Command Line Tools installed"
}

# SUDO_ASKPASS (the UI's scripts/askpass) makes Homebrew's installer use `sudo -A`
# even with NONINTERACTIVE=1; a wrong password is caught here once, as `tenon apply` does.
check_askpass() {
    [[ -n "${SUDO_ASKPASS:-}" ]] || return 0
    SUDO=(sudo -A)
    sudo_env sudo -A -k true 2>/dev/null && return 0
    error "The sudo password was not accepted; nothing was run."
    exit 65
}

install_homebrew() {
    if command -v brew &>/dev/null; then
        ok "Homebrew already installed"
        return
    fi
    info "Installing Homebrew..."
    if ! sudo_env /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"; then
        error "Homebrew installation failed"
        exit 1
    fi
    eval "$("$HOMEBREW_PREFIX/bin/brew" shellenv)"
    ok "Homebrew installed"
}

# yq/git/gh/uv are needed before the engine can be cloned and its runtime installed.
ensure_prereqs() {
    if [[ "$TENON_OS" == Linux ]]; then
        ensure_prereqs_pacman
        return
    fi
    local pkg
    for pkg in yq git gh uv; do
        if ! command -v "$pkg" &>/dev/null; then
            info "Installing ${pkg}..."
            brew install "$pkg"
        fi
    done
    ok "Core prerequisites present (yq, git, gh, uv)"
}

# Arch's `yq` package is a different tool (a jq wrapper); `go-yq` is mikefarah's,
# which everything here is written against. uv is installed with the rest: there is
# no brew to fall back to for the runtime.
ensure_prereqs_pacman() {
    if ! command -v pacman &>/dev/null; then
        error "No pacman found. On Linux, only Arch-based distributions are supported."
        exit 1
    fi
    local -a missing=()
    command -v git &>/dev/null || missing+=(git)
    command -v ssh &>/dev/null || missing+=(openssh)
    command -v gh &>/dev/null || missing+=(github-cli)
    command -v uv &>/dev/null || missing+=(uv)
    if [[ "$(yq --version 2>/dev/null || true)" != *mikefarah* ]]; then
        missing+=(go-yq)
    fi
    if [[ ${#missing[@]} -gt 0 ]]; then
        info "Installing ${missing[*]} with pacman (sudo will ask for your password)..."
        # No -y: refreshing the database without upgrading is a partial upgrade.
        sudo_env "${SUDO[@]}" pacman -S --needed "${missing[@]}"
    fi
    if [[ "$(yq --version 2>/dev/null || true)" != *mikefarah* ]]; then
        error "yq on PATH is not mikefarah's yq. Remove the other one: sudo pacman -R yq"
        exit 1
    fi
    ok "Core prerequisites present (yq, git, gh, uv)"
}

# The engine's own runtime, pinned by runtime.yml, not the `ansible` formula
# (architecture.md, "The engine's own runtime"). Not on PATH.
install_runtime() {
    local python_version core_version ansible_version
    python_version="$(yq -r '.python' "$PULL_DIR/runtime.yml")"
    core_version="$(yq -r '.ansible_core' "$PULL_DIR/runtime.yml")"
    if [[ -z "$python_version" || "$python_version" == "null" \
       || -z "$core_version" || "$core_version" == "null" ]]; then
        error "runtime.yml did not yield a python and ansible_core version"
        exit 1
    fi

    ansible_version="$("$RUNTIME_BIN/ansible" --version 2>/dev/null || true)"
    if [[ -x "$RUNTIME_BIN/ansible-pull" && "$ansible_version" == *"core ${core_version}]"* ]]; then
        ok "Engine runtime already pinned (ansible-core $core_version)"
        return
    fi

    info "Installing Python ${python_version} (uv-managed, independent of Homebrew)..."
    uv python install "$python_version"

    info "Installing ansible-core ${core_version}..."
    UV_TOOL_DIR="$RUNTIME_DIR/tools" UV_TOOL_BIN_DIR="$RUNTIME_BIN" \
        uv tool install --force --python "$python_version" "ansible-core==${core_version}"
    ok "Engine runtime pinned: python ${python_version}, ansible-core ${core_version}"
}

install_galaxy_collections() {
    info "Installing Ansible Galaxy collections..."
    "$RUNTIME_BIN/ansible-galaxy" collection install -r "$PULL_DIR/requirements.yml" --upgrade
    ok "Collections installed"
}

# GitHub auth must complete before anything is cloned (gh device flow, uploads an
# SSH key). The probe is an SSH operation, not `gh auth status`
# (architecture.md, "Bootstrap internals").
github_ssh_ready() {
    git ls-remote "$REPO_URL" HEAD &>/dev/null
}

gh_login() {
    if [[ "$EVENTS" -ne 1 ]]; then
        gh auth login --hostname github.com --git-protocol ssh --web
        return
    fi
    # Without a terminal gh prints the one-time code and URL, then waits for the
    # browser step by itself; the UI opens the URL, so nothing is opened here. gh
    # asks nothing else without a terminal (v2.106 login_flow.go prompts only when
    # interactive), so it also uploads no SSH key: ensure_ssh_key does, which
    # needs the admin:public_key scope.
    local code url rc=0 sent=0 finished=0 start=$SECONDS
    GH_LOG="$(mktemp)"
    # exec, so $! is gh itself and on_exit can kill it.
    ( exec "$(type -P gh)" auth login --hostname github.com --git-protocol ssh --web --scopes admin:public_key ) </dev/null >"$GH_LOG" 2>&1 &
    GH_PID=$!
    while :; do
        code="$(complete_lines "$GH_LOG" | sed -nE 's/.*[Oo]ne-time code(:| \()[[:space:]]*([A-Z0-9]{4}-[A-Z0-9]{4}).*/\2/p' | head -n 1)"
        url="$(complete_lines "$GH_LOG" | sed -nE 's/.*continue in your web browser: (https:[^[:space:]]*).*/\1/p' | head -n 1)"
        if [[ "$sent" -eq 0 && -n "$code" && -n "$url" ]]; then
            emit needs-user kind gh-device-code code "$code" url "$url"
            sent=1
        fi
        # The check comes after the parse above and the loop ends after one more
        # pass, so output written just before gh exits is still seen.
        [[ "$finished" -eq 0 ]] || break
        if (( SECONDS - start >= GH_TIMEOUT )); then
            kill "$GH_PID" 2>/dev/null || true
            wait "$GH_PID" 2>/dev/null || true
            error "The GitHub device code expired after ${GH_TIMEOUT}s without being entered."
            cat "$GH_LOG" >&2; rm -f "$GH_LOG"; GH_PID=""; GH_LOG=""
            return 1
        fi
        kill -0 "$GH_PID" 2>/dev/null || finished=1
        [[ "$finished" -eq 1 ]] || sleep 0.2
    done
    wait "$GH_PID" || rc=$?
    cat "$GH_LOG" >&2
    rm -f "$GH_LOG"; GH_PID=""; GH_LOG=""
    [[ "$rc" -eq 0 ]] || return "$rc"
    ensure_ssh_key
}

# Only lines gh has finished writing: a half-written code is never emitted.
complete_lines() {
    if [[ -s "$1" && -n "$(tail -c 1 "$1")" ]]; then sed '$d' "$1"; else cat "$1"; fi
}

ensure_ssh_key() {
    github_ssh_ready && return 0
    # Only the default identities: any other *.pub (a work key, a certificate) is not
    # what ssh offers GitHub. An existing private key is never overwritten.
    local dir="$HOME/.ssh" name priv="" pub
    for name in id_ed25519 id_ecdsa id_rsa; do
        if [[ -f "$dir/$name" ]]; then priv="$dir/$name"; break; fi
    done
    if [[ -z "$priv" ]]; then
        info "Generating an SSH key (no passphrase)..."
        mkdir -p "$dir" && chmod 700 "$dir"
        ssh-keygen -q -t ed25519 -N "" -f "$dir/id_ed25519"
        priv="$dir/id_ed25519"
    fi
    pub="$priv.pub"
    if [[ ! -f "$pub" ]]; then
        if ! ssh-keygen -y -f "$priv" > "$pub" 2>/dev/null </dev/null; then
            rm -f "$pub"
            error "Cannot derive the public key of ${priv} (is it passphrase-protected?). Create ${pub} or upload the key with gh ssh-key add."
            return 1
        fi
    fi
    # gh exits 0 when the key is already on the account (add.go: "already exists"); a real failure shows in the check below.
    gh ssh-key add "$pub" --title "tenon $(hostname -s)" || warn "gh ssh-key add failed"
    if ! github_ssh_ready; then
        error "GitHub still refuses SSH with ${priv} after uploading ${pub}. Check the key and that port 22 is open."
        return 1
    fi
}

# Pasted HTTPS URLs authenticate through gh; clones stay SSH (architecture.md, "Bootstrap internals").
gh_setup_git() {
    gh auth status &>/dev/null || return 0
    gh auth setup-git --hostname github.com &>/dev/null || warn "Could not set gh as git's HTTPS credential helper."
}

ensure_gh_auth() {
    if github_ssh_ready; then
        ok "GitHub SSH access confirmed"
        gh_setup_git
        return
    fi
    if gh auth status &>/dev/null; then
        warn "GitHub CLI is authenticated, but SSH to github.com does not work."
        warn "That usually means no SSH key is uploaded, or port 22 is blocked here."
        info "Re-running the login flow to add an SSH key..."
    else
        info "GitHub authentication is required to clone content layers over SSH."
        info "A browser device-code flow will open and an SSH key will be uploaded."
    fi
    if ! gh_login; then
        # In events mode the failing step already named its reason.
        [[ "$EVENTS" -eq 1 && -n "$ERR_MSG" ]] || error "GitHub authentication failed. Re-run bootstrap once authenticated."
        exit 1
    fi
    if ! github_ssh_ready; then
        error "Still cannot reach ${REPO_URL} over SSH after authenticating."
        error "Check that an SSH key is uploaded (gh ssh-key list) and that port 22"
        error "is not blocked on this network."
        exit 1
    fi
    gh_setup_git
    ok "GitHub authenticated and SSH access confirmed"
}

# A re-bootstrap changes what scheduled runs read (the engine checkout, runtime,
# layer cache, rendered command), so it takes run.lock first, with the protocol of
# tenon.j2 (check.sh asserts the snippet and the path agree). A first install has no
# runtime and no agents, so there is nothing to lock out.
LOCK_TAKE='import fcntl, os, sys, time
deadline = time.monotonic() + 1
while True:
    try:
        fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
        break
    except BlockingIOError:
        if time.monotonic() >= deadline:
            sys.exit(75)
        time.sleep(0.02)
os.ftruncate(9, 0)
os.write(9, (sys.argv[1] + "\n").encode())'

take_run_lock() {
    if [[ ! -x "$RUNTIME_PY" ]]; then
        info "First install: no runtime and no scheduled runs yet, so no run lock (docs/architecture.md, \"Run lock\")."
        return 0
    fi
    local holder rc=0
    mkdir -p "$STATE_DIR"
    # A directory is the pre-flock lock: busy while its holder lives, otherwise removed.
    if [[ -d "$LOCK_FILE" ]]; then
        holder="$(cat "$LOCK_FILE/pid" 2>/dev/null || true)"
        if [[ -n "$holder" ]] && kill -0 "$holder" 2>/dev/null; then refuse_if_busy 75; fi
        rm -f -- "$LOCK_FILE/pid"
        rmdir -- "$LOCK_FILE" || { error "Cannot remove the old run lock directory ${LOCK_FILE}."; exit 1; }
    fi
    exec 9>>"$LOCK_FILE" || { error "Cannot open the run lock ${LOCK_FILE}."; exit 1; }
    "$RUNTIME_PY" -c "$LOCK_TAKE" "$$" || rc=$?
    if [[ "$rc" -eq 75 ]]; then
        exec 9>&-
        refuse_if_busy 75
    fi
    if [[ "$rc" -ne 0 ]]; then
        # A broken runtime is what install_runtime repairs; it must not stop that.
        exec 9>&-
        warn "The runtime (${RUNTIME_PY}) is not usable (exit ${rc}): continuing without the run lock; it is taken again once the runtime is installed."
    fi
}

# `tenon setup` and `tenon apply` take the lock themselves.
release_run_lock() { exec 9>&-; }

# The engine at REPO_BRANCH (a branch or tag) in PULL_DIR: the one checkout every
# engine file comes from, which ansible-pull then keeps current. A re-run moves it
# the way ansible-pull's git module does (new origin, fetch, checkout; verified on a
# branch, a detached tag and a changed origin), and resets a modified tree, which
# that module would refuse to update.
sync_engine() {
    local err
    if [[ -d "$PULL_DIR/.git" ]]; then
        err="$(git -C "$PULL_DIR" remote set-url origin "$REPO_URL" 2>&1)" \
            || { error "Cannot point ${PULL_DIR} at ${REPO_URL}: ${err}"; exit 1; }
        err="$(git -C "$PULL_DIR" fetch -q --prune --tags --force origin 2>&1)" \
            || { error "Cannot fetch ${REPO_URL}: ${err}"; exit 1; }
        if git -C "$PULL_DIR" rev-parse -q --verify "refs/remotes/origin/${REPO_BRANCH}" >/dev/null; then
            err="$(git -C "$PULL_DIR" checkout -q -f -B "$REPO_BRANCH" "origin/${REPO_BRANCH}" 2>&1)" \
                || { error "Cannot check out ${REPO_BRANCH}: ${err}"; exit 1; }
        else
            git -C "$PULL_DIR" checkout -q -f --detach "$REPO_BRANCH" 2>/dev/null \
                || { error "${REPO_BRANCH} is neither a branch nor a tag of ${REPO_URL}."; exit 1; }
        fi
    else
        # A directory without .git is what an interrupted clone leaves behind.
        if [[ -e "$PULL_DIR" ]]; then
            warn "Removing the incomplete engine checkout ${PULL_DIR}."
            rm -rf -- "${PULL_DIR:?}"
        fi
        mkdir -p "$(dirname "$PULL_DIR")"
        info "Cloning ${REPO_URL} (${REPO_BRANCH})..."
        err="$(git clone -q --branch "$REPO_BRANCH" "$REPO_URL" "$PULL_DIR" 2>&1)" \
            || { error "Cannot clone ${REPO_URL} at ${REPO_BRANCH}: it must be a branch or tag (a sha is not supported) and readable with your SSH key. git said: ${err}"; exit 1; }
    fi
    ok "Engine ${REPO_BRANCH} at $(git -C "$PULL_DIR" rev-parse --short HEAD)"
}

# ═════════════════════════════════════════════════════════════════════════════
# PHASE 1 — Layer selection & fetch
# ═════════════════════════════════════════════════════════════════════════════

# Run scripts/tenon_machine.py (the one reader and writer of machine.yml, and the
# setup prompts) from the engine checkout with the pinned runtime. $1 is the
# subcommand, the rest its arguments. Returns the module's status.
run_module() {
    [[ -x "$RUNTIME_PY" ]] || { error "The engine runtime is missing ($RUNTIME_PY); it is installed in Phase 0, re-run bootstrap."; return 1; }
    "$RUNTIME_PY" "$PULL_DIR/scripts/tenon_machine.py" "$1" \
        --manifest "$MACHINE_FILE" --cache "$LAYER_CACHE" --layers-script "$PULL_DIR/scripts/tenon-layers" \
        --schema-version "$SCHEMA_VERSION_MAX" --platform "$TENON_OS" --homebrew-prefix "$HOMEBREW_PREFIX" \
        "${@:2}"
}

# The layer prompts. The CLI does not exist yet, so they run through the module.
# The module prompts without the lock and writes a plan; the write takes the lock and
# is refused if machine.yml changed meanwhile (the same guard as `tenon setup`).
choose_layers() {
    local -a args=(setup --stage layers)
    [[ -z "$ANSWERS_FILE" ]] || args+=(--answers "$ANSWERS_FILE")
    SETUP_PLAN="$(mktemp)"
    run_module "${args[@]}" --plan-out "$SETUP_PLAN"
    if [[ -s "$SETUP_PLAN" ]]; then
        take_run_lock
        run_module setup-commit --plan "$SETUP_PLAN"
        release_run_lock
    fi
    rm -f "$SETUP_PLAN"
    SETUP_PLAN=""
}

# ── Machine backup / restore ─────────────────────────────────────────────────
# Same paths the deployed runner uses, so `bootstrap.sh` and `tenon
# machine` are two callers of one repo rather than two conventions.
BACKUP_CONFIG="$CONFIG_DIR/backup.yml"
BACKUP_REPO_DIR="$HOME/.local/share/tenon/backups"

# Every caller treats a failure as "skip", never as "fail": a backup repo being
# unreachable must not stop a machine being set up.
machine_helper() {
    /bin/bash "$PULL_DIR/scripts/tenon-machine" "$@" \
        --config "$BACKUP_CONFIG" \
        --repo-dir "$BACKUP_REPO_DIR" \
        --machine-file "$MACHINE_FILE"
}

# Offer to rebuild from a backup. Runs before the layer prompts, because a restored
# declaration names its own layers. Skipped when non-interactive, when --answers
# was passed, when a declaration exists already, or when no backup repo is set.
offer_restore() {
    [[ -n "$ANSWERS_FILE" ]] && return 0
    [[ -f "$MACHINE_FILE" ]] && return 0
    [[ -f "$BACKUP_CONFIG" ]] || return 0
    [[ $INTERACTIVE -eq 1 ]] || return 0

    local names
    names="$(machine_helper names 2>/dev/null)" || {
        warn "Could not read the machine backup repo — continuing without it."
        return 0
    }
    [[ -n "$names" ]] || return 0

    echo
    info "This machine has no declaration yet, and backups exist:"
    local -a list=()
    while IFS= read -r n; do [[ -n "$n" ]] && list+=("$n"); done <<< "$names"
    local i
    for i in $(seq 0 $((${#list[@]} - 1))); do
        echo "    $((i + 1))) ${list[$i]}"
    done
    echo "    0) start fresh"
    echo

    local choice=""
    while true; do
        read -rp "  Restore from which backup? [0]: " choice
        choice="${choice:-0}"
        [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 0 && choice <= ${#list[@]} )) && break
        warn "  Enter a number between 0 and ${#list[@]}"
    done
    [[ "$choice" -eq 0 ]] && { info "Starting fresh."; return 0; }

    local picked="${list[$((choice - 1))]}"
    mkdir -p "$(dirname "$MACHINE_FILE")"
    # Pulled straight into machine.yml; ANSWERS_FILE makes `tenon setup` take it as its answers and not prompt.
    if ! machine_helper pull "$picked" "$MACHINE_FILE" >/dev/null; then
        rm -f "$MACHINE_FILE"
        warn "Could not fetch '${picked}' — continuing without it."
        return 0
    fi
    ANSWERS_FILE="$MACHINE_FILE"
    ok "Restored '${picked}' — its layers will be used below."
}

# Offer to back up what was just written. Never fatal: a machine that is set up
# but not backed up is fine; the reverse is not.
offer_backup() {
    [[ $INTERACTIVE -eq 1 ]] || return 0
    [[ -f "$MACHINE_FILE" ]] || return 0

    if [[ ! -f "$BACKUP_CONFIG" ]]; then
        echo
        ask_yn "Back up this machine's declaration to a private repo?" "n" || return 0
        machine_helper init || { warn "Backup setup failed — skipping."; return 0; }
    fi
    machine_helper push || warn "Could not back up the declaration — run \`tenon machine push\` later."
}

# Clone/update each layer into the stable layer cache.
clone_layers() {
    [[ -f "$MACHINE_FILE" ]] || return 0
    TENON_RUNTIME_PY="$RUNTIME_PY" /bin/bash "$PULL_DIR/scripts/tenon-layers" sync \
        --manifest "$MACHINE_FILE" \
        --cache "$LAYER_CACHE" \
        --schema-version "$SCHEMA_VERSION_MAX"
    ok "All layers fetched to ${LAYER_CACHE}"
}

# ═════════════════════════════════════════════════════════════════════════════
# PHASE 2 — Render the tenon command, then record the setup through it
# ═════════════════════════════════════════════════════════════════════════════

# Only the command is rendered here; every run, the first apply included, goes
# through it so it takes the lock and writes progress, history and state.
render_cli() {
    local -a machine_args=()
    # The play includes machine.yml when it exists; with none (events mode) the UI creates it later.
    [[ ! -f "$MACHINE_FILE" ]] || machine_args=(-e "@${MACHINE_FILE}")
    echo
    info "Installing the tenon command..."
    "$RUNTIME_BIN/ansible-pull" \
        -U "$REPO_URL" \
        -C "$REPO_BRANCH" \
        -d "$PULL_DIR" \
        "${machine_args[@]+"${machine_args[@]}"}" \
        -e "tenon_layer_cache=${LAYER_CACHE}" \
        -e "tenon_machine_file=${MACHINE_FILE}" \
        -e "tenon_repo_url=${REPO_URL}" \
        -e "tenon_repo_branch=${REPO_BRANCH}" \
        --tags cli local.yml
}

# The questions, presets and capability selection are `tenon setup`'s; with
# --answers it takes them from the file and asks nothing.
run_setup() {
    local -a args=(setup)
    [[ -z "$ANSWERS_FILE" ]] || args+=(--answers "$ANSWERS_FILE")
    local rc=0
    "$TENON_BIN_DIR/tenon" "${args[@]}" || rc=$?
    refuse_if_busy "$rc"
    [[ "$rc" -eq 0 ]] || { error "tenon setup failed (exit ${rc})"; exit "$rc"; }
}

usage() {
    cat <<USAGE
Usage: bootstrap.sh [--answers <file>] [--events <file>] [--help]

  --answers <file>  Take every preference from <file> and skip all prompts.
                    Same shape as ~/.config/tenon/machine.yml, so a previous machine's
                    machine.yml can be used directly.
  --events <file>   Install the prerequisites and the tenon command only, never prompting:
                    append one JSON event per line to <file> (created 0600; its directory
                    must exist). macOS only; takes no --answers (give those to
                    \`tenon setup\`). Cancel with SIGTERM to the process group.
USAGE
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --answers)
                ANSWERS_FILE="${2:-}"
                if [[ -z "$ANSWERS_FILE" ]]; then
                    error "--answers requires a file path"
                    exit 1
                fi
                shift 2
                ;;
            --answers=*)
                ANSWERS_FILE="${1#*=}"
                shift
                ;;
            --events)
                EVENTS_FILE="${2:-}"
                EVENTS=1
                shift $(( $# > 1 ? 2 : 1 ))
                ;;
            --events=*)
                EVENTS_FILE="${1#*=}"
                EVENTS=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                error "Unknown argument: $1"
                usage
                exit 1
                ;;
        esac
    done

    # Fail on a bad path HERE, not in Phase 2 — otherwise a typo installs Xcode
    # CLT, Homebrew, Ansible and clones every layer before reporting it.
    if [[ -n "$ANSWERS_FILE" && ! -f "$ANSWERS_FILE" ]]; then
        error "No such answers file: $ANSWERS_FILE"
        exit 1
    fi
    # `git clone --branch` takes a branch or tag only.
    if [[ "$REPO_BRANCH" =~ ^[0-9a-f]{40}$ ]]; then
        error "BOOTSTRAP_BRANCH must be a branch or tag; a commit sha is not supported."
        exit 64
    fi
    # No events file exists yet, so these refusals go to stderr only. Tenon.app, the one
    # reader, is macOS-only.
    if [[ "$EVENTS" -eq 1 ]]; then
        if [[ "$TENON_OS" != Darwin ]]; then
            error "--events is only supported on macOS."
            exit 64
        fi
        # Events mode ends at the command; the answers belong to `tenon setup --answers`, and ignoring them silently would hide a mistake.
        if [[ -n "$ANSWERS_FILE" ]]; then
            error "--events installs the command only and takes no --answers; pass them to \`tenon setup --answers\`."
            exit 64
        fi
        if [[ -z "$EVENTS_FILE" || "$EVENTS_FILE" == -* ]]; then
            error "--events requires a file path."
            exit 64
        fi
        if [[ -L "$EVENTS_FILE" ]]; then
            error "The events file ${EVENTS_FILE} is a symlink; refusing to write through it."
            exit 64
        fi
        if [[ -e "$EVENTS_FILE" && ( ! -f "$EVENTS_FILE" || ! -O "$EVENTS_FILE" ) ]]; then
            error "The events file ${EVENTS_FILE} must be a regular file you own."
            exit 64
        fi
        if [[ ! -d "$(dirname "$EVENTS_FILE")" ]]; then
            error "The directory of the events file does not exist: $(dirname "$EVENTS_FILE")"
            exit 64
        fi
    fi
}

# ═════════════════════════════════════════════════════════════════════════════
# PHASE 3 — Apply
# ═════════════════════════════════════════════════════════════════════════════

run_playbook() {
    local tenon="$TENON_BIN_DIR/tenon"

    echo
    info "Running playbook..."
    echo

    if [[ -n "$ANSWERS_FILE" ]]; then
        info "Non-interactive run — applying without a dry-run prompt."
    elif ask_yn "Preview changes first (dry-run)?"; then
        local rc=0
        "$tenon" check || rc=$?
        refuse_if_busy "$rc"
        [[ $rc -eq 0 ]] || warn "Dry-run completed with warnings (some tasks can't be previewed)"
        echo
        if ! ask_yn "Apply these changes for real?"; then
            warn "Aborted — no changes applied"
            exit 0
        fi
    fi

    collect_sudo_password

    info "Applying changes..."
    local apply_rc=0 run_log
    TENON_SUDO_PASSWORD="$SUDO_PW" "$tenon" apply || apply_rc=$?
    unset TENON_SUDO_PASSWORD
    SUDO_PW=""
    refuse_if_busy "$apply_rc"

    # Without a terminal the wrapper writes only to the run log.
    run_log="$("$tenon" log --list | sed -n 1p || true)"
    [[ -f "$run_log" ]] || run_log=""
    if [[ -n "$ANSWERS_FILE" && -n "$run_log" ]]; then
        info "Run log: ${run_log}"
    fi
    if [[ $apply_rc -ne 0 ]]; then
        [[ -z "$run_log" ]] || tail -n 40 "$run_log" >&2
        error "tenon apply failed (exit ${apply_rc}); see \`tenon log\`"
        exit "$apply_rc"
    fi
    ok "Playbook completed successfully"
}

# `tenon` exits 75 when another run holds the lock; neither call here passes a
# flag or --password-stdin, so its 64 and 65 cannot occur.
refuse_if_busy() {
    [[ "$1" -eq 75 ]] || return 0
    error "Another tenon run is in progress; wait for it (\`tenon progress\`) and re-run bootstrap."
    exit 75
}

# Casks that place a helper outside the Homebrew prefix need sudo, and an
# Ansible task has no terminal. `sudo_password` makes homebrew_cask use
# `sudo -A`; collect it here and pass it via the environment, never `-e`
# (process list). Optional: Enter skips and those casks are reported at the end.
# Linux is not asked here: `tenon apply` prompts for it and checks it once.
collect_sudo_password() {
    [[ -n "$ANSWERS_FILE" || "$TENON_OS" == Linux ]] && return 0
    local pw
    echo
    info "Some casks need root to install (e.g. to place a helper in"
    info "/usr/local/bin). Ansible cannot answer a sudo prompt on its own."
    printf "  macOS password (Enter to skip those casks): "
    read -rs pw
    echo
    if [[ -n "$pw" ]]; then
        SUDO_PW="$pw"
        ok "Password captured for this run only"
    else
        info "Skipping — casks needing root will be reported at the end."
    fi
    unset pw
}

# ═════════════════════════════════════════════════════════════════════════════
# Main
# ═════════════════════════════════════════════════════════════════════════════

main() {
    SUDO_PW="${TENON_SUDO_PASSWORD:-}"
    unset TENON_SUDO_PASSWORD
    parse_args "$@"

    if [[ "$EVENTS" -eq 1 ]]; then
        # Human output stays on stdout and stderr as in a terminal run: the events go to
        # their own file, so nothing a child prints can reach them.
        exec </dev/null
        INTERACTIVE=0
        SUDO=(sudo -n)
        export NONINTERACTIVE=1
        if ! { ( umask 077; : > "$EVENTS_FILE" ) 2>/dev/null && chmod 600 "$EVENTS_FILE" 2>/dev/null; }; then
            error "Cannot write the events file ${EVENTS_FILE}."
            exit 64
        fi
        trap on_exit EXIT
        trap 'CANCELLED=1; exit 130' INT TERM
    else
        trap on_exit EXIT
        reattach_stdin
        [[ -n "$ANSWERS_FILE" ]] || require_tty
    fi

    echo
    echo "╔══════════════════════════════════════════════╗"
    echo "║   Workstation Setup — orchestrator           ║"
    echo "║   github.com/${ORCH_OWNER}/${ORCH_NAME}"
    echo "╚══════════════════════════════════════════════╝"
    echo

    if [[ "$EVENTS" -eq 1 ]]; then
        step sudo "Checking the administrator password"
        check_askpass
    fi
    if [[ "$TENON_OS" == Darwin && "$(uname -m)" == arm64 ]]; then
        install_xcode_clt
        step homebrew "Homebrew"
        install_homebrew
    elif [[ "$TENON_OS" != Linux ]]; then
        error "Unsupported platform: ${TENON_OS} $(uname -m) — Apple Silicon macOS or Arch-based Linux required."
        exit 1
    fi

    # ── Phase 0 ──────────────────────────────────────────────────────────────
    step prereqs "Core prerequisites"
    ensure_prereqs
    step github "GitHub authentication"
    ensure_gh_auth
    # From here every engine file comes from the clone. A re-bootstrap holds run.lock
    # while it changes the engine, runtime and layer cache, never while a person is prompted.
    step engine "Engine checkout"
    take_run_lock
    sync_engine
    step runtime "Engine runtime"
    install_runtime
    step collections "Ansible collections"
    install_galaxy_collections
    release_run_lock

    # ── Phase 1 ──────────────────────────────────────────────────────────────
    # Events mode skips the layers: the UI adds them through the CLI once it exists.
    if [[ "$EVENTS" -eq 0 ]]; then
        # Before the layer prompts: a restored declaration brings its own layers.
        offer_restore
        step layers "Layers"
        choose_layers
        step clone "Cloning layers"
        take_run_lock
        clone_layers
    fi

    # ── Phase 2 ──────────────────────────────────────────────────────────────
    step cli "Installing the tenon command"
    [[ "$EVENTS" -eq 0 ]] || take_run_lock
    render_cli
    release_run_lock
    # Events mode ends here (`done`); the UI runs `tenon layers add`, `tenon setup --json` and `tenon apply`.
    [[ "$EVENTS" -eq 0 ]] || return 0
    step setup "Recording answers and capabilities"
    run_setup
    offer_backup

    # ── Phase 3 ──────────────────────────────────────────────────────────────
    step apply "Applying changes"
    run_playbook

    echo
    ok "All done! Open a new terminal to pick up shell changes."
    echo
}

# Run the installer only when executed directly. Setting
# TENON_BOOTSTRAP_LIB=1 lets tests/bootstrap-prompts.sh source this file
# for its functions — the prompt loop is the one part of bootstrap that `bash -n`
# cannot check, and it is where the interactive bugs live.
if [[ "${TENON_BOOTSTRAP_LIB:-0}" != "1" ]]; then
    main "$@"
fi
