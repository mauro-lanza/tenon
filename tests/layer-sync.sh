#!/bin/bash
# The play syncs the layer cache itself, with the helper it ships, before it resolves. Needs ansible-playbook, git and yq.
# Nothing outside the scratch directory is touched.
set -euo pipefail
cd "$(dirname "$0")/.."

T="$(mktemp -d)"
trap 'rm -rf -- "$T"' EXIT
fail() { echo "ERROR: $*" >&2; exit 1; }

git init -q -b main "$T/src"
commit() { git -C "$T/src" add -A && git -C "$T/src" -c user.email=t@t -c user.name=t commit -qm "$1"; }
printf 'name: lay\nschema_version: 3\n' > "$T/src/layer.yml"
commit old
git clone -q --bare "$T/src" "$T/lay.git"
mkdir -p "$T/cache"
git clone -q --depth 1 "file://$T/lay.git" "$T/cache/lay"
printf 'name: lay\nschema_version: 4\n' > "$T/src/layer.yml"
commit new
git -C "$T/src" push -q "$T/lay.git" main

printf -- '---\nlayers:\n  - {name: lay, repo: "%s"}\n' "$T/lay.git" > "$T/machine.yml"
play() {
    ANSIBLE_ROLES_PATH="$PWD/roles" ansible-playbook tests/layer-sync.yml -e tenon_machine_file="$T/machine.yml" -e tenon_layer_cache="$T/cache" \
        -e "{\"tenon_sync_layers\": $1}" "${@:2}" 2>&1
}

echo "==> a cache left at an older layer state converges in one play run"
rc=0; out="$(play false)" || rc=$?
[[ "$rc" != 0 && "$out" == *"requires schema_version 3"* ]] || fail "the stale cache did not fail without the sync: rc=$rc $out"
out="$(play true)" || fail "the play did not converge on a stale cache: $out"
[[ "$(yq -r '.schema_version' "$T/cache/lay/layer.yml")" == 4 ]] || fail "the cache was not synced"
echo "  ok  stale cache fails unsynced and converges with the in-play sync"

echo "==> --check and narrowed runs sync first"
git -C "$T/cache/lay" reset -q --hard HEAD
printf 'name: lay\nschema_version: 4\nmarker: 1\n' > "$T/src/layer.yml"
commit marker
git -C "$T/src" push -q "$T/lay.git" main
out="$(play true --check --tags nothing)" || fail "the --check narrowed play failed: $out"
[[ "$(yq -r '.marker' "$T/cache/lay/layer.yml")" == 1 ]] || fail "--check --tags did not sync the cache"
echo "  ok  --check --tags still syncs"

echo "==> a failing sync warns and the run continues on the cache"
printf -- '---\nlayers:\n  - {name: lay, repo: "%s"}\n' "$T/missing.git" > "$T/machine.yml"
out="$(play true)" || fail "an unreachable remote stopped the run: $out"
[[ "$out" == *"WARN: layer sync failed; continuing with cached content"* ]] || fail "no visible warning: $out"
echo "  ok  failed sync warns and continues"

echo "==> a failing sync with nothing cached stops the play"
rm -rf -- "$T/cache"
rc=0; out="$(play true)" || rc=$?
[[ "$rc" != 0 && "$out" == *"layer sync failed and no layer is cached"* ]] || fail "the empty cache did not stop the play: rc=$rc $out"
echo "  ok  failed sync on a first run fails"
