#!/bin/bash
# Behaviour of the RENDERED runner's scheduled path, against a scratch HOME with
# `git` and `ansible-pull` stubbed. Covers what check.sh otherwise only parses:
# the connectivity retry, the skip being diagnosable, and the per-mode stamps.
# Needs the pinned runtime on PATH (jinja2) and yq.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"

T="$(mktemp -d)"
trap 'rm -rf -- "$T"; [[ -z "${holder:-}" ]] || kill "$holder" 2>/dev/null || true' EXIT
mkdir -p "$T/bin" "$T/state" "$T/logs" "$T/home"

# The runtime's own interpreter (has jinja2); its path is the `ansible` shebang.
RT_PY="$(head -1 "$(command -v ansible)" | sed 's/^#!//')"
# Rendered for THIS host's platform: the stubs below run its real commands.
"$RT_PY" tests/render-runner.py "$(uname -s)" "$T" "$T/bin/tenon"
"$RT_PY" tests/render-runner.py "$(uname -s)" "$T" "$T/bin/tenon-cached" "$T/cache"
# A tag-pinned bootstrap passes `-e tenon_repo_branch=<tag>`; the command bakes it in and pulls with it.
RENDER_BRANCH=v1.2.3 "$RT_PY" tests/render-runner.py "$(uname -s)" "$T" "$T/tenon-pinned"
# shellcheck disable=SC2016  # $REPO_BRANCH is matched literally in the rendered file
[[ "$(grep -c '^REPO_BRANCH="v1.2.3"$' "$T/tenon-pinned")" == 1 && "$(grep -c -- '-C "\$REPO_BRANCH"' "$T/tenon-pinned")" == 1 ]] \
    || { echo "ERROR: the rendered command does not pull the pinned tag" >&2; exit 1; }
echo "  ok  a tag pin reaches the rendered command and its ansible-pull"

# Stubs. The git stub counts calls and fails while $GIT_FAIL is set.
cat > "$T/bin/git" <<STUB
#!/bin/bash
echo x >> "$T/git-calls"
if [[ -n "\${GIT_FAIL:-}" ]]; then echo "ssh: Could not resolve hostname" >&2; exit 128; fi
exit 0
STUB
cat > "$T/bin/ansible-pull" <<STUB
#!/bin/bash
echo x >> "$T/pull-calls"
printf '%s\\n' "\$*" > "$T/pull-args"
printf '%s %s\\n' "\${TENON_RUN_MODE-}" "\${TENON_RUN_PARTIAL-}" > "$T/pull-mode"
exit 0
STUB
chmod +x "$T/bin/git" "$T/bin/ansible-pull"
mkdir -p "$T/tools/ansible-core/bin"
printf '#!/bin/bash\nexec "%s" "$@"\n' "$RT_PY" > "$T/tools/ansible-core/bin/python"
chmod +x "$T/tools/ansible-core/bin/python"

run() { HOME="$T/home" PROBE_RETRY_DELAY=0 PATH="$T/bin:$PATH" "$T/bin/tenon" "$@"; }
runc() { HOME="$T/home" PATH="$T/bin:$PATH" "$T/bin/tenon-cached" "$@"; }
fail() { echo "ERROR: $*" >&2; exit 1; }
# `hold_lock SECONDS` holds the run lock from a background process (pid in $holder),
# as a running tenon does; killing $holder frees it.
hold_lock() {
    rm -f "$T/state/run.lock"
    ( exec 9>>"$T/state/run.lock"; "$RT_PY" -c 'import fcntl, os; fcntl.flock(9, fcntl.LOCK_EX); os.write(9, f"{os.getppid()}\n".encode())'; exec sleep "$1" ) &
    holder=$!
    until [[ -s "$T/state/run.lock" ]]; do sleep 0.05; done
}
# Succeeds when no process holds the run lock.
lock_free() { "$RT_PY" -c 'import fcntl, sys; fcntl.flock(open(sys.argv[1]), fcntl.LOCK_EX | fcntl.LOCK_NB)' "$T/state/run.lock" 2>/dev/null; }
# `golden NAME` reads a --json output on stdin and compares it with tests/fixtures/golden/NAME.json
# (scratch paths, pids and orphan ids normalised); GOLDEN_UPDATE=1 rewrites the fixture.
golden() {
    local file="$ROOT/tests/fixtures/golden/$1.json" got
    got="$(yq -p json -o json -P 'sort_keys(..)' | sed -e "s|$T|<T>|g" -e 's|"pid": [0-9]*|"pid": 0|' -e 's|"id": "[0-9a-f]\{12\}"|"id": "<id>"|' -e 's|trash/[0-9-]*<T>|trash/<time><T>|' -e 's|"last_success": "[^"]*"|"last_success": "<stamp>"|')"
    if [[ -n "${GOLDEN_UPDATE:-}" ]]; then mkdir -p "${file%/*}"; printf '%s\n' "$got" > "$file"; return 0; fi
    [[ "$got" == "$(cat "$file")" ]] || fail "golden $1 differs: $got"
}
# `ago N d|M FORMAT`: N days or minutes ago; BSD and GNU date spell it differently.
ago() {
    if [[ "$(uname -s)" == Darwin ]]; then
        date "-v-${1}${2}" "+$3"
    elif [[ "$2" == d ]]; then
        date -d "-$1 days" "+$3"
    else
        date -d "-$1 minutes" "+$3"
    fi
}
latest_log() { printf '%s\n' "$T"/logs/*.log | sort | tail -n 1; }

# 1. Unreachable: 3 attempts, the git error survives in the log, nothing runs,
#    and no success stamp is written.
GIT_FAIL=1 run _scheduled-upgrade
log="$(cat "$(latest_log)")"
[[ "$(wc -l < "$T/git-calls" | tr -d ' ')" == 3 ]] || fail "expected 3 probe attempts"
[[ "$log" == *"probe 3/3 failed: ssh: Could not resolve hostname"* ]] || fail "git error not in the log: $log"
[[ "$log" == *"RESULT: skipped"* ]] || fail "skip not recorded"
[[ ! -e "$T/pull-calls" ]] || fail "ansible-pull ran while unreachable"
[[ ! -e "$T/state/last-success" && ! -e "$T/state/last-success-upgrade" ]] || fail "a skip wrote a success stamp"
echo "  ok  unreachable: 3 attempts, error logged, no stamp"

# 2. Recovers on the 3rd attempt (flaky wake-time network).
rm -f "$T/git-calls"
cat > "$T/bin/git" <<STUB
#!/bin/bash
echo x >> "$T/git-calls"
[[ "\$(wc -l < "$T/git-calls" | tr -d ' ')" -ge 3 ]] || exit 128
STUB
run _scheduled-upgrade
[[ -e "$T/pull-calls" ]] || fail "did not proceed after the probe recovered"
echo "  ok  probe recovering on attempt 3 proceeds"

# 3. The upgrade stamps both files; a check stamps only the shared one.
[[ -s "$T/state/last-success-upgrade" && -s "$T/state/last-success" ]] || fail "upgrade did not write both stamps"
rm -f "$T/state/last-success" "$T/state/last-success-upgrade"
run _scheduled-check
[[ -s "$T/state/last-success" ]] || fail "check did not write last-success"
[[ ! -e "$T/state/last-success-upgrade" ]] || fail "a CHECK wrote the upgrade stamp"
echo "  ok  check stamps last-success only"

# 4. status: BEHIND appears only for an old upgrade stamp, and --json carries it.
out="$(run status)"
[[ "$out" != *BEHIND* ]] || fail "BEHIND shown with no upgrade stamp"
ago 5 d '%Y-%m-%dT%H:%M:%S%z' > "$T/state/last-success-upgrade"
echo '{"mode":"check","result":"ok","finished":"x"}' > "$T/state/last-run.json"
out="$(run status)"
[[ "$out" == *"BEHIND — last successful scheduled upgrade was 5 day(s) ago"* ]] || fail "BEHIND missing: $out"
[[ "$(run status --json | yq -p json '.days_since_upgrade_success')" == 5 ]] || fail "status --json lacks days_since_upgrade_success"
echo "  ok  status reports a stale upgrade"

# 5. One run at a time. A live holder makes a scheduled run skip (exit 0, no
#    ansible-pull, progress file untouched) and an interactive one refuse
#    (non-zero, names the pid). A dead holder's lock is cleared, and the lock is
#    released when a run ends.
rm -f "$T/pull-calls" "$T/git-calls"
hold_lock 30
printf '{"event":"sentinel"}\n' > "$T/state/progress.jsonl"
out="$(run _scheduled-check)" || fail "a busy scheduled run must exit 0"
[[ "$out" == *"another run is in progress (pid $holder)"* ]] || fail "busy skip not explained: $out"
[[ ! -e "$T/pull-calls" ]] || fail "ansible-pull ran while the lock was held"
[[ "$(cat "$T/state/progress.jsonl")" == '{"event":"sentinel"}' ]] || fail "a skipped run clobbered the live run's progress"
rc=0; err="$(run apply 2>&1)" || rc=$?
[[ "$rc" == 75 ]] || fail "an interactive run was not refused with 75: rc=$rc"
[[ "$err" == *"pid $holder"* ]] || fail "refusal does not name the holder: $err"
[[ ! -e "$T/pull-calls" ]] || fail "ansible-pull ran while refused"
echo "  ok  live lock: scheduled skips, interactive refuses (75), progress untouched"

kill -KILL "$holder"; wait "$holder" 2>/dev/null || true
lock_free || fail "a SIGKILLed holder did not free the lock"
run apply >/dev/null 2>&1 || fail "a killed holder's lock was not cleared"
[[ -e "$T/pull-calls" ]] || fail "run did not proceed past a dead holder's lock"
lock_free || fail "lock not released after the run"
echo "  ok  SIGKILLed holder frees the lock at once, lock released on exit"

# Two concurrent acquirers: the winner's stub holds the run until the test sees
# the loser finish.
cp "$T/bin/ansible-pull" "$T/ansible-pull.orig"
cat > "$T/bin/ansible-pull" <<STUB
#!/bin/bash
for _ in \$(seq 300); do [[ -e "$T/release" ]] && exit 0; sleep 0.1; done
exit 9
STUB
rm -f "$T/state/run.lock" "$T"/race-* "$T/release"
for n in 1 2; do (rc=0; run apply >/dev/null 2>&1 || rc=$?; echo "$rc" > "$T/race-$n") & done
until compgen -G "$T/race-*" >/dev/null; do sleep 0.1; done
touch "$T/release"
wait
[[ "$(cat "$T"/race-1 "$T"/race-2 | sort | tr '\n' ' ')" == "0 75 " ]] || fail "concurrent runs: want exactly one winner: $(cat "$T"/race-1 "$T"/race-2 | tr '\n' ' ')"
cp "$T/ansible-pull.orig" "$T/bin/ansible-pull"
echo "  ok  two concurrent runs: exactly one wins, the other gets 75"

# A probe holding the lock for an instant must not make a run give up.
touch "$T/state/run.lock"; rm -f "$T/probe-held"
"$RT_PY" -c 'import fcntl, sys, time; f = open(sys.argv[1]); fcntl.flock(f, fcntl.LOCK_EX); open(sys.argv[2], "w").close(); time.sleep(0.3)' "$T/state/run.lock" "$T/probe-held" &
until [[ -e "$T/probe-held" ]]; do sleep 0.02; done
run apply >/dev/null 2>&1 || fail "a run gave up on a lock held briefly by a probe"
wait
echo "  ok  a brief probe hold is waited out"

# Anything but busy is a hard error with its message, never a silent skip.
cp "$T/tools/ansible-core/bin/python" "$T/python.orig"
printf '#!/bin/bash\necho "runtime exploded" >&2\nexit 3\n' > "$T/tools/ansible-core/bin/python"
rc=0; out="$(run apply 2>&1)" || rc=$?
[[ "$rc" == 1 && "$out" == *"cannot take the run lock"* && "$out" == *"runtime exploded"* && "$out" != *"another run"* ]] || fail "broken runtime python not a hard error (rc=$rc): $out"
rc=0; out="$(run _scheduled-check 2>&1)" || rc=$?
[[ "$rc" == 1 && "$out" == *"cannot take the run lock"* ]] || fail "scheduled run skipped silently on a broken runtime python (rc=$rc): $out"
cp "$T/python.orig" "$T/tools/ansible-core/bin/python"
echo "  ok  a broken runtime python is a hard error, not busy"

# The launching line names this run's log and carries the version.
head -n 1 "$T/state/progress.jsonl" | yq -p json -r '[.event, (.schema_version | tostring), .log] | join(" ")' > "$T/launching"
[[ "$(cat "$T/launching")" == "launching 1 $T/logs/"*"-apply.log" && -f "${T}/logs/$(basename "$(cut -d' ' -f3 "$T/launching")")" ]] || fail "launching line lacks schema_version/log: $(cat "$T/launching")"
echo "  ok  launching line carries schema_version and the run's log"

# 5b. A launcher failure before the playbook closes the progress file with a
#     failed `end`; a run's own `end` is left alone.
cp "$T/bin/ansible-pull" "$T/ansible-pull.ok"
printf '#!/bin/bash\nexit 3\n' > "$T/bin/ansible-pull"
run apply >/dev/null 2>&1 && fail "a failing pull did not fail the run"
[[ "$(tail -n 1 "$T/state/progress.jsonl" | yq -p json -r '.event + " " + .result')" == "end failed" ]] || fail "pre-run failure left no failed end"
[[ "$(grep -c '"event": "end"' "$T/state/progress.jsonl")" == 1 ]] || fail "expected exactly one end"
printf '#!/bin/bash\nprintf '"'"'{"event": "end", "result": "failed", "tasks": 7}\\n'"'"' >> "%s"\nexit 2\n' "$T/state/progress.jsonl" > "$T/bin/ansible-pull"
run apply >/dev/null 2>&1 && fail "a failing pull did not fail the run"
[[ "$(tail -n 1 "$T/state/progress.jsonl" | yq -p json -r '.tasks')" == 7 ]] || fail "the run's own end was clobbered"
cp "$T/ansible-pull.ok" "$T/bin/ansible-pull"
echo "  ok  pre-run failure writes a failed end, a run's own end is kept"

# 6. A leftover old-format run.lock/ directory is migrated once: refused while its
#    pid is alive, removed when the pid is dead or absent, and left alone when it
#    holds anything else.
rm -f "$T/state/run.lock"
mkdir "$T/state/run.lock"; sleep 30 & holder=$!; echo "$holder" > "$T/state/run.lock/pid"
rc=0; out="$(run apply 2>&1)" || rc=$?
[[ "$rc" == 75 && "$out" == *"pid $holder"* && -d "$T/state/run.lock" ]] || fail "a live old-format lock was not respected (rc=$rc): $out"
kill "$holder"; wait "$holder" 2>/dev/null || true
run apply >/dev/null 2>&1 || fail "a dead old-format lock directory was not cleaned up"
[[ -f "$T/state/run.lock" ]] || fail "the old lock directory was not replaced by a lock file"
rm -f "$T/state/run.lock"; mkdir "$T/state/run.lock"
run apply >/dev/null 2>&1 || fail "a pid-less old-format lock directory was not cleaned up"
rm -f "$T/state/run.lock"; mkdir "$T/state/run.lock"; touch "$T/state/run.lock/other"
rc=0; run apply >/dev/null 2>&1 || rc=$?
[[ "$rc" == 75 && -e "$T/state/run.lock/other" ]] || fail "a foreign directory at run.lock was removed (rc=$rc)"
rm -rf "$T/state/run.lock"
echo "  ok  old-format lock directory: live respected, dead or empty migrated, foreign content kept"

# 7. The play must be told which repo and ref this runner follows, or it re-renders
#    the runner from local.yml's defaults and silently un-forks it.
args="$(cat "$T/pull-args")"
[[ "$args" == *"-e tenon_repo_url=git@example.invalid:o/r.git"* ]] || fail "repo url not passed to the play: $args"
[[ "$args" == *"-e tenon_repo_branch=main"* ]] || fail "repo branch not passed to the play: $args"
echo "  ok  the play is told the repo url and branch"

# 8. `layers new` scaffolds a lintable layer named as asked, and refuses to overwrite.
# The name is checked by the module, run with the runtime's Python.
cp "$ROOT/scripts/tenon_machine.py" "$T/bin/"
mkdir -p "$T/pull/examples"
cp -R "$ROOT/examples/example-layer" "$T/pull/examples/example-layer"
(cd "$T" && run layers new acme >/dev/null) || fail "layers new failed"
[[ "$(yq -r '.name' "$T/acme/layer.yml")" == acme ]] || fail "scaffold not renamed"
"$ROOT/scripts/tenon-layers" lint --layer "$T/acme" >/dev/null || fail "scaffold does not lint"
(cd "$T" && run layers new acme >/dev/null 2>&1) && fail "layers new overwrote an existing dir"
(cd "$T" && run layers new ../x >/dev/null 2>&1) && fail "layers new accepted a bad name"
echo "  ok  layers new scaffolds a lintable layer, refuses overwrite and bad names"

# 8b. `layers sync` and `layers lint` pass the machine file and keep explicit flags.
printf '#!/bin/bash\necho "$*"\n' > "$T/bin/tenon-layers"
chmod +x "$T/bin/tenon-layers"
[[ "$(run layers sync)" == "sync" ]] || fail "layers sync added args without a machine file"
touch "$T/none.yml"
[[ "$(run layers sync)" == "sync --manifest $T/none.yml" ]] || fail "layers sync did not pass the manifest"
[[ "$(run layers sync --manifest y.yml)" == "sync --manifest y.yml" ]] || fail "layers sync overrode --manifest"
[[ "$(run layers lint)" == "lint --machine $T/none.yml" ]] || fail "layers lint args wrong"
[[ "$(run layers lint --layer x)" == "lint --layer x" ]] || fail "layers lint --layer got --machine or --manifest"
[[ "$(runc layers lint)" == "lint --cache $T/cache --machine $T/none.yml" ]] || fail "layers lint did not default --cache and --machine"
[[ "$(runc layers sync)" == "sync --manifest $T/none.yml --cache $T/cache" ]] || fail "layers sync did not default --cache"
[[ "$(runc layers sync --cache X)" == "sync --manifest $T/none.yml --cache X" ]] || fail "layers sync did not keep explicit --cache"
rm "$T/none.yml" "$T/bin/tenon-layers"

# 8c. The real tenon-layers lints through the real module, with the runtime's Python that
#     the rendered CLI exports (HOME is scratch, so the default path would not exist).
cp "$ROOT/scripts/tenon-layers" "$ROOT/scripts/tenon_machine.py" "$T/bin/"
mkdir -p "$T/tools/ansible-core/bin"
printf '#!/bin/bash\nexec "%s" "$@"\n' "$RT_PY" > "$T/tools/ansible-core/bin/python"
chmod +x "$T/tools/ansible-core/bin/python"
if cycle_out="$(run layers lint --layer "$ROOT/tests/fixtures/lint/cycle" 2>&1)"; then
    fail "layers lint accepted a requires cycle"
fi
[[ "$cycle_out" == *"requires cycle: cyc-a -> cyc-b -> cyc-a"* ]] || fail "layers lint did not report the cycle: $cycle_out"
rm -rf "$T/bin/tenon-layers" "$T/bin/tenon_machine.py"
echo "  ok  layers lint reports a requires cycle through the real script, module and exported runtime"
echo "  ok  layers sync/lint pass the manifest and respect explicit flags"

# 9. Pruning removes old successful logs and never an old failed one. A failed run
#    is identified by history.jsonl, so the log paths below must match it exactly.
printf '{"result":"failed","log":"%s"}\n{"result":"ok","log":"%s"}\n' \
    "$T/logs/old-failed.log" "$T/logs/old-ok.log" > "$T/state/history.jsonl"
touch -t 202001010000 "$T/logs/old-failed.log" "$T/logs/old-ok.log"
run apply >/dev/null 2>&1 || fail "apply failed before pruning"
[[ -e "$T/logs/old-failed.log" ]] || fail "pruning deleted a failed run's log"
[[ ! -e "$T/logs/old-ok.log" ]] || fail "pruning kept an old successful log"
echo "  ok  prune: an old failed log is kept, an old successful one removed"

# 10. status (text) against a fixture with changed, failed, partial and truncated
#     set. A task with no dest/item must not leave a trailing arrow.
rm -f "$T/state/last-success" "$T/state/last-success-upgrade" "$T/state/managed-paths.json"
cat > "$T/state/last-run.json" <<'JSON'
{"mode":"apply","result":"failed","finished":"2026-01-01T00:00:00+0000","duration_seconds":12,
 "partial":true,"truncated":true,"totals":{"changed":2,"failed":1},
 "changed":[{"task":"Install foo","dest":"/tmp/a"},{"task":"Loop task","item":"x"}],
 "failed":[{"task":"Broken"}]}
JSON
out="$(run status)"
for want in \
    "Last run:  apply — failed at 2026-01-01T00:00:00+0000 (12s)" \
    "(partial run — only part of the configuration was evaluated)" \
    "Changed:   2 task(s):" \
    "  - Install foo  →  /tmp/a" \
    "  - Loop task  →  x" \
    "  … list truncated" \
    "Failed:    1 task(s):" \
    "  - Broken" \
    "Run \`tenon log\` for the detail." \
    "Sync:      no successful scheduled run recorded yet"; do
    [[ "$out" == *"$want"* ]] || fail "status lacks '$want': $out"
done
[[ "$out" != *"Broken  →"* && "$out" != *BEHIND* && "$out" != *Orphans* ]] || fail "status shows what it should not: $out"
yq -i '.partial = true | .truncated = false' "$T/state/last-run.json"
out="$(run status)"
[[ "$out" == *"(partial run"* && "$out" != *"list truncated"* ]] || fail "partial-only status wrong: $out"
yq -i '.partial = false | .truncated = true' "$T/state/last-run.json"
out="$(run status)"
[[ "$out" == *"list truncated"* && "$out" != *"(partial run"* ]] || fail "truncated-only status wrong: $out"
yq -i '.mode = "check" | del(.partial) | del(.truncated) | del(.failed) | .totals.failed = 0' "$T/state/last-run.json"
out="$(run status)"
[[ "$out" == *"Drift:     2 task(s) would change:"* ]] || fail "check-mode drift line missing: $out"
[[ "$out" != *partial* && "$out" != *truncated* && "$out" != *Failed:* ]] || fail "status shows partial/truncated/failed for a clean check: $out"
yq -i '.changed = [] | .totals.changed = 0' "$T/state/last-run.json"
[[ "$(run status)" == *"Drift:     none"* ]] || fail "no-drift line missing"
ago 2 d '%Y-%m-%dT%H:%M:%S%z' > "$T/state/last-success"
[[ "$(run status)" == *"Sync:      ok — last successful scheduled run 2 day(s) ago"* ]] || fail "Sync ok line missing"
ago 20 d '%Y-%m-%dT%H:%M:%S%z' > "$T/state/last-success"
[[ "$(run status)" == *"Sync:      STALE — last successful scheduled run was 20 day(s) ago"* ]] || fail "Sync STALE line missing"
rm -f "$T/state/last-run.json"
[[ "$(run status)" == "No run recorded yet. Run \`tenon check\` to populate it." ]] || fail "empty-state message changed"
echo "  ok  status: changed/failed/partial/truncated, drift, sync, empty"

# 11. status --json, with the success stamp missing and present.
rm -f "$T/state/last-success" "$T/state/last-success-upgrade"
echo '{"mode":"check","result":"ok","finished":"x"}' > "$T/state/last-run.json"
js="$(run status --json)"
golden status <<<"$js"
[[ "$(yq -p json -r '.last_success' <<<"$js")" == null ]] || fail "last_success not null without a stamp: $js"
[[ "$(yq -p json -r '.days_since_success' <<<"$js")" == null ]] || fail "days_since_success not null without a stamp"
[[ "$(yq -p json -r '.stale' <<<"$js")" == false ]] || fail "stale without a stamp"
[[ "$(yq -p json -r '.days_since_upgrade_success' <<<"$js")" == null ]] || fail "days_since_upgrade_success not null without a stamp"
[[ "$(yq -p json -r '.last_run.result' <<<"$js")" == ok ]] || fail "last_run not embedded"
stamp="$(ago 20 d '%Y-%m-%dT%H:%M:%S%z')"
echo "$stamp" > "$T/state/last-success"
js="$(run status --json)"
[[ "$(yq -p json -r '.last_success' <<<"$js")" == "$stamp" ]] || fail "last_success not the stamp: $js"
[[ "$(yq -p json -r '.days_since_success' <<<"$js")" == 20 ]] || fail "days_since_success wrong: $js"
[[ "$(yq -p json -r '.stale' <<<"$js")" == true ]] || fail "20 days old is not stale"
rm -f "$T/state/last-run.json"
[[ "$(run status --json | yq -p json -r '.last_run')" == null ]] || fail "last_run not null without state"
echo "  ok  status --json: stamp missing/present, stale, last_run"

# 12. history [n]: the last n rows, a header, and a bad n is rejected (64).
printf '%s\n' \
    '{"finished":"2026-01-01T01:00:00+0000","mode":"check","result":"ok","partial":false,"changed":0,"failed":0,"duration_seconds":5,"log":"a"}' \
    '{"finished":"2026-01-02T01:00:00+0000","mode":"apply","result":"failed","partial":true,"changed":3,"failed":1,"duration_seconds":7,"log":"b"}' \
    '{"finished":"2026-01-03T01:00:00+0000","mode":"upgrade","result":"ok","partial":false,"changed":2,"failed":0,"duration_seconds":9,"log":"c"}' \
    > "$T/state/history.jsonl"
out="$(run history)"
[[ "$out" == *FINISHED*MODE*RESULT*CHANGED*FAILED*DURATION* ]] || fail "history header missing: $out"
[[ "$out" == *"2026-01-02T01:00:00+0000"*"apply*"*failed*3*1*7s* ]] || fail "partial row not starred: $out"
[[ "$out" == *"2026-01-01T01:00:00+0000"*check*ok* && "$out" != *"check*"* ]] || fail "plain row wrong: $out"
[[ "$out" == *"* = partial run"* ]] || fail "history footnote missing"
out="$(run history 1)"
[[ "$out" == *"2026-01-03"* && "$out" != *"2026-01-02"* ]] || fail "history 1 is not the last row only: $out"
err="$(run history abc 2>&1)" && fail "history abc accepted"
[[ "$err" == *"history: expected a number, got 'abc'"* ]] || fail "bad history n not explained: $err"
run history -1 >/dev/null 2>&1 && fail "history -1 accepted"
js="$(run history --json)"
golden history <<<"$js"
[[ "$(yq -p json -r '.schema' <<<"$js")" == 1 && "$(yq -p json -r '.entries | length' <<<"$js")" == 3 ]] || fail "history --json shape: $js"
[[ "$(run history 1 --json | yq -p json -r '.entries | length')" == 1 ]] || fail "history 1 --json is not one entry"
[[ "$(run history --json 2 | yq -p json -r '.entries[0].mode')" == apply ]] || fail "history --json n is not the tail"
rm "$T/state/history.jsonl"
[[ "$(run history)" == "No history yet. It is appended to by every run." ]] || fail "empty history message changed"
: > "$T/state/history.jsonl"
[[ "$(run history --json | yq -p json -o json -I0)" == '{"schema":1,"entries":[]}' ]] || fail "empty history file --json: $(run history --json)"
printf '%s\n%s' '{"mode":"check","result":"ok"}' '{"mode":"apply","resu' > "$T/state/history.jsonl"
js="$(run history --json)"
[[ "$(yq -p json -r '.entries | length' <<<"$js")" == 1 && "$(yq -p json -r '.entries[0].mode' <<<"$js")" == check ]] || fail "truncated last line lost the entries: $js"
rm "$T/state/history.jsonl"
[[ "$(run history --json | yq -p json -o json -I0)" == '{"schema":1,"entries":[]}' ]] || fail "empty history --json shape changed"
echo "  ok  history: rows, n, bad n rejected, empty"

# 13. log: empty dir, newest of two shown, --list newest first, bad n rejected (64).
rm -rf "$T/logs"; mkdir "$T/logs"
[[ "$(run log)" == "No logs yet in $T/logs" ]] || fail "empty log dir message changed"
[[ "$(run log --list)" == "No logs yet in $T/logs" ]] || fail "empty log --list message changed"
printf 'old1\nold2\n' > "$T/logs/20260101-000000-check.log"
printf 'new1\nnew2\nnew3\n' > "$T/logs/20260102-000000-apply.log"
out="$(run log)"
[[ "$out" == "── $T/logs/20260102-000000-apply.log"$'\n\nnew1\nnew2\nnew3' ]] || fail "log did not show the latest: $out"
[[ "$(run log 1)" == *new3 && "$(run log 1)" != *new2* ]] || fail "log 1 is not the last line"
[[ "$(run log --list)" == "$T/logs/20260102-000000-apply.log"$'\n'"$T/logs/20260101-000000-check.log" ]] || fail "log --list not newest first"
err="$(run log abc 2>&1)" && fail "log abc accepted"
[[ "$err" == *"log: expected a number, got 'abc'"* ]] || fail "bad log n not explained: $err"
rc=0; err="$(run log -1 2>&1)" || rc=$?
[[ "$rc" == 64 ]] || fail "log -1 exit $rc, want 64"
[[ "$err" == *"log: expected a number, got '-1'"* ]] || fail "log -1 not rejected: $err"
run log --list --json | golden log-list
[[ "$(run log --list --json | yq -p json -o json -I0)" == '{"schema":1,"logs":[{"path":"'"$T"'/logs/20260102-000000-apply.log","mode":"apply"},{"path":"'"$T"'/logs/20260101-000000-check.log","mode":"check"}]}' ]] || fail "log --list --json shape: $(run log --list --json)"
rm -f "$T"/logs/*.log
[[ "$(run log --list --json | yq -p json -o json -I0)" == '{"schema":1,"logs":[]}' ]] || fail "empty log --list --json shape changed"
tab_log="$T/logs/20260103-000000-we"$'\t'"ir\"d.log"
: > "$tab_log"
[[ "$(run log --list --json | yq -p json -r '.logs[0].path')" == "$tab_log" ]] || fail "control chars not escaped in log --list --json: $(run log --list --json)"
rm -f "$tab_log"
printf 'old1\nold2\n' > "$T/logs/20260101-000000-check.log"
printf 'new1\nnew2\nnew3\n' > "$T/logs/20260102-000000-apply.log"
echo "  ok  log: empty, latest, n, --list, bad n rejected"

# 13b. apply refuses --check (64) before the lock, sync or any run; --diff is fine.
rm -f "$T/pull-calls" "$T/git-calls"
for args in "--check" "--tags x --check"; do
    read -r -a argv <<< "$args"
    rc=0; err="$(run apply "${argv[@]}" 2>&1)" || rc=$?
    [[ "$rc" == 64 ]] || fail "apply $args exit $rc, want 64"
    [[ "$err" == *"apply: --check is a dry run; use 'tenon check'"* ]] || fail "apply $args not explained: $err"
done
[[ ! -e "$T/pull-calls" && ! -e "$T/git-calls" ]] || fail "refused apply ran"
lock_free || fail "refused apply locked"
[[ "$(printf '%s\n' "$T"/logs/*.log | wc -l | tr -d ' ')" == 2 ]] || fail "refused apply wrote a log"
run apply --diff >/dev/null 2>&1 || fail "apply --diff was refused"
echo "  ok  apply refuses --check, allows --diff"

# 13c. apply without a terminal is non-interactive but not partial; user args still make it partial.
run apply < /dev/null >/dev/null 2>&1 || fail "headless apply failed"
[[ "$(cat "$T/pull-args")" == *"-e tenon_interactive=false"*" local.yml" ]] || fail "headless apply stayed interactive: $(cat "$T/pull-args")"
[[ "$(cat "$T/pull-mode")" == "apply 0" ]] || fail "headless apply counted as partial: $(cat "$T/pull-mode")"
run apply --tags x < /dev/null >/dev/null 2>&1 || fail "headless apply --tags failed"
[[ "$(cat "$T/pull-mode")" == "apply 1" ]] || fail "apply --tags not partial: $(cat "$T/pull-mode")"
echo "  ok  headless apply: non-interactive, partial only for user args"

# 14. manifest: counts and sections from a fixture; missing file is a message.
[[ "$(run manifest)" == "No manifest yet. Run \`tenon check\` to populate it." ]] || fail "missing manifest message changed"
cat > "$T/state/managed-paths.json" <<'JSON'
{"schema_version":1,"generated":"2026-01-05T00:00:00+0000",
 "files":[{"path":"/h/.zshrc","role":"shell"},{"path":"/h/.gitconfig","role":"git"}],
 "directories":[{"path":"/h/bin"}],
 "backups":[{"path":"/h/.zshrc.bak"}],
 "orphans":[{"path":"/h/.old","role":"tmux","since":"2026-01-01"}]}
JSON
out="$(run manifest)"
for want in "Recorded:  2026-01-05T00:00:00+0000" "Files (2):" "/h/.zshrc" "shell" "/h/.gitconfig" \
    "Directories (1):" "  /h/bin" "Backup copies left behind (1):" "  /h/.zshrc.bak" \
    "No longer managed, still on disk (1):" "/h/.old" "was tmux" "since 2026-01-01" \
    "Nothing is deleted automatically."; do
    [[ "$out" == *"$want"* ]] || fail "manifest lacks '$want': $out"
done
run manifest --json | golden manifest
[[ "$(run manifest --json | yq -p json -r '.files | length')" == 2 ]] || fail "manifest --json not the file"
yq -i -o=json 'del(.backups[]) | del(.orphans[])' "$T/state/managed-paths.json"
out="$(run manifest)"
[[ "$out" != *"Backup copies"* && "$out" != *"No longer managed"* ]] || fail "empty backups/orphans still listed: $out"
echo "  ok  manifest: counts, sections, --json, empty sections hidden"

# 15. progress. Each branch reads the header (first line), the last line and the
#     file's mtime; there is no --json (the flag is ignored). Mutating any of the
#     parsed fields or the 300 s threshold must break one of these.
progress_file() { printf '%s\n' "$@" > "$T/state/progress.jsonl"; }
rm -f "$T/state/progress.jsonl"
[[ "$(run progress)" == "No run has recorded progress yet." ]] || fail "no-progress message changed"
run progress --json | golden progress-empty
[[ "$(run progress --json | yq -p json -o json -I0)" == '{"schema":1,"current_run":null,"head":null,"last":null}' ]] || fail "empty progress --json shape changed"

HEAD='{"event":"start","mode":"apply","run_id":"1","total_estimate":40}'
progress_file "$HEAD" '{"event":"task","n":10,"task":"Install foo"}'
[[ "$(run progress)" == "Not running. The last run (apply) was interrupted at task 10." ]] || fail "no lock must not read as running: $(run progress)"
progress_file '{"event":"launching","mode":"upgrade","run_id":"1","started":"x"}'
[[ "$(run progress)" == "Not running. The last run (upgrade) was interrupted at task 0." ]] || fail "launching with no lock must not read as starting"

# Everything below is a live run: the lock is held by a live pid.
hold_lock 120
progress_file '{"event":"launching","mode":"upgrade","run_id":"1","started":"x"}'
[[ "$(run progress)" == "upgrade  starting — syncing layers and fetching the orchestrator" ]] || fail "launching line changed"

progress_file "$HEAD" '{"event":"task","n":1,"task":"first"}' '{"event":"task","n":10,"task":"Install foo"}'
[[ "$(run progress)" == "apply  [#####...............] 25%  10/40"$'\n'"  now: Install foo" ]] || fail "running line changed: $(run progress)"
progress_file "$HEAD" '{"event":"task","n":50,"task":"Past the estimate"}'
[[ "$(run progress)" == "apply  [####################] 100%  50/40"$'\n'"  now: Past the estimate" ]] || fail "bar not clamped at 100%"
progress_file '{"event":"start","mode":"check","run_id":"1"}' '{"event":"task","n":4,"task":"No estimate"}'
[[ "$(run progress)" == "check  task 4 (no estimate yet — needs one completed run of this mode)"$'\n'"  now: No estimate" ]] || fail "no-estimate line changed"
js="$(run progress --json)"
golden progress-running <<<"$js"
[[ "$(yq -p json -r '.head.event + " " + .last.event + " " + (.current_run.pid | tostring)' <<<"$js")" == "start task $holder" ]] || fail "progress --json shape: $js"

progress_file "$HEAD" '{"event":"task","n":10,"task":"Install foo"}'
touch -t 202001010000 "$T/state/progress.jsonl"
out="$(run progress)"
[[ "$out" == "Stalled — no progress for "*"m, at task 10."$'\n'"  last: Install foo" ]] || fail "stalled line changed: $out"
touch -t "$(ago 3 M '%Y%m%d%H%M')" "$T/state/progress.jsonl"
[[ "$(run progress)" == "apply  [#####"* ]] || fail "a 3-minute-old file counted as stalled"
touch -t "$(ago 6 M '%Y%m%d%H%M')" "$T/state/progress.jsonl"
[[ "$(run progress)" == "Stalled"* ]] || fail "a 6-minute-old file not stalled"

progress_file "$HEAD" '{"event":"task","n":10,"task":"Install foo"}' '{"event":"end","result":"failed","tasks":12}'
touch -t 202001010000 "$T/state/progress.jsonl"
[[ "$(run progress)" == "Not running. Last run: apply — failed (12 task(s))" ]] || fail "ended line changed (and an old file must not read as stalled)"
progress_file '{"event":"launching","mode":"upgrade"}' '{"event":"end","result":"ok","tasks":0}'
[[ "$(run progress)" == "Not running. Last run: upgrade — ok (0 task(s))" ]] || fail "end marker after launching header not honoured"

# Half-written last line (no newline, invalid JSON): today yq yields nothing, so
# n and the task are empty and the run reads as live (fresh) or stalled at "?".
printf '%s\n%s' "$HEAD" '{"event":"task","n":3,"ta' > "$T/state/progress.jsonl"
out="$(run progress)"
[[ "$out" == "apply  [....................] 0%  /40"$'\n'"  now: " ]] || fail "half-written last line (fresh) changed: $out"
touch -t 202001010000 "$T/state/progress.jsonl"
out="$(run progress)"
[[ "$out" == "Stalled — no progress for "*"m, at task ?."$'\n'"  last: " ]] || fail "half-written last line (stale) changed: $out"
printf '%s\n%s' "$HEAD" '{"event":"end","result":"ok","tas' > "$T/state/progress.jsonl"
[[ "$(run progress)" != "Not running"* ]] || fail "a half-written end marker was taken as an end"
[[ "$(run progress --json | yq -p json -r '.head.event + " " + (.last | tostring)')" == "start null" ]] || fail "half-written last line not null in progress --json: $(run progress --json)"
echo "  ok  progress: absent, no lock, launching, running, clamp, no estimate, stalled, ended, half-written"

# 15b. status --json current_run: null without a live lock, else the contract
#      shape. Same live lock (pid $holder).
cr() { run status --json | yq -p json -o json -I0 ".current_run${1:-}"; }
progress_file '{"event":"start","mode":"check","run_id":"1-1"}'
run status --json | golden status-running
[[ "$(run status --json | yq -p json -r '.schema_version')" == null ]] || fail "status --json still carries schema_version"
[[ "$(run status --json | yq -p json -r '.schema')" == 1 ]] || fail "status --json lacks schema"
LOG="$T/logs/x.log"
progress_file "{\"schema_version\":1,\"event\":\"launching\",\"mode\":\"apply\",\"run_id\":\"$holder-9\",\"started\":\"2026-01-01T00:00:00+0000\",\"log\":\"$LOG\"}"
want="{\"run_id\":\"$holder-9\",\"mode\":\"apply\",\"pid\":$holder,\"started\":\"2026-01-01T00:00:00+0000\",\"log\":\"$LOG\",\"phase\":\"launching\",\"task\":null,\"n\":0,\"total\":null,\"indeterminate\":true}"
[[ "$(cr)" == "$want" ]] || fail "launching current_run wrong: $(cr)"
progress_file "{\"event\":\"start\",\"mode\":\"check\",\"run_id\":\"$holder-9\",\"started\":\"s\",\"log\":\"$LOG\",\"total_estimate\":40}" \
    '{"event":"task","n":1,"task":"first"}' '{"event":"task","n":10,"task":"Install | foo"}'
want="{\"run_id\":\"$holder-9\",\"mode\":\"check\",\"pid\":$holder,\"started\":\"s\",\"log\":\"$LOG\",\"phase\":\"running\",\"task\":\"Install | foo\",\"n\":10,\"total\":40,\"indeterminate\":false}"
[[ "$(cr)" == "$want" ]] || fail "running current_run wrong: $(cr)"
progress_file "{\"event\":\"start\",\"mode\":\"check\",\"run_id\":\"$holder-9\",\"started\":\"s\"}" '{"event":"task","n":50,"task":"t"}'
[[ "$(cr .indeterminate)" == "true" && "$(cr .total)" == null && "$(cr .log)" == null ]] || fail "no estimate not indeterminate: $(cr)"
progress_file "{\"event\":\"start\",\"mode\":\"check\",\"run_id\":\"$holder-9\",\"total_estimate\":40}" '{"event":"task","n":50,"task":"t"}'
[[ "$(cr .indeterminate)" == "true" && "$(cr .total)" == 40 ]] || fail "n past total not indeterminate: $(cr)"
touch -t 202001010000 "$T/state/progress.jsonl"
[[ "$(cr .phase)" == '"stalled"' && "$(cr .pid)" == "$holder" ]] || fail "old progress with a live lock not stalled: $(cr)"
progress_file '{"event":"start","mode":"apply","run_id":"1-1","total_estimate":40}' '{"event":"task","n":5,"task":"previous run"}'
[[ "$(cr .phase)" == '"launching"' && "$(cr .run_id)" == null && "$(cr .n)" == 0 ]] || fail "previous run's progress leaked into current_run: $(cr)"
kill "$holder"; wait "$holder" 2>/dev/null || true
progress_file "{\"event\":\"start\",\"mode\":\"check\",\"run_id\":\"$holder-9\"}" '{"event":"task","n":3,"task":"x"}'
[[ "$(cr)" == null ]] || fail "a dead lock holder still reads as running: $(cr)"
rm -f "$T/state/run.lock"
[[ "$(cr)" == null ]] || fail "no lock must be null: $(cr)"
rm -f "$T/state/progress.jsonl"
[[ "$(cr)" == null ]] || fail "no progress file, no lock must be null"
echo "  ok  status --json: current_run null/launching/running/stalled, indeterminate, dead lock, stale progress ignored"

# 15c. version --json: pins from the engine checkout, installed values from the
#      runtime (stubbed), schema constants lifted from the callback plugin.
mkdir -p "$T/pull/callback_plugins" "$T/tools/ansible-core/bin"
rm -f "$T/tools/ansible-core/bin/python"
cp "$ROOT/callback_plugins/tenon_state.py" "$T/pull/callback_plugins/"
printf 'python: "3.14"\nansible_core: "2.21.5"\nmitogen: "0.3.54"\n' > "$T/pull/runtime.yml"
# No runtime at all: the views need its Python, so one error names the fix, and nothing is printed on stdout.
rc=0; out="$(run version --json 2>"$T/version.err")" || rc=$?
[[ "$rc" == 1 && -z "$out" && "$(cat "$T/version.err")" == *"engine runtime is missing"*"bootstrap.sh"* ]] || fail "missing runtime not reported (rc=$rc): $out $(cat "$T/version.err")"
rc=0; run status >/dev/null 2>&1 || rc=$?
[[ "$rc" == 1 ]] || fail "status without a runtime exit $rc, want 1"
# A runtime whose probes fail (no version, no ansible, no mitogen) still reports its pins: behind.
# shellcheck disable=SC2016  # the stub's $1/$* expand when it runs
printf '#!/bin/bash\n[[ "$1" == *tenon_runstate.py ]] && exec "%s" "$@"\nexit 1\n' "$RT_PY" > "$T/tools/ansible-core/bin/python"
chmod +x "$T/tools/ansible-core/bin/python"
js="$(run version --json)"
golden version <<<"$js"
[[ "$(yq -p json -r '.schema' <<<"$js")" == 1 ]] || fail "version --json lacks schema: $js"
[[ "$(yq -p json -r '.runtime.python.pinned + " " + .runtime.ansible_core.pinned + " " + .runtime.mitogen.pinned' <<<"$js")" == "3.14 2.21.5 0.3.54" ]] || fail "version pins wrong: $js"
[[ "$(yq -p json -r '.runtime.behind' <<<"$js")" == true && "$(yq -p json -r '.runtime.python.installed' <<<"$js")" == null ]] || fail "missing runtime not behind: $js"
[[ "$(yq -p json -r '.engine.owner + " " + .engine.branch' <<<"$js")" == "o main" ]] || fail "version engine fields wrong: $js"
[[ "$(yq -p json -r '(.layer_schema_version | tostring) + " " + (.state_schemas | to_entries | map(.key + "=" + (.value | tostring)) | join(","))' <<<"$js")" == "2 last_run=1,manifest=1,history=1,progress=1" ]] || fail "version schemas wrong: $js"
# shellcheck disable=SC2016  # the stub's $1/$* expand when it runs
printf '#!/bin/bash\n[[ "$1" == *tenon_runstate.py ]] && exec "%s" "$@"\nif [[ "$*" == *mitogen* ]]; then echo 0.3.54; else echo 3.14.2; fi\n' "$RT_PY" > "$T/tools/ansible-core/bin/python"
printf '#!/bin/bash\necho "ansible [core 2.21.5]"\n' > "$T/bin/ansible"
chmod +x "$T/tools/ansible-core/bin/python" "$T/bin/ansible"
[[ "$(run version --json | yq -p json -r '.runtime.behind')" == false ]] || fail "matching runtime reported behind: $(run version --json)"
printf 'python: "3.14"\nansible_core: "2.22.0"\nmitogen: "0.3.54"\n' > "$T/pull/runtime.yml"
[[ "$(run version --json | yq -p json -r '.runtime.behind')" == true ]] || fail "lagging ansible-core not behind"
[[ "$(run version)" == *"BEHIND its pins"* ]] || fail "version text lacks BEHIND"
rm -rf "$T/pull" "$T/bin/ansible"
rm -f "$T/tools/ansible-core/bin/python"
printf '#!/bin/bash\nexec "%s" "$@"\n' "$RT_PY" > "$T/tools/ansible-core/bin/python"
chmod +x "$T/tools/ansible-core/bin/python"
rc=0; run version --bogus >/dev/null 2>&1 || rc=$?
[[ "$rc" == 64 ]] || fail "version --bogus exit $rc, want 64"
echo "  ok  version --json: pins, installed, behind, schemas"

# 16. upgrade, on a pty (it refuses without a terminal on stdin). ansible-pull is
#     stubbed to record TENON_SUDO_PASSWORD and its output; a yq stub records the
#     password as prune_logs sees it, i.e. after the run.
cat > "$T/bin/ansible-pull" <<STUB
#!/bin/bash
echo x >> "$T/pull-calls"
printf '%s\\n' "\$*" > "$T/pull-args"
printf '%s' "\${TENON_SUDO_PASSWORD-UNSET}" > "$T/pull-pw"
printf '%s %s\\n' "\${TENON_RUN_MODE-}" "\${TENON_RUN_PARTIAL-}" > "$T/pull-mode"
echo PULL-OUTPUT
exit "\${PULL_RC:-0}"
STUB
cat > "$T/bin/yq" <<STUB
#!/bin/bash
printf '%s' "\${TENON_SUDO_PASSWORD-UNSET}" > "$T/prune-pw"
exec "$(command -v yq)" "\$@"
STUB
chmod +x "$T/bin/ansible-pull" "$T/bin/yq"
cat > "$T/ptyrun.py" <<'PY'
import os, pty, sys
out, answers, cmd = sys.argv[1], sys.argv[2], sys.argv[3:]
pid, fd = pty.fork()
if pid == 0:
    if out != "-":
        os.dup2(os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC), 1)
    os.execvp(cmd[0], cmd)
os.write(fd, answers.encode())
buf = b""
while True:
    try:
        d = os.read(fd, 4096)
    except OSError:
        break
    if not d:
        break
    buf += d
sys.stdout.write(buf.decode().replace("\r", ""))
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
PY
# $1 answers typed on the terminal, $2 file for stdout ("-" keeps it on the pty).
upgrade_tty() {
    rm -f "$T"/pull-{calls,args,pw,mode} "$T/prune-pw"
    HOME="$T/home" PATH="$T/bin:$PATH" "$RT_PY" "$T/ptyrun.py" "$2" "$1" "$T/bin/tenon" upgrade
}

# 16a. --password-stdin and --yes, against a sudo stub that accepts only "good".
#      Darwin exercises `upgrade`, Linux `apply` (the only place each is used).
cat > "$T/bin/sudo" <<STUB
#!/bin/bash
echo x >> "$T/sudo-calls"
[[ "\$*" == *-S* ]] || exit 1
read -r line
[[ "\$line" == good ]]
STUB
chmod +x "$T/bin/sudo"
if [[ "$(uname -s)" == Darwin ]]; then pw_cmd=(upgrade --yes --password-stdin); else pw_cmd=(apply --password-stdin); fi
reset_pull() { rm -f "$T"/pull-{calls,args,pw,mode} "$T/sudo-calls"; }

reset_pull
printf 'good\n' | run "${pw_cmd[@]}" >/dev/null 2>&1 || fail "--password-stdin with the right password failed"
[[ "$(cat "$T/pull-pw")" == good ]] || fail "TENON_SUDO_PASSWORD did not reach ansible-pull"
[[ "$(wc -l < "$T/sudo-calls" | tr -d ' ')" == 1 ]] || fail "password validated more than once"
[[ "$(cat "$(latest_log)")" != *good* ]] || fail "the password reached the run log"
[[ "$(cat "$T/pull-mode")" == "apply 0" || "$(cat "$T/pull-mode")" == "upgrade 1" ]] || fail "--password-stdin changed partial: $(cat "$T/pull-mode")"
[[ "$(cat "$T/pull-args")" != *password-stdin* ]] || fail "--password-stdin reached ansible-pull"

reset_pull
rc=0; err="$(printf 'bad\n' | run "${pw_cmd[@]}" 2>&1)" || rc=$?
[[ "$rc" == 65 ]] || fail "wrong password exit $rc, want 65"
[[ "$err" == *"incorrect sudo password"* ]] || fail "wrong password not explained: $err"
[[ ! -e "$T/pull-calls" && "$(wc -l < "$T/sudo-calls" | tr -d ' ')" == 1 ]] || fail "wrong password ran or retried"

reset_pull
printf '\n' | run "${pw_cmd[@]}" >/dev/null 2>&1 || fail "an empty password line failed"
[[ "$(cat "$T/pull-pw")" == UNSET && ! -e "$T/sudo-calls" ]] || fail "an empty password line was exported or validated"

reset_pull
run upgrade --yes </dev/null >/dev/null 2>&1 || fail "upgrade --yes without a terminal failed"
[[ "$(cat "$T/pull-pw")" == UNSET && "$(cat "$T/pull-args")" == *"--tags upgrade -e tenon_upgrade_assume_yes=true local.yml"* ]] || fail "upgrade --yes ran wrongly"
echo "  ok  --password-stdin: good, wrong (65, one try), empty; upgrade --yes without a terminal"

# 16b. status --json schedule, from the render profile.
if [[ "$(uname -s)" == Darwin ]]; then want='{"upgrade":"09:05","check":"10:00"}'; else want=null; fi
[[ "$(run status --json | yq -p json -o json -I0 '.schedule')" == "$want" ]] || fail "status --json schedule wrong: $(run status --json)"
echo "  ok  status --json: schedule"

# 16b2. orphans: list with safe/unsafe, then remove/forget against a fixture manifest and a stub brew.
mkdir -p "$T/tools/ansible-core/bin" "$T/home/orph/dir" "$T/backups"
ln -sf "$RT_PY" "$T/tools/ansible-core/bin/python"
cp "$ROOT/scripts/tenon-orphans" "$T/bin/tenon-orphans"
printf 'one\n' > "$T/home/orph/clean"; printf 'changed\n' > "$T/home/orph/edited"; printf 'x\n' > "$T/home/orph/nosha"
printf 'a\n' > "$T/home/orph/forgotten"; printf 'b\n' > "$T/home/orph/forced"
"$RT_PY" - "$T" <<'PY'
import hashlib, json, sys
t = sys.argv[1]; o = t + "/home/orph"
h = lambda b: hashlib.sha256(b).hexdigest()
pkg = lambda m, n, since: {"manager": m, "name": n, "layer": None, "capability": None, "since": since}
json.dump({
    "files": [],
    "orphans": [
        {"path": o + "/clean", "sha256": h(b"one\n"), "layer": "base", "since": "2026-01-01"},
        {"path": o + "/edited", "sha256": h(b"two\n"), "since": "2026-01-02"},
        {"path": o + "/nosha", "since": "2026-01-03"},
        {"path": o + "/dir", "sha256": h(b""), "since": "2026-01-04"},
        {"path": o + "/gone", "sha256": h(b"x"), "since": "2026-01-05"},
        {"path": o + "/forgotten", "sha256": h(b"a\n"), "since": "2026-01-06"},
        {"path": o + "/forced", "sha256": h(b"zzz"), "since": "2026-01-07"},
    ],
    "packages": [pkg("brew", "keep", None)],
    "package_orphans": [pkg("brew", "wget", "2026-02-01"), pkg("cask", "appa", "2026-02-02"),
                        pkg("brew", "notinstalled", "2026-02-03"), pkg("brew", "keep", "2026-02-04")],
}, open(t + "/state/managed-paths.json", "w"))
PY
cat > "$T/bin/brew" <<STUB
#!/bin/bash
echo "\$*" >> "$T/brew-calls"
case "\$1 \$2" in
    "list --formula") printf 'wget\nkeep\n' ;;
    "list --cask") printf 'appa\n' ;;
    "uninstall --formula") [[ -z "\${BREW_REFUSE:-}" ]] || { echo "Error: Refusing to uninstall \$3 because it is required by foo" >&2; exit 1; } ;;
    "uninstall --cask") echo "askpass=\${SUDO_ASKPASS-} pw=\${TENON_SUDO_PASSWORD-}" >> "$T/brew-env"
        [[ -z "\${BREW_QUITFAIL:-}" ]] || { for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo "line\$i"; done; echo "Warning: Application 'x' did not quit." >&2; exit 1; } ;;
esac
STUB
chmod +x "$T/bin/brew"
oid() { run orphans --json | yq -p json -r '.orphans[] | select(.path == "'"$1"'" or .name == "'"$1"'") | .id'; }
field() { run orphans --json | yq -p json -r '.orphans[] | select(.path == "'"$1"'" or .name == "'"$1"'") | '"$2"; }

rm -f "$T/brew-calls"
js="$(run orphans --json)"
golden orphans <<<"$js"
[[ "$(grep -c '^list ' "$T/brew-calls")" == 2 ]] || fail "brew list did not run once per manager: $(cat "$T/brew-calls")"
[[ "$(yq -p json -r '.schema' <<<"$js")" == 1 && "$(yq -p json -r '.schema_version' <<<"$js")" == null && "$(yq -p json -r '.orphans | length' <<<"$js")" == 8 ]] || fail "orphans --json shape: $js"
[[ "$(field "$T/home/orph/clean" .safe)" == true && "$(field "$T/home/orph/clean" .layer)" == base ]] || fail "an unchanged file is not safe: $js"
[[ "$(field "$T/home/orph/edited" .safe)" == false && "$(field "$T/home/orph/edited" .reason)" == *modified* ]] || fail "an edited file is safe: $js"
[[ "$(field "$T/home/orph/nosha" .safe)" == false && "$(field "$T/home/orph/nosha" .reason)" == *checksum* ]] || fail "a file with no checksum is safe: $js"
[[ "$(field wget .safe)" == false && "$(field wget .reason)" == "may have been installed before tenon" && "$(field wget .kind)" == package && "$(field appa .manager)" == cask ]] || fail "package orphans wrong: $js"
[[ "$(yq -p json -r '[.orphans[] | select(.name == "notinstalled" or .name == "keep" or (.path // "") == "'"$T/home/orph/gone"'")] | length' <<<"$js")" == 0 ]] || fail "absent, re-desired or gone orphans listed: $js"
[[ "$(oid "$T/home/orph/clean")" =~ ^[0-9a-f]{12}$ && "$(oid "$T/home/orph/clean")" == "$(yq -p json -r '.orphans[] | select(.path == "'"$T/home/orph/clean"'") | .id' <<<"$js")" ]] || fail "orphan id not stable"
out="$(run orphans)"
[[ "$out" == *"$T/home/orph/clean"* && "$out" == *unsafe* && "$out" == *"brew:wget"* ]] || fail "orphans text: $out"
[[ "$(run status --json | yq -p json -r '.orphans')" == 11 ]] || fail "status --json orphans is not the stored count: $(run status --json)"
echo "  ok  orphans: shape, safe/unsafe, packages need installation, stable ids, stored count in status"

clean_id="$(oid "$T/home/orph/clean")"; edited_id="$(oid "$T/home/orph/edited")"; nosha_id="$(oid "$T/home/orph/nosha")"
dir_id="$(oid "$T/home/orph/dir")"; wget_id="$(oid wget)"; appa_id="$(oid appa)"; forgotten_id="$(oid "$T/home/orph/forgotten")"
forced_id="$(oid "$T/home/orph/forced")"
rc=0; run orphans remove "$clean_id" deadbeef >/dev/null 2>&1 || rc=$?
[[ "$rc" == 64 && -e "$T/home/orph/clean" ]] || fail "an unknown id did not stop everything (rc=$rc)"
rc=0; run orphans remove >/dev/null 2>&1 || rc=$?
[[ "$rc" == 64 ]] || fail "remove without ids exit $rc, want 64"
hold_lock 30
rc=0; run orphans remove "$clean_id" >/dev/null 2>&1 || rc=$?
kill "$holder"; wait "$holder" 2>/dev/null || true
[[ "$rc" == 75 && -e "$T/home/orph/clean" ]] || fail "a busy remove did not exit 75 untouched (rc=$rc)"
echo "  ok  orphans remove: unknown id 64 and nothing done, no ids 64, busy 75"

res="$(run orphans remove --json "$clean_id")" || fail "removing a safe file failed: $res"
golden orphans-remove <<<"$res"
[[ "$(yq -p json -r '.results[0].id + " " + (.results[0].ok | tostring)' <<<"$res")" == "$clean_id true" ]] || fail "remove --json: $res"
[[ ! -e "$T/home/orph/clean" && "$(cat "$T"/backups/trash/*/"${T#/}"/home/orph/clean)" == one ]] || fail "the file was not moved into the trash under its own path"
[[ -z "$(oid "$T/home/orph/clean")" && "$(yq -p json -r '.orphans | length' "$T/state/managed-paths.json")" == 6 && "$(yq -p json -r '.packages | length' "$T/state/managed-paths.json")" == 1 ]] || fail "removed orphan still listed, or the rest of the manifest changed"
rc=0; out="$(run orphans remove "$edited_id" "$nosha_id" 2>&1)" || rc=$?
[[ "$rc" == 1 && -e "$T/home/orph/edited" && -e "$T/home/orph/nosha" && "$out" == *"--force"* ]] || fail "unsafe files moved without --force (rc=$rc): $out"
rc=0; out="$(run orphans remove --force "$dir_id" 2>&1)" || rc=$?
[[ "$rc" == 1 && -d "$T/home/orph/dir" && "$out" == *directory* ]] || fail "a directory was removed (rc=$rc): $out"
rc=0; run orphans remove --force "$edited_id" "$nosha_id" >/dev/null 2>&1 || rc=$?
[[ "$rc" == 0 && ! -e "$T/home/orph/edited" && ! -e "$T/home/orph/nosha" && "$(cat "$T"/backups/trash/*/"${T#/}"/home/orph/edited)" == changed ]] || fail "--force did not move unsafe files (rc=$rc)"
echo "  ok  orphans remove: safe file moved to the trash under its path, unsafe needs --force, directories never"

run orphans forget "$forgotten_id" >/dev/null || fail "forget failed"
[[ -e "$T/home/orph/forgotten" && -z "$(oid "$T/home/orph/forgotten")" ]] || fail "forget touched the file or kept the orphan"
rc=0; run orphans forget deadbeef >/dev/null 2>&1 || rc=$?
[[ "$rc" == 64 ]] || fail "forget of an unknown id exit $rc, want 64"
echo "  ok  orphans forget: drops the entry, leaves the file, unknown id 64"

rm -f "$T/brew-calls"
rc=0; out="$(BREW_QUITFAIL=1 run orphans remove "$appa_id" 2>&1)" || rc=$?
[[ "$rc" == 1 && "$out" == *line12* && "$out" == *line4* && "$out" != *line2$'\n'* && "$out" == *"quit appa and try again"* ]] || fail "multi-line brew failure not tailed (rc=$rc): $out"
olog="$(latest_log)"
[[ "$(grep -c '^line' "$olog")" == 12 && "$(grep -c 'FAILED' "$olog")" == 1 && "$(grep -c 'tenon orphans remove' "$olog")" == 1 ]] || fail "orphans log incomplete: $(cat "$olog")"
rm -f "$T/brew-calls"
rc=0; out="$(BREW_REFUSE=1 run orphans remove "$wget_id" 2>&1)" || rc=$?
[[ "$rc" == 1 && "$out" == *"Refusing to uninstall"* && -n "$(oid wget)" ]] || fail "a brew refusal was not reported per item (rc=$rc): $out"
run orphans remove "$wget_id" "$appa_id" >/dev/null || fail "package removal failed"
[[ "$(grep -c '^uninstall' "$T/brew-calls")" == 3 && "$(grep -c '^uninstall --formula wget$' "$T/brew-calls")" == 2 && "$(grep -c '^uninstall --cask appa$' "$T/brew-calls")" == 1 ]] || fail "wrong brew calls: $(cat "$T/brew-calls")"
[[ "$(cat "$T/brew-calls")" != *--force* && "$(cat "$T/brew-calls")" != *--zap* ]] || fail "brew was forced: $(cat "$T/brew-calls")"
[[ -z "$(oid wget)" && -z "$(oid appa)" ]] || fail "uninstalled packages still listed"
rc=0; run orphans remove --force "$forced_id" >/dev/null 2>&1 || rc=$?
[[ "$rc" == 0 && ! -e "$T/home/orph/forced" ]] || fail "--force on a modified file failed (rc=$rc)"
lock_free || fail "orphans left the lock behind"
echo "  ok  orphans remove: brew uninstall per package, refusal reported, no --force/--zap, lock released"

mkdir -p "$T/outside"; printf 'o\n' > "$T/outside/f"; printf 'm\n' > "$T/home/orph/managed"; printf 'd\n' > "$T/home/orph/dotdot"
"$RT_PY" - "$T" <<'PY'
import hashlib, json, sys
t = sys.argv[1]
p = t + "/state/managed-paths.json"
m = json.load(open(p))
h = hashlib.sha256
rows = [(t + "/outside/f", b"o\n"), (t + "/home/orph/managed", b"m\n"), (t + "/home/orph/../orph/dotdot", b"d\n")]
m["orphans"] = [{"path": path, "sha256": h(b).hexdigest(), "since": "x"} for path, b in rows]
m["files"] = [{"path": t + "/home/orph/managed"}]
json.dump(m, open(p, "w"))
PY
for p in "$T/outside/f" "$T/home/orph/managed" "$T/home/orph/../orph/dotdot"; do
    rc=0; out="$(run orphans remove --force "$(oid "$p")" 2>&1)" || rc=$?
    [[ "$rc" == 1 && "$out" == *refused* && -e "$p" ]] || fail "unsafe path not refused even with --force: $p (rc=$rc) $out"
done
echo "  ok  orphans remove: outside \$HOME, managed again, or non-normalised paths are refused"

if [[ "$(uname -s)" == Darwin ]]; then
    "$RT_PY" - "$T" <<'PY'
import json, sys
p = sys.argv[1] + "/state/managed-paths.json"
m = json.load(open(p))
m["package_orphans"] = [{"manager": "cask", "name": "appa", "layer": None, "capability": None, "since": "x"}]
json.dump(m, open(p, "w"))
PY
    appa_id="$(oid appa)"
    rm -f "$T/brew-calls" "$T/brew-env" "$T/sudo-calls"
    rc=0; err="$(printf 'bad\n' | run orphans remove --password-stdin "$appa_id" 2>&1)" || rc=$?
    [[ "$rc" == 65 && ! -e "$T/brew-calls" ]] || fail "wrong sudo password: rc=$rc $err"
    printf 'good\n' | run orphans remove --password-stdin "$appa_id" >/dev/null || fail "cask removal with a good password failed"
    [[ "$(cat "$T/brew-env")" == "askpass=$T/pull/scripts/askpass pw=good" ]] || fail "askpass/password did not reach brew: $(cat "$T/brew-env")"
else
    rc=0; run orphans remove --password-stdin x >/dev/null 2>&1 || rc=$?
    [[ "$rc" == 64 ]] || fail "--password-stdin on Linux exit $rc, want 64"
fi
rm -f "$T/state/managed-paths.json" "$T/brew-calls" "$T/brew-env" "$T/bin/brew" "$T/sudo-calls"
echo "  ok  orphans remove: cask sudo via --password-stdin (65 on a wrong one)"

# 16c. capabilities: merged list, select/deselect rewrite machine.yml through the module without losing data, unknown ids change nothing.
mkdir -p "$T/cache"
cp -R "$ROOT"/tests/fixtures/capabilities/cache/. "$T/cache/"
cp "$ROOT/tests/fixtures/capabilities/machine.yml" "$T/none.yml"
cp "$ROOT/scripts/tenon-layers" "$ROOT/scripts/tenon_machine.py" "$T/bin/"
# A wrapper, not a symlink: a venv's python only finds its packages by its own path.
rm -f "$T/tools/ansible-core/bin/python"
printf '#!/bin/bash\nexec "%s" "$@"\n' "$RT_PY" > "$T/tools/ansible-core/bin/python"
chmod +x "$T/tools/ansible-core/bin/python"
js="$(runc capabilities --json)"
golden capabilities <<<"$js"
[[ "$(yq -p json -r '.capabilities | length' <<<"$js")" == 3 ]] || fail "capabilities list wrong: $js"
[[ "$(yq -p json -r '.capabilities[] | select(.id == "x") | .layer + " " + .desc + " " + (.selected | tostring)' <<<"$js")" == "b override x true" ]] || fail "highest-priority layer did not win: $js"
[[ "$(yq -p json -r '.capabilities[] | select(.id == "y") | .requires + " " + (.active | tostring) + " " + (.selected | tostring)' <<<"$js")" == "x true false" ]] || fail "requires/adopt wrong: $js"
runc capabilities select flag y --platform Linux >/dev/null || fail "select failed"
[[ "$(yq -o=json -I0 '.selected_capabilities' "$T/none.yml")" == '["x","flag","y"]' ]] || fail "select wrong: $(cat "$T/none.yml")"
[[ "$(yq -p json -o json -I0 '[.capabilities[] | select(.offerable) | .id]' <<<"$(runc capabilities --json --platform Darwin)")" == '["flag"]' ]] || fail "offerable on Darwin wrong"
[[ "$(yq -p json -o json -I0 '[.capabilities[] | select(.offerable) | .id]' <<<"$(runc capabilities --json --platform Linux)")" == '["flag","x","y"]' ]] || fail "offerable on Linux wrong"
before="$(cat "$T/none.yml")"
rc=0; err="$(runc capabilities select y --platform Darwin 2>&1)" || rc=$?
[[ "$rc" == 64 && "$err" == *"'y' is not offerable on Darwin"* && "$err" == *"Linux"* && "$(cat "$T/none.yml")" == "$before" ]] || fail "non-offerable select: rc=$rc $err"
[[ "$(yq -r '[.layers[].name] | join(",")' "$T/none.yml")" == "b,a" ]] || fail "select dropped the layers: $(cat "$T/none.yml")"
out="$(runc capabilities deselect x flag)" || fail "deselect failed"
[[ "$out" == *"Nothing is uninstalled"* ]] || fail "deselect did not say it removes nothing: $out"
[[ "$(yq -o=json -I0 '.selected_capabilities' "$T/none.yml")" == '["y"]' ]] || fail "deselect wrong: $(cat "$T/none.yml")"
before="$(cat "$T/none.yml")"
rc=0; err="$(runc capabilities select flag nope 2>&1)" || rc=$?
[[ "$rc" == 64 && "$err" == *"no layer declares capability 'nope'"* && "$(cat "$T/none.yml")" == "$before" ]] || fail "unknown id: rc=$rc $err"
rc=0; runc capabilities select >/dev/null 2>&1 || rc=$?
[[ "$rc" == 64 ]] || fail "select with no ids exit $rc, want 64"
rm -rf "$T/none.yml" "$T/cache" "$T/bin/tenon-layers"
echo "  ok  capabilities: list, select, deselect, unknown id"

# 16d. orphans declared by unselected capabilities: found from the registry, deduped, forgettable, removable.
mkdir -p "$T/cache"
cp -R "$ROOT"/tests/fixtures/orphan-caps/cache/. "$T/cache/"
cp "$ROOT/tests/fixtures/orphan-caps/machine.yml" "$T/none.yml"
cp "$ROOT/scripts/tenon-layers" "$T/bin/tenon-layers"
printf 'offc\n' > "$T/cask-installed"
cat > "$T/bin/brew" <<STUB
#!/bin/bash
echo "\$*" >> "$T/brew-calls"
case "\$1 \$2" in
    "list --formula") printf 'keepme\nofff\nadopted\n' ;;
    "list --cask") cat "$T/cask-installed" ;;
    "uninstall --cask") : > "$T/cask-installed" ;;
esac
STUB
chmod +x "$T/bin/brew"
"$RT_PY" - "$T" <<'PY'
import json, sys
t = sys.argv[1]
pkg = lambda m, n: {"manager": m, "name": n, "layer": "l", "capability": "off"}
json.dump({"files": [], "orphans": [], "package_orphans": [],
           "packages": [{"manager": "brew", "name": "keepme", "layer": None, "capability": None}],
           "unselected_packages": [pkg("brew", "offf"), pkg("cask", "offc")]},
          open(t + "/state/managed-paths.json", "w"))
PY
rm -f "$T/brew-calls"
js="$(runc orphans --json)"
[[ "$(yq -p json -r '[.orphans[] | .manager + ":" + .name] | sort | join(",")' <<<"$js")" == "brew:offf,cask:offc" ]] || fail "registry-derived orphans wrong: $js"
[[ "$(yq -p json -r '.orphans[] | select(.name == "offf") | .layer + " " + .capability + " " + (.safe | tostring) + " " + .reason' <<<"$js")" == "l off false declared by unselected capability off; may have been installed outside tenon" ]] || fail "attribution/reason wrong: $js"
[[ "$(grep -c '^list ' "$T/brew-calls")" == 2 ]] || fail "brew list did not run once per manager: $(cat "$T/brew-calls")"
[[ "$(runc status --json | yq -p json -r '.orphans')" == 2 ]] || fail "status --json does not count unselected packages"
coid() { runc orphans --json | yq -p json -r '.orphans[] | select(.name == "'"$1"'") | .id'; }
runc orphans forget "$(coid offf)" >/dev/null || fail "forget of a registry-derived orphan failed"
[[ -z "$(coid offf)" && "$(yq -p json -r '.forgotten | length' "$T/state/managed-paths.json")" == 1 ]] || fail "a forgotten package reappeared or was not stored"
[[ "$(runc status --json | yq -p json -r '.orphans')" == 1 ]] || fail "a forgotten package is still counted"
runc orphans remove "$(coid offc)" >/dev/null || fail "removing a registry-derived package failed"
[[ "$(grep -c '^uninstall --cask offc$' "$T/brew-calls")" == 1 && -z "$(coid offc)" ]] || fail "registry-derived package not uninstalled: $(cat "$T/brew-calls")"
rm -rf "$T/none.yml" "$T/cache" "$T/bin/tenon-layers" "$T/bin/brew" "$T/cask-installed" "$T/brew-calls" "$T/state/managed-paths.json"
echo "  ok  orphans: unselected capabilities' installed packages listed, counted, forgettable, removable"

# Linux upgrades need no root (no casks; pacman is left to a full system
# upgrade), so there is no password prompt and nothing is exported.
if [[ "$(uname -s)" != Darwin ]]; then
    rc=0; out="$(upgrade_tty $'y\n' -)" || rc=$?
    [[ "$rc" == 0 && "$out" == *"Proceed? [y/N]: "* && "$out" != *password* ]] || fail "linux upgrade prompts changed: rc=$rc $out"
    [[ "$(cat "$T/pull-pw")" == UNSET ]] || fail "linux upgrade exported a password"
    [[ "$(cat "$T/pull-args")" == *"--tags upgrade -e tenon_upgrade_assume_yes=true local.yml"* ]] || fail "upgrade args changed: $(cat "$T/pull-args")"
    rc=0; out="$(upgrade_tty $'n\n' -)" || rc=$?
    [[ "$rc" == 0 && "$out" == *"Aborted — nothing changed."* && ! -e "$T/pull-calls" ]] || fail "declining did not abort cleanly: rc=$rc $out"
    echo "  ok  upgrade (Linux): one confirmation, no password, decline aborts"
    exit 0
fi

rc=0; out="$(upgrade_tty $'y\nhunter2\n' -)" || rc=$?
[[ "$rc" == 0 ]] || fail "upgrade failed: rc=$rc $out"
[[ "$out" == *"Proceed? [y/N]: "* && "$out" == *"macOS password (Enter to skip those casks): "* ]] || fail "prompts changed: $out"
[[ "$out" == *PULL-OUTPUT* ]] || fail "upgrade did not stream ansible-pull to the terminal: $out"
[[ "$(cat "$(latest_log)")" != *hunter2* ]] || fail "the password reached the run log"
[[ "$(cat "$T/pull-pw")" == hunter2 ]] || fail "TENON_SUDO_PASSWORD did not reach ansible-pull"
[[ "$(cat "$T/pull-args")" == *"--tags upgrade -e tenon_upgrade_assume_yes=true local.yml"* ]] || fail "upgrade args changed: $(cat "$T/pull-args")"
[[ "$(cat "$T/pull-mode")" == "upgrade 1" ]] || fail "upgrade not recorded as a partial upgrade run: $(cat "$T/pull-mode")"
[[ "$(cat "$T/prune-pw")" == UNSET ]] || fail "TENON_SUDO_PASSWORD still set after the run (prune saw it)"
[[ "$(cat "$(latest_log)")" == *PULL-OUTPUT* ]] || fail "upgrade did not keep its output in the run log"
lock_free || fail "upgrade left the lock behind"
[[ "$(yq -p json -o json -r '.mode' "$T/state/progress.jsonl")" == upgrade ]] || fail "upgrade did not claim the progress file"

rc=0; out="$(upgrade_tty $'y\n\n' -)" || rc=$?
[[ "$rc" == 0 && "$(cat "$T/pull-pw")" == UNSET ]] || fail "an empty password was exported: rc=$rc pw=$(cat "$T/pull-pw")"

rc=0; out="$(upgrade_tty $'n\n' -)" || rc=$?
[[ "$rc" == 0 && "$out" == *"Aborted — nothing changed."* ]] || fail "declining did not abort cleanly: rc=$rc $out"
[[ ! -e "$T/pull-calls" && "$out" != *"macOS password"* ]] || fail "declining still went on"

rc=0; out="$(PULL_RC=3 upgrade_tty $'y\nhunter2\n' -)" || rc=$?
[[ "$rc" == 3 ]] || fail "ansible-pull's exit code not returned: rc=$rc"
[[ ! -e "$T/prune-pw" ]] || fail "a failed upgrade pruned logs"

# Not a terminal on stdout: the run is still teed to stdout and logged, and the
# password still reaches ansible-pull. (Today no notification is sent either way;
# notify() calls an absolute /usr/bin/osascript, so it cannot be stubbed here.)
rc=0; upgrade_tty $'y\nhunter2\n' "$T/upgrade-stdout" >/dev/null || rc=$?
[[ "$rc" == 0 && "$(cat "$T/upgrade-stdout")" == *PULL-OUTPUT* ]] || fail "non-tty stdout: output no longer teed: rc=$rc"
[[ "$(cat "$T/pull-pw")" == hunter2 && "$(cat "$(latest_log)")" == *PULL-OUTPUT* ]] || fail "non-tty stdout: password or log lost"

rc=0; out="$(run upgrade </dev/null 2>&1)" || rc=$?
[[ "$rc" == 1 && "$out" == *"tenon upgrade needs a terminal to confirm on."* ]] || fail "no-terminal refusal changed: rc=$rc $out"
echo "  ok  upgrade: prompts, password reaches ansible-pull and is gone after, decline, rc, non-tty stdout, no terminal"

# 17. A held lock refuses the upgrade AFTER the prompts, without running anything.
rm -f "$T/pull-calls" "$T/prune-pw"
hold_lock 30
printf '{"event":"sentinel"}\n' > "$T/state/progress.jsonl"
rc=0; out="$(upgrade_tty $'y\nhunter2\n' -)" || rc=$?
kill "$holder"; wait "$holder" 2>/dev/null || true
[[ "$rc" == 75 ]] || fail "a locked upgrade did not exit 75: rc=$rc"
[[ "$out" == *"macOS password"* ]] || fail "the lock was checked before the prompts"
[[ "$out" == *"another run is in progress (pid $holder)"* ]] || fail "refusal does not name the holder: $out"
[[ "$out" != *PULL-OUTPUT* ]] || fail "locked upgrade ran"
[[ ! -e "$T/pull-calls" && ! -e "$T/prune-pw" ]] || fail "ansible-pull ran while the lock was held"
[[ "$(cat "$T/state/progress.jsonl")" == '{"event":"sentinel"}' ]] || fail "a refused upgrade clobbered the live run's progress"
echo "  ok  upgrade: a held lock refuses after the prompts and runs nothing"
