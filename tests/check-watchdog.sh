#!/bin/bash
# A hanging section must be killed with its children, reported as TIMEOUT with its log tail,
# and fail the gate. Runs a copy of check.sh whose extra section sleeps; the copy sits in
# scripts/ because check.sh resolves the repo from its own location.
set -euo pipefail
cd "$(dirname "$0")/.."

T="$(mktemp -d)"
COPY="scripts/.check-watchdog-copy.sh"
trap 'rm -rf -- "$T" "$COPY"' EXIT
# shellcheck disable=SC2016 # the function body expands when the copied section runs
sed -e '1a\
section_hang() { echo "before the hang"; sleep 300 \& echo $! > "$HANG_PID"; wait; }' \
    -e 's/^SECTIONS=(shellcheck /SECTIONS=(hang shellcheck /' scripts/check.sh > "$COPY"
chmod +x "$COPY"

for mode in quiet verbose; do
    flag=(); [[ "$mode" == quiet ]] || flag=(-v)
    rm -f "$T/pid"
    start=$SECONDS
    rc=0
    out="$(HANG_PID="$T/pid" TENON_CHECK_SECTION_TIMEOUT=2 "$COPY" ${flag[@]+"${flag[@]}"} hang 2>&1)" || rc=$?
    took=$((SECONDS - start))
    [[ "$rc" == 1 ]] || { echo "ERROR: $mode: expected exit 1, got $rc: $out" >&2; exit 1; }
    [[ "$out" == *"==> hang ... TIMEOUT after 2s"* && "$out" == *"before the hang"* ]] \
        || { echo "ERROR: $mode: no TIMEOUT report with the log tail: $out" >&2; exit 1; }
    (( took <= 8 )) || { echo "ERROR: $mode: the watchdog took ${took}s" >&2; exit 1; }
    pid="$(<"$T/pid")"
    ! kill -0 "$pid" 2>/dev/null || { echo "ERROR: $mode: the sleeping child $pid survived" >&2; kill "$pid"; exit 1; }
    echo "  ok  $mode: TIMEOUT reported in ${took}s, child killed"
done
