#!/usr/bin/env python3
"""Merge the layers' capabilities, questions and presets into the menus bootstrap.sh offers.

Run with the pinned runtime's Python (PyYAML ships with ansible-core, which reads the same YAML 1.1).
Output is JSON on stdout; an error is a message on stderr and a non-zero exit.
"""

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path
from typing import Any

import yaml

SCHEMA = 1
HOME_DIR = re.compile(r"\{\{\s*home_dir\s*\}\}")
HOMEBREW_PREFIX = re.compile(r"\{\{\s*homebrew_prefix\s*\}\}")


def layer_dirs_by_priority(manifest: Path, cache: Path) -> list[Path]:
    """Highest priority first; on a tie the later manifest entry first, as the engine lets it win."""
    layers = (yaml.safe_load(manifest.read_text(encoding="utf-8")) or {}).get("layers") or []
    for layer in layers:
        if not layer.get("name") or not isinstance(layer.get("priority"), int):
            sys.exit(f"{manifest}: every layer needs a name and a numeric priority, got {layer}")
    return [cache / layer["name"] for layer in reversed(sorted(layers, key=lambda layer: layer["priority"]))]


def merge_layer_file(layers: list[Path], filename: str, key: str) -> list[dict[str, Any]]:
    """Entries of `key` from each layer's `filename` (highest priority first), the first to declare an id winning wholesale."""
    merged: dict[str, dict[str, Any]] = {}
    for layer in layers:
        path = layer / filename
        if not path.is_file():
            continue
        try:
            document = yaml.safe_load(path.read_text(encoding="utf-8"))
        except yaml.YAMLError:
            print(f"Layer '{layer.name}' has an invalid {filename} - skipping it.", file=sys.stderr)
            continue
        entries = document.get(key) if isinstance(document, dict) else None
        for entry in entries or []:
            if not isinstance(entry, dict) or not entry.get("id"):
                continue
            merged.setdefault(str(entry["id"]), {**entry, "id": str(entry["id"]), "layer": layer.name})
    return list(merged.values())


def unofferable_ids(layers_script: Path, manifest: Path, cache: Path, platform: str) -> set[str]:
    """Capabilities `tenon-layers capabilities list` marks as not offerable on the platform."""
    listing = subprocess.run(
        ["/bin/bash", str(layers_script), "capabilities", "list",
         "--manifest", str(manifest), "--cache", str(cache), "--platform", platform],
        capture_output=True, text=True, check=False,
    )
    if listing.returncode != 0:
        sys.exit(f"Cannot read the capability registry:\n{listing.stderr}")
    return {c["id"] for c in json.loads(listing.stdout)["capabilities"] if not c["offerable"]}


def is_present(adopt_if_present: str, home: Path, homebrew_prefix: str) -> bool:
    path = HOME_DIR.sub(lambda _: str(home), adopt_if_present)
    path = HOMEBREW_PREFIX.sub(lambda _: homebrew_prefix, path)
    return bool(adopt_if_present) and Path(path).exists()


def find_requires_cycle(requires: dict[str, str]) -> list[str]:
    """The first cycle in an id -> required id map, as [a, b, a]; empty when there is none."""
    for start in requires:
        path: list[str] = []
        node = start
        while node in requires:
            if node in path:
                return path[path.index(node):] + [node]
            path.append(node)
            node = requires[node]
    return []


def fail_on_requires_cycle(capabilities: list[dict[str, Any]]) -> None:
    cycle = find_requires_cycle({c["id"]: c["requires"] for c in capabilities})
    if cycle:
        sys.exit("requires cycle: " + " -> ".join(cycle))


def order_by_requires(capabilities: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """A capability follows the one it requires, so a single forward pass can gate it.

    A requirement no layer declares leaves the row where it is. The caller has ruled out cycles.
    """
    known = {c["id"] for c in capabilities}
    ordered: list[dict[str, Any]] = []
    placed: set[str] = set()

    def place(capability: dict[str, Any]) -> None:
        if capability["id"] in placed:
            return
        placed.add(capability["id"])
        ordered.append(capability)
        for dependent in capabilities:
            if dependent["requires"] == capability["id"]:
                place(dependent)

    for capability in capabilities:
        if not capability["requires"] or capability["requires"] not in known:
            place(capability)
    return ordered


def text(value: Any) -> str:
    if value is None:
        return ""
    return str(value).lower() if isinstance(value, bool) else str(value)


def merged_capabilities(layers: list[Path], hidden: set[str], home: Path, homebrew_prefix: str) -> list[dict[str, Any]]:
    rows = [
        {
            "id": c["id"],
            "desc": text(c.get("desc")),
            "requires": text(c.get("requires")),
            "adopt_if_present": text(c.get("adopt_if_present")),
            "present": is_present(text(c.get("adopt_if_present")), home, homebrew_prefix),
            "layer": c["layer"],
        }
        for c in merge_layer_file(layers, "capabilities.yml", "capabilities")
        if c["id"] not in hidden
    ]
    fail_on_requires_cycle(rows)
    return order_by_requires(rows)


def merged_questions(layers: list[Path], hidden: set[str]) -> list[dict[str, Any]]:
    """An option implying a hidden capability is not offered, and a default on one moves to the first shown."""
    rows = []
    for q in merge_layer_file(layers, "questions.yml", "questions"):
        options = [o for o in q.get("options") or [] if isinstance(o, dict)]
        shown = [text(o.get("value")) for o in options if not hidden & set(o.get("implies") or [])]
        default = text(q.get("default"))
        if default in {text(o.get("value")) for o in options} and default not in shown and shown:
            default = shown[0]
        rows.append({
            "id": q["id"],
            "type": text(q.get("type")),
            "desc": text(q.get("desc")) or q["id"],
            "default": default,
            "options": shown,
            "validate": text(q.get("validate")),
            "layer": q["layer"],
        })
    return rows


def merged_presets(layers: list[Path], hidden: set[str]) -> tuple[list[dict[str, Any]], list[str]]:
    """Presets without the capabilities the platform cannot offer, and the ids that were left out."""
    rows = []
    dropped: set[str] = set()
    for p in merge_layer_file(layers, "presets.yml", "presets"):
        capabilities = [text(c) for c in p.get("capabilities") or []]
        dropped |= hidden & set(capabilities)
        rows.append({
            "id": p["id"],
            "desc": text(p.get("desc")) or p["id"],
            "capabilities": [c for c in capabilities if c not in hidden],
            "answers": {text(k): text(v) for k, v in (p.get("answers") or {}).items()},
            "layer": p["layer"],
        })
    return rows, sorted(dropped)


def merged(args: argparse.Namespace) -> dict[str, Any]:
    layers = layer_dirs_by_priority(args.manifest, args.cache)
    if not layers:
        return {"schema": SCHEMA, "capabilities": [], "questions": [], "presets": [], "presets_dropped": []}
    hidden = unofferable_ids(args.layers_script, args.manifest, args.cache, args.platform)
    presets, presets_dropped = merged_presets(layers, hidden)
    return {
        "schema": SCHEMA,
        "capabilities": merged_capabilities(layers, hidden, Path.home(), args.homebrew_prefix),
        "questions": merged_questions(layers, hidden),
        "presets": presets,
        "presets_dropped": presets_dropped,
    }


def cycles(args: argparse.Namespace) -> None:
    """Fail on a `requires` cycle in the capabilities of every layer, offerable on any platform or not."""
    capabilities = [
        {"id": c["id"], "requires": text(c.get("requires"))}
        for c in merge_layer_file(list(reversed(args.layers)), "capabilities.yml", "capabilities")
    ]
    fail_on_requires_cycle(capabilities)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    merge = commands.add_parser("merged", help="the merged capabilities, questions and presets, as bootstrap.sh offers them")
    merge.add_argument("--manifest", type=Path, required=True)
    merge.add_argument("--cache", type=Path, required=True)
    merge.add_argument("--platform", required=True)
    merge.add_argument("--homebrew-prefix", required=True)
    merge.add_argument("--layers-script", type=Path, required=True)
    merge.set_defaults(run=lambda args: print(json.dumps(merged(args))))
    check = commands.add_parser("cycles", help="fail on a requires cycle; layer directories in ascending priority, the last winning")
    check.add_argument("layers", type=Path, nargs="+")
    check.set_defaults(run=cycles)
    args = parser.parse_args()
    args.run(args)


if __name__ == "__main__":
    main()
