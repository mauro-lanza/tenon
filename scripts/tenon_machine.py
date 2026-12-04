#!/usr/bin/env python3
"""Read and write machine.yml, ask the setup questions, and merge the layers' capabilities, questions and presets.

Run with the pinned runtime's Python (PyYAML ships with ansible-core, which reads the same YAML 1.1).
Output is JSON on stdout; an error is a message on stderr and a non-zero exit (64 for a bad argument or value).
"""

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass, replace
from pathlib import Path
from typing import Any, NoReturn

import yaml

SCHEMA = 1
EXIT_USAGE = 64
EXIT_BUSY = 75
PLATFORM_DIR = Path(os.environ.get("TENON_PLATFORM_DIR") or Path(__file__).resolve().parent.parent / "roles/core/vars/platform")
HOME_DIR = re.compile(r"\{\{\s*home_dir\s*\}\}")
HOMEBREW_PREFIX = re.compile(r"\{\{\s*homebrew_prefix\s*\}\}")
TEMPLATED = re.compile(r"\{\{.*\}\}")
LAYER_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
LAYER_REF = re.compile(r"[A-Za-z0-9][A-Za-z0-9._/-]*")
LAYER_KEYS = ("name", "repo", "priority", "ref")
MACHINE_KEYS = ("layers", "answers", "selected_capabilities")
PLAIN_KEY = re.compile(r"[A-Za-z][A-Za-z0-9._-]*")
YAML_WORDS = {"y", "n", "yes", "no", "on", "off", "true", "false", "null"}
# Intentionally not bootstrap.sh's old dated header: a fixed text keeps a rewrite of an unchanged declaration a no-op.
HEADER = """---
# This machine's declaration, written by tenon. Change it with `tenon layers`, `tenon answer` and `tenon capabilities`.

# Content layers, in merge-priority order (higher wins on conflicts).
"""
ANSWERS_HEADER = """
# Answers to the layers' questions. The engine turns each into play-scope
# vars via the question's set_var / the chosen option's set payload.
"""
SELECTED_HEADER = """
# Selection tokens. Packages, config, and gating are derived from the
# merged capability registry (the layers' capabilities) at apply time.
"""


class MachineError(Exception):
    def __init__(self, message: str, code: int = 1):
        super().__init__(message)
        self.code = code


@dataclass(frozen=True)
class Layer:
    name: str
    repo: str
    priority: int
    ref: str = ""


@dataclass(frozen=True)
class Machine:
    layers: tuple[Layer, ...]
    answers: dict[str, str]
    selected_capabilities: tuple[str, ...]


def check_layer_name(name: str, code: int) -> None:
    if not LAYER_NAME.fullmatch(name):
        raise MachineError(f"Layer name '{name}' is invalid — use letters, digits, '.', '_', '-' (must not start with '.' or '-')", code)
    if ".." in name:
        raise MachineError(f"Layer name '{name}' must not contain '..'", code)


def check_layer(layer: Layer, code: int) -> None:
    """The one definition of a valid layer entry, failing with `code`; the name becomes a path segment and repo and ref reach `git`."""
    check_layer_name(layer.name, code)
    if not layer.repo:
        raise MachineError(f"Layer '{layer.name}' is missing repo", code)
    if layer.repo.startswith("-"):
        raise MachineError(f"Layer '{layer.name}' repo must not start with '-'", code)
    if layer.priority < 0:
        raise MachineError(f"Layer '{layer.name}' priority must be a whole number of 0 or more", code)
    if layer.ref and not LAYER_REF.fullmatch(layer.ref):
        raise MachineError(f"Layer '{layer.name}' ref '{layer.ref}' is invalid — use a tag, branch or commit sha", code)


def parse_layer(entry: Any, index: int, path: Path) -> Layer:
    if not isinstance(entry, dict):
        raise MachineError(f"{path}: layer entry {index} is not a mapping")
    for key in entry:
        if key not in LAYER_KEYS:
            raise MachineError(f"{path}: layer entry {index} has unknown key '{key}' (allowed: {', '.join(LAYER_KEYS)}). Remove it from {path}.")
    name = entry.get("name")
    if not isinstance(name, str) or not name:
        raise MachineError(f"Layer entry {index} is missing name")
    priority = entry.get("priority")
    if isinstance(priority, str) and re.fullmatch(r"[0-9]+", priority):
        priority = int(priority)
    if isinstance(priority, bool) or not isinstance(priority, int):
        raise MachineError(f"Layer '{name}' priority must be a whole number of 0 or more")
    repo, ref = entry.get("repo") or "", entry.get("ref") or ""
    if isinstance(ref, (int, float)) and not isinstance(ref, bool):
        ref = str(ref)
    if not isinstance(repo, str):
        raise MachineError(f"Layer '{name}' is missing repo")
    if not isinstance(ref, str):
        raise MachineError(f"Layer '{name}' ref '{ref}' is invalid — use a tag, branch or commit sha")
    layer = Layer(name, repo, priority, ref)
    check_layer(layer, 1)
    return layer


def load_machine(path: Path) -> Machine:
    """machine.yml as a value; a missing file is an empty declaration."""
    if not path.exists():
        return Machine((), {}, ())
    try:
        document = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
    except yaml.YAMLError as error:
        raise MachineError(f"{path} is not valid YAML: {error}") from error
    if not isinstance(document, dict):
        raise MachineError(f"{path}: expected a mapping at the top level")
    for key in document:
        if key not in MACHINE_KEYS:
            raise MachineError(f"{path}: unknown key '{key}' (machine.yml holds only {', '.join(MACHINE_KEYS)}). Remove it from {path}.")
    layers, answers, selected = document.get("layers") or [], document.get("answers") or {}, document.get("selected_capabilities") or []
    if not isinstance(layers, list) or not isinstance(selected, list) or not isinstance(answers, dict):
        raise MachineError(f"{path}: layers and selected_capabilities must be lists, answers a mapping")
    parsed = tuple(parse_layer(entry, index, path) for index, entry in enumerate(layers))
    names = [layer.name for layer in parsed]
    for name in names:
        if names.count(name) > 1:
            raise MachineError(f"Duplicate layer name in manifest: {name}")
    return Machine(parsed, {str(k): text(v) for k, v in answers.items()}, tuple(str(c) for c in selected))


def quoted(value: str) -> str:
    if any(ord(c) < 32 or ord(c) == 127 for c in value):
        raise MachineError(f"{value!r} contains a control character", EXIT_USAGE)
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def answer_key(key: str) -> str:
    return key if PLAIN_KEY.fullmatch(key) and key.lower() not in YAML_WORDS else quoted(key)


def machine_model(machine: Machine) -> dict[str, Any]:
    return {
        "layers": [{"name": l.name, "repo": l.repo, "priority": l.priority, **({"ref": l.ref} if l.ref else {})} for l in machine.layers],
        "answers": dict(machine.answers),
        "selected_capabilities": list(machine.selected_capabilities),
    }


def emit_machine(machine: Machine) -> str:
    """The canonical text of machine.yml, which `load_machine` and this function round-trip byte for byte."""
    lines = [HEADER]
    if machine.layers:
        lines.append("layers:\n")
        for layer in machine.layers:
            lines += [f"  - name: {quoted(layer.name)}\n", f"    repo: {quoted(layer.repo)}\n", f"    priority: {layer.priority}\n"]
            if layer.ref:
                lines.append(f"    ref: {quoted(layer.ref)}\n")
    else:
        lines.append("layers: []\n")
    lines.append(ANSWERS_HEADER)
    if machine.answers:
        lines.append("answers:\n")
        lines += [f"  {answer_key(key)}: {quoted(value)}\n" for key, value in machine.answers.items()]
    else:
        lines.append("answers: {}\n")
    lines.append(SELECTED_HEADER)
    if machine.selected_capabilities:
        lines.append("selected_capabilities:\n")
        lines += [f"  - {quoted(capability)}\n" for capability in machine.selected_capabilities]
    else:
        lines.append("selected_capabilities: []\n")
    return "".join(lines)


def write_machine(path: Path, machine: Machine) -> None:
    """Replace machine.yml atomically with mode 0600, after checking the text parses back to the same data.

    A symlinked machine.yml is written through: the temp file lives in the target's directory and the link survives.
    """
    content = emit_machine(machine)
    try:
        parsed = yaml.safe_load(content)
    except yaml.YAMLError as error:
        raise MachineError(f"cannot write {path}: the declaration is not representable as YAML ({error})", EXIT_USAGE) from error
    if parsed != machine_model(machine):
        raise MachineError(f"cannot write {path}: the text does not parse back to the same declaration", EXIT_USAGE)
    target = path.resolve()
    target.parent.mkdir(parents=True, exist_ok=True)
    handle, scratch = tempfile.mkstemp(dir=target.parent, prefix=f".{target.name}.")
    try:
        with os.fdopen(handle, "w", encoding="utf-8") as scratch_file:
            scratch_file.write(content)
            scratch_file.flush()
            os.fsync(scratch_file.fileno())
        os.replace(scratch, target)
    except BaseException:
        Path(scratch).unlink(missing_ok=True)
        raise


def layer_dirs_by_priority(manifest: Path, cache: Path) -> list[Path]:
    """Highest priority first; on a tie the later manifest entry first, as the engine lets it win."""
    layers = load_machine(manifest).layers
    return [cache / layer.name for layer in reversed(sorted(layers, key=lambda layer: layer.priority))]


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


def layers_script_env() -> dict[str, str]:
    """The environment tenon-layers needs to find this runtime and this module."""
    return {**os.environ, "TENON_RUNTIME_PY": sys.executable, "TENON_MACHINE_MODULE": str(Path(__file__).resolve())}


def platform_managers() -> dict[str, set[str]]:
    """Each platform's package managers, from its profile."""
    if not PLATFORM_DIR.is_dir():
        raise MachineError(f"the platform profiles are missing at {PLATFORM_DIR}; run `tenon apply --tags cli`")
    return {
        profile.stem: set(yaml.safe_load(profile.read_text(encoding="utf-8"))["tenon_platform"]["package_managers"])
        for profile in sorted(PLATFORM_DIR.glob("*.yml"))
    }


def check_capability_shape(capability: dict[str, Any]) -> None:
    """`requires` is one id and `platforms` a list; anything else would be matched or derived wrongly, so it is refused where it enters."""
    for field, kind, wanted in (("requires", str, "an id"), ("platforms", list, "a list")):
        value = capability.get(field)
        if value is not None and not isinstance(value, kind):
            raise MachineError(f"Layer '{capability['layer']}' capability '{capability['id']}': {field} must be {wanted}, got {value!r}")


def capability_platforms(capability: dict[str, Any], managers: dict[str, set[str]]) -> list[str]:
    """A declared `platforms:`, else those whose managers its packages use, plus every platform for extensions and each config entry's platform; none of these means all."""
    declared = capability.get("platforms")
    if isinstance(declared, list):
        return declared
    packages = capability.get("packages")
    used = set(packages) if isinstance(packages, dict) else set()
    found = {platform for platform, owned in managers.items() if used & owned}
    if capability.get("extensions"):
        found |= set(managers)
    config = capability.get("config")
    if isinstance(config, list):
        found |= {entry["platform"] for entry in config if isinstance(entry, dict) and isinstance(entry.get("platform"), str)}
    return sorted(found) or sorted(managers)


def narrow_by_requires(platforms: dict[str, list[str]], requires: dict[str, Any]) -> dict[str, list[str]]:
    """Drop a platform from a capability when what it requires is declared and lacks it, until nothing changes."""
    while True:
        narrowed = {
            id_: [p for p in listed if requires[id_] is None or requires[id_] not in platforms or p in platforms[requires[id_]]]
            for id_, listed in platforms.items()
        }
        if narrowed == platforms:
            return narrowed
        platforms = narrowed


def capability_registry(manifest: Path, cache: Path, platform: str, homebrew_prefix: str) -> list[dict[str, Any]]:
    """The merged capabilities, highest-priority layer winning each id, sorted by id, with where each is offerable and whether it is selected or adopted."""
    managers = platform_managers()
    if platform not in managers:
        raise MachineError(f"Unknown platform: {platform} (expected one of: {' '.join(managers)})")
    machine = load_machine(manifest)
    declared = merge_layer_file(layer_dirs_by_priority(manifest, cache), "capabilities.yml", "capabilities")
    for c in declared:
        check_capability_shape(c)
    platforms = narrow_by_requires(
        {c["id"]: capability_platforms(c, managers) for c in declared},
        {c["id"]: c.get("requires") for c in declared},
    )
    rows = []
    for c in sorted(declared, key=lambda c: c["id"]):
        selected = c["id"] in machine.selected_capabilities
        row: dict[str, Any] = {"id": c["id"], "desc": c.get("desc"), "layer": c["layer"]}
        if c.get("requires") is not None:
            row["requires"] = c["requires"]
        if c.get("packages") is not None:
            row["packages"] = c["packages"]
        rows.append({
            **row,
            "platforms": platforms[c["id"]],
            "selected": selected,
            "active": selected or is_present(text(c.get("adopt_if_present")), Path.home(), homebrew_prefix),
            "offerable": platform in platforms[c["id"]],
        })
    return rows


def registry(args: argparse.Namespace) -> None:
    if not args.manifest.is_file():
        raise MachineError(f"Layer manifest does not exist: {args.manifest}")
    if not args.cache.is_dir():
        raise MachineError(f"No layer cache at: {args.cache}; run `tenon layers sync`")
    print(json.dumps({"schema": SCHEMA, "capabilities": capability_registry(args.manifest, args.cache, args.platform, args.homebrew_prefix)}))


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
    hidden = {c["id"] for c in capability_registry(args.manifest, args.cache, args.platform, args.homebrew_prefix) if not c["offerable"]}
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


def declared_ids(layer: Path) -> tuple[set[str], set[str]]:
    """Ids a layer's questions.yml and capabilities.yml declare, on any platform; an unreadable file is an error, never an empty one."""
    found = []
    for filename, key in (("questions.yml", "questions"), ("capabilities.yml", "capabilities")):
        path = layer / filename
        ids: set[str] = set()
        if path.is_file():
            try:
                document = yaml.safe_load(path.read_text(encoding="utf-8"))
            except yaml.YAMLError as error:
                raise MachineError(f"{path} is not valid YAML, so removal cannot tell what stays declared; nothing was changed: {error}") from error
            if document is not None and not isinstance(document, dict):
                raise MachineError(f"{path} has no '{key}' list, so removal cannot tell what stays declared; nothing was changed")
            entries = (document or {}).get(key)
            if not isinstance(entries or [], list):
                raise MachineError(f"{path} has no '{key}' list, so removal cannot tell what stays declared; nothing was changed")
            ids = {str(entry["id"]) for entry in entries or [] if isinstance(entry, dict) and entry.get("id")}
        found.append(ids)
    return found[0], found[1]


def layer_row(layer: Layer) -> dict[str, Any]:
    return {"name": layer.name, "repo": layer.repo, "priority": layer.priority, "ref": layer.ref or None}


def report(args: argparse.Namespace, payload: dict[str, Any], summary: str) -> None:
    print(json.dumps({"schema": SCHEMA, **payload}) if args.json else summary)


def find_layer(machine: Machine, name: str) -> Layer:
    for layer in machine.layers:
        if layer.name == name:
            return layer
    raise MachineError(f"No layer named '{name}' in the manifest", EXIT_USAGE)


def sync_layer(args: argparse.Namespace, layer: Layer) -> None:
    """Sync one layer through tenon-layers, which also checks its layer.yml; raises with the reason on failure."""
    with tempfile.TemporaryDirectory() as scratch:
        single = Path(scratch) / "manifest.yml"
        write_machine(single, Machine((layer,), {}, ()))
        result = subprocess.run(
            ["/bin/bash", str(args.layers_script), "sync", "--manifest", str(single), "--cache", str(args.cache),
             "--schema-version", str(args.schema_version)],
            capture_output=True, text=True, check=False, env=layers_script_env(),
        )
    if result.returncode != 0:
        reason = (result.stderr.strip().splitlines() or ["tenon-layers sync failed"])[-1].removeprefix("ERROR: ")
        raise MachineError(reason)


def layers_list(args: argparse.Namespace) -> None:
    rows = [{**layer_row(layer), "synced": (args.cache / layer.name / ".git").is_dir()}
            for layer in sorted(load_machine(args.manifest).layers, key=lambda layer: layer.priority)]
    summary = "\n".join(f"{r['name']} (priority {r['priority']}{', ref ' + r['ref'] if r['ref'] else ''}) -> {r['repo']}" for r in rows)
    report(args, {"layers": rows}, summary or "No layers.")


def layers_add(args: argparse.Namespace) -> None:
    machine = load_machine(args.manifest)
    if any(layer.name == args.name for layer in machine.layers):
        raise MachineError(f"Layer '{args.name}' is already in the manifest", EXIT_USAGE)
    priority = args.priority if args.priority is not None else max((layer.priority for layer in machine.layers), default=0) + 10
    layer = Layer(args.name, args.repo, priority, args.ref or "")
    check_layer(layer, EXIT_USAGE)
    try:
        sync_layer(args, layer)
    except MachineError:
        shutil.rmtree(args.cache / layer.name, ignore_errors=True)
        raise
    write_machine(args.manifest, replace(machine, layers=machine.layers + (layer,)))
    report(args, {"layer": {**layer_row(layer), "synced": True}}, f"Added layer '{layer.name}' (priority {layer.priority}).")


def layers_pin(args: argparse.Namespace) -> None:
    if args.unpin == (args.ref is not None):
        raise MachineError("give either a REF or --unpin", EXIT_USAGE)
    machine = load_machine(args.manifest)
    current = find_layer(machine, args.name)
    pinned = replace(current, ref=args.ref or "")
    check_layer(pinned, EXIT_USAGE)
    try:
        sync_layer(args, pinned)
    except MachineError as error:
        try:
            sync_layer(args, current)
        except MachineError:
            raise MachineError(f"{error}; the previous ref could not be restored, run `tenon layers sync`") from error
        raise
    write_machine(args.manifest, replace(machine, layers=tuple(pinned if layer.name == pinned.name else layer for layer in machine.layers)))
    report(args, {"layer": {**layer_row(pinned), "synced": True}},
           f"Layer '{pinned.name}' pinned to {pinned.ref}." if pinned.ref else f"Layer '{pinned.name}' follows its branch.")


def layers_remove(args: argparse.Namespace) -> None:
    machine = load_machine(args.manifest)
    removed = find_layer(machine, args.name)
    remaining = tuple(layer for layer in machine.layers if layer != removed)
    unsynced = [layer.name for layer in remaining if not (args.cache / layer.name).is_dir()]
    if unsynced:
        raise MachineError(f"Layer(s) {', '.join(unsynced)} are not synced; run `tenon layers sync` so removal can tell what stays declared")
    still_declared = [set(), set()]
    for layer in remaining:
        for kept, ids in zip(still_declared, declared_ids(args.cache / layer.name)):
            kept |= ids
    removed_questions = {q["id"] for q in merge_layer_file([args.cache / removed.name], "questions.yml", "questions")}
    removed_capabilities = {c["id"] for c in merge_layer_file([args.cache / removed.name], "capabilities.yml", "capabilities")}
    gone_questions, gone_capabilities = removed_questions - still_declared[0], removed_capabilities - still_declared[1]
    pruned_answers = [key for key in machine.answers if key in gone_questions]
    pruned_capabilities = [capability for capability in machine.selected_capabilities if capability in gone_capabilities]
    write_machine(args.manifest, Machine(
        remaining,
        {key: value for key, value in machine.answers.items() if key not in gone_questions},
        tuple(capability for capability in machine.selected_capabilities if capability not in gone_capabilities),
    ))
    cache_dir = args.cache / removed.name
    cache_deleted = cache_dir.is_dir()
    if cache_deleted:
        shutil.rmtree(cache_dir)
    report(args, {"removed": removed.name, "cache_deleted": cache_deleted,
                  "pruned": {"answers": pruned_answers, "capabilities": pruned_capabilities}},
           f"Removed layer '{removed.name}'; pruned {len(pruned_answers)} answer(s) and {len(pruned_capabilities)} selection(s).")


def questions(args: argparse.Namespace) -> None:
    answers = load_machine(args.manifest).answers
    rows = [{**q, "answer": answers.get(q["id"])} for q in merged(args)["questions"]]
    report(args, {"questions": rows}, "\n".join(f"{r['id']} [{r['type']}] = {r['answer'] if r['answer'] is not None else r['default'] + ' (default)'}" for r in rows) or "No questions.")


def presets(args: argparse.Namespace) -> None:
    menus = merged(args)
    report(args, {"presets": menus["presets"], "dropped": menus["presets_dropped"]},
           "\n".join(f"{p['id']}: {p['desc']}" for p in menus["presets"]) or "No presets.")


def check_answer(question: dict[str, Any], value: str) -> None:
    """Stricter than apply: apply never checks a bool's value, and a select's options here exclude those implying a capability this platform cannot offer."""
    kind, key = question["type"], question["id"]
    if kind == "select" and value not in question["options"]:
        raise MachineError(f"'{value}' is not one of the options for '{key}': {', '.join(question['options'])}", EXIT_USAGE)
    if kind == "bool" and value not in ("true", "false"):
        raise MachineError(f"'{key}' takes true or false, got '{value}'", EXIT_USAGE)
    pattern = question["validate"]
    if kind in ("text", "path") and pattern and not TEMPLATED.search(value):
        try:
            matches = re.match(pattern, value)
        except re.error as error:
            raise MachineError(f"the pattern of question '{key}' is not a valid regex: {error}") from error
        if not matches:
            raise MachineError(f"'{value}' does not match the pattern its layer declares for '{key}' ({pattern})", EXIT_USAGE)


def answer(args: argparse.Namespace) -> None:
    declared = {q["id"]: q for q in merged(args)["questions"]}
    if args.key not in declared:
        raise MachineError(f"No layer declares a question '{args.key}'", EXIT_USAGE)
    check_answer(declared[args.key], args.value)
    machine = load_machine(args.manifest)
    write_machine(args.manifest, replace(machine, answers={**machine.answers, args.key: args.value}))
    report(args, {"id": args.key, "value": args.value}, f"{args.key} = {args.value}")


def change_selection(args: argparse.Namespace, add: bool) -> None:
    machine = load_machine(args.manifest)
    ids = list(dict.fromkeys(args.ids))
    current = machine.selected_capabilities
    selected = current + tuple(i for i in ids if i not in current) if add else tuple(c for c in current if c not in ids)
    write_machine(args.manifest, replace(machine, selected_capabilities=selected))


def validate(args: argparse.Namespace) -> None:
    """Fail unless every layer entry of the manifest is valid; the check tenon-layers sync runs before touching git."""
    load_machine(args.manifest)


@dataclass(frozen=True)
class SetupPlan:
    answers: dict[str, str]
    selected_capabilities: tuple[str, ...]
    dropped: tuple[str, ...]


def has_terminal() -> bool:
    return sys.stdin.isatty()


def ask(prompt: str) -> str:
    try:
        return input(prompt)
    except EOFError as error:
        raise MachineError("input ended before setup finished") from error


def notify(kind: str, message: str, stream: Any = None) -> None:
    stream = stream or sys.stdout
    glyph, color = {"info": ("▶", "36"), "ok": ("✓", "32"), "warn": ("⚠", "1;33")}[kind]
    print(f"\033[{color}m{glyph}\033[0m {message}" if stream.isatty() else f"{glyph} {message}", file=stream)


def ask_yes_no(prompt: str, default: bool) -> bool:
    reply = ask(f"{prompt} [{'Y/n' if default else 'y/N'}]: ") or ("y" if default else "n")
    return reply[0] in "Yy"


def ask_select(prompt: str, default: str, options: list[str]) -> str:
    if not options:
        return default
    print(f"  {prompt}:")
    for number, option in enumerate(options, 1):
        print(f"    {'*' if option == default else ' '} {number}) {option}")
    while True:
        reply = ask(f"    Choice [{default}]: ")
        if not reply:
            return default
        if re.fullmatch(r"[0-9]+", reply):
            if 1 <= int(reply) <= len(options):
                return options[int(reply) - 1]
        elif reply in options:
            return reply
        print("    Not one of the offered options.", file=sys.stderr)


def ask_text(prompt: str, default: str, validate_pattern: str) -> str:
    """Free text; the layer that declares the question owns the pattern. A templated reply is not checked: the engine renders it, and the pattern would reject the braces."""
    while True:
        reply = ask(f"  {prompt} [{default}]: ") or default
        if not validate_pattern or TEMPLATED.search(reply):
            return reply
        try:
            matches = re.match(validate_pattern, reply)
        except re.error as error:
            raise MachineError(f"the pattern for '{prompt}' is not a valid regex: {error}") from error
        if matches:
            return reply
        notify("warn", f"  '{reply}' does not match the expected format ({validate_pattern})", sys.stderr)


def ask_nonempty(prompt: str, label: str) -> str:
    while True:
        reply = ask(prompt)
        if reply:
            return reply
        notify("warn", f"  {label} cannot be empty")


def ask_layer(taken: list[Layer]) -> Layer:
    default_priority = (len(taken) + 1) * 10
    while True:
        name = ask_nonempty("  Layer name (e.g. public, personal, work): ", "Name")
        repo = ask_nonempty("  Git repo URL (SSH; 'github.com:owner/repo' is completed to git@): ", "Repo URL")
        priority = ask(f"  Priority (higher wins on scalar conflicts) [{default_priority}]: ") or str(default_priority)
        try:
            if not re.fullmatch(r"[0-9]+", priority):
                raise MachineError("priority must be a whole number of 0 or more")
            layer = Layer(name, repo, int(priority))
            check_layer(layer, 1)
            if any(other.name == name for other in taken):
                raise MachineError(f"Layer '{name}' is already defined")
        except MachineError as error:
            notify("warn", f"  {error}")
            continue
        return layer


def show_layers(machine: Machine) -> None:
    for layer in sorted(machine.layers, key=lambda layer: layer.priority):
        print(f"    • {layer.name} (priority {layer.priority}) → {layer.repo}")
    if not machine.layers:
        print("    (none)")


def setup_layers(args: argparse.Namespace) -> None:
    """The first-run layer prompts: keep the layers on disk, or replace them, leaving answers and selections alone."""
    machine = load_machine(args.manifest)
    if args.answers is not None:
        if not machine.layers:
            raise MachineError(f"--answers needs an existing layer manifest at {args.manifest}. Run bootstrap.sh once interactively to configure layers.")
        notify("ok", f"Using existing layer manifest ({args.manifest})")
        return
    if not has_terminal():
        raise MachineError("tenon setup --stage layers needs a terminal; pass --answers FILE to keep the layers on disk", EXIT_USAGE)
    print()
    notify("info", "Content layers — pluggable repos that supply capabilities, vars, and files.")
    print("  Current manifest:")
    show_layers(machine)
    print()
    if machine.layers and not ask_yes_no("Reconfigure layers?", False):
        notify("ok", "Keeping existing layer manifest")
        return
    layers: list[Layer] = []
    while ask_yes_no("Add another layer?" if layers else "Add a content layer?", not layers):
        layers.append(ask_layer(layers))
    pins = {layer.name: layer.ref for layer in machine.layers}
    updated = replace(machine, layers=tuple(replace(layer, ref=pins.get(layer.name, "")) for layer in layers))
    if args.plan_out is None:
        write_machine(args.manifest, updated)
        verb = "Wrote"
    else:
        args.plan_out.write_text(json.dumps({"stage": "layers", "digest": machine_digest(args.manifest),
                                             "layers": [layer_row(layer) for layer in updated.layers]}), encoding="utf-8")
        verb = "Will write"
    if layers:
        notify("ok", f"{verb} layer manifest ({len(layers)} layer(s)) to {args.manifest}")
    else:
        notify("warn", "No layers defined — orchestrator will run on safe empty defaults.")
    print()
    notify("info", "Active layers:")
    show_layers(updated)


def describe_menus(args: argparse.Namespace, menus: dict[str, Any]) -> None:
    if not args.manifest.exists():
        notify("warn", "No layer manifest — no capabilities offered.")
        return
    if menus["capabilities"]:
        notify("ok", f"Capabilities: {len(menus['capabilities'])} optional item(s) across layers")
    else:
        notify("warn", "No capabilities declared by any layer — no optional tools to offer.")
    if menus["questions"]:
        notify("ok", f"Questions: {len(menus['questions'])} decision(s) across layers")
    if menus["presets_dropped"]:
        notify("info", f"Presets leave out what {args.platform} cannot offer: {' '.join(menus['presets_dropped'])}")


def choose_preset(presets: list[dict[str, Any]], has_prior: bool) -> dict[str, Any] | None:
    """A preset is a prefill only: it seeds the prompts and is never recorded."""
    if not presets:
        return None
    print()
    notify("info", "Presets — a starting point you can then review:")
    for number, preset in enumerate(presets, 1):
        print(f"    {number}) {preset['desc']}")
    custom = len(presets) + 1
    print(f"    {custom}) Custom — start from {'your previous answers' if has_prior else 'the defaults'}")
    print()
    while True:
        reply = ask(f"  Preset [{custom}]: ") or str(custom)
        if re.fullmatch(r"[0-9]+", reply) and 1 <= int(reply) <= custom:
            return presets[int(reply) - 1] if int(reply) < custom else None
        print("    Not one of the offered options.", file=sys.stderr)


def gather_answers(questions: list[dict[str, Any]], prior: dict[str, str], preset: dict[str, Any] | None, review: bool, talk: bool) -> dict[str, str]:
    """Precedence for a starting value: the layer's default, then this machine's prior answer, then the preset's."""
    if not questions:
        return {}
    if talk:
        print()
        notify("info", "Setup decisions — press Enter to accept the shown default:")
        print()
    answers: dict[str, str] = {}
    for question in questions:
        default = prior.get(question["id"]) or question["default"]
        default = (preset["answers"].get(question["id"]) if preset else None) or default
        if not review:
            answers[question["id"]] = default
        elif question["type"] == "select":
            answers[question["id"]] = ask_select(question["desc"], default, question["options"])
        elif question["type"] == "bool":
            answers[question["id"]] = "true" if ask_yes_no(f"  {question['desc']}?", default == "true") else "false"
        else:
            answers[question["id"]] = ask_text(question["desc"], default, question["validate"])
    return answers


def gather_capabilities(capabilities: list[dict[str, Any]], prior: tuple[str, ...], preset: dict[str, Any] | None, review: bool, talk: bool, has_prior: bool) -> tuple[str, ...]:
    """A capability is offered once what it requires is selected earlier in this run or already present; a preset's list replaces the prior selection."""
    if not capabilities:
        return ()
    if talk:
        print()
        if has_prior:
            notify("info", "Optional tools — your previous answers are pre-filled (press Enter to keep):")
        else:
            notify("info", "Optional tools — answer y/n for each:")
            print("  (Press Enter to skip = no)")
        print()
    present = {capability["id"]: capability["present"] for capability in capabilities}
    satisfied: set[str] = set()
    selected: list[str] = []
    for capability in capabilities:
        required = capability["requires"]
        if required and required not in satisfied:
            if not present.get(required):
                continue
            satisfied.add(required)
        default = capability["id"] in (preset["capabilities"] if preset else prior)
        if (default if not review else ask_yes_no(f"  Enable {capability['desc']}?", default)):
            selected.append(capability["id"])
            satisfied.add(capability["id"])
    return tuple(selected)


def plan_from_file(path: Path, declared: set[str], talk: bool) -> SetupPlan:
    """A partial file is valid: unanswered questions keep their layer default at apply and an empty file selects nothing."""
    try:
        document = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
    except (OSError, yaml.YAMLError) as error:
        raise MachineError(f"Answers file is not valid YAML: {path}") from error
    given = document.get("answers") or {} if isinstance(document, dict) else None
    if not isinstance(given, dict):
        raise MachineError(f"Answers file is not valid YAML: {path}")
    answers = {str(key): text(value) for key, value in given.items()}
    selected = tuple(str(capability) for capability in document.get("selected_capabilities") or [])
    if talk:
        notify("ok", f"Answers loaded from {path} ({len(answers)} answer(s), {len(selected)} capability selection(s))")
    return SetupPlan({k: v for k, v in answers.items() if k in declared}, selected, tuple(k for k in answers if k not in declared))


def plan_setup(args: argparse.Namespace) -> SetupPlan:
    machine = load_machine(args.manifest)
    menus = merged(args)
    talk = not args.json
    if talk:
        describe_menus(args, menus)
    if args.answers is not None:
        return plan_from_file(args.answers, {q["id"] for q in menus["questions"]}, talk)
    has_prior = bool(machine.answers or machine.selected_capabilities)
    interactive = talk
    preset, review = None, interactive
    if args.preset is not None:
        preset = next((p for p in menus["presets"] if p["id"] == args.preset), None)
        if preset is None:
            raise MachineError(f"No layer declares a preset '{args.preset}'", EXIT_USAGE)
        if interactive:
            notify("ok", f"Preset '{preset['id']}' selected")
            review = ask_yes_no("  Review every individual answer?", False)
    elif interactive:
        if has_prior:
            notify("ok", f"Found existing machine declaration at {args.manifest} — using prior answers as defaults")
            print()
        preset = choose_preset(menus["presets"], has_prior)
        if preset:
            notify("ok", f"Preset '{preset['id']}' selected")
            review = ask_yes_no("  Review every individual answer?", False)
        if menus["presets"]:
            print()
    answers = gather_answers(menus["questions"], machine.answers, preset, review, talk)
    selected = gather_capabilities(menus["capabilities"], machine.selected_capabilities, preset, review, talk, has_prior)
    return SetupPlan(answers, selected, ())


def save_setup(manifest: Path, plan: SetupPlan, json_output: bool) -> None:
    """Record the plan's answers and selections, leaving the layers as they are now; a no-change run writes nothing."""
    updated = replace(load_machine(manifest), answers=plan.answers, selected_capabilities=plan.selected_capabilities)
    target = manifest.resolve()
    written = not target.exists() or target.read_text(encoding="utf-8") != emit_machine(updated)
    if not json_output:
        notify("info", f"Writing machine declaration to {manifest}")
    if written:
        write_machine(manifest, updated)
    if json_output:
        print(json.dumps({"schema": SCHEMA, "written": written, "answers": plan.answers,
                          "selected_capabilities": list(plan.selected_capabilities), "dropped": list(plan.dropped)}))
    else:
        notify("ok", "Machine declaration saved")


def machine_digest(manifest: Path) -> str:
    target = manifest.resolve()
    return hashlib.sha256(target.read_bytes()).hexdigest() if target.exists() else "absent"


def setup(args: argparse.Namespace) -> None:
    if args.stage == "layers":
        setup_layers(args)
        return
    if args.answers is not None and (args.preset is not None or not args.answers.is_file()):
        raise MachineError("--answers takes an existing file and no --preset", EXIT_USAGE)
    if not args.json and args.answers is None and not has_terminal():
        raise MachineError("tenon setup needs a terminal to prompt on; pass --answers FILE or --json", EXIT_USAGE)
    digest = machine_digest(args.manifest)
    plan = plan_setup(args)
    if args.plan_out is None:
        save_setup(args.manifest, plan, args.json)
        return
    args.plan_out.write_text(json.dumps({"answers": plan.answers, "selected_capabilities": list(plan.selected_capabilities),
                                         "dropped": list(plan.dropped), "json": args.json, "digest": digest}), encoding="utf-8")


def setup_commit(args: argparse.Namespace) -> None:
    """The write half of `setup --plan-out`, which the CLI runs under run.lock; refuses a plan made from an older machine.yml."""
    plan = json.loads(args.plan.read_text(encoding="utf-8"))
    if plan["digest"] != machine_digest(args.manifest):
        raise MachineError("machine.yml changed while setup was open; re-run tenon setup", EXIT_BUSY)
    if plan.get("stage") == "layers":
        layers = tuple(Layer(row["name"], row["repo"], row["priority"], row["ref"] or "") for row in plan["layers"])
        write_machine(args.manifest, replace(load_machine(args.manifest), layers=layers))
        return
    save_setup(args.manifest, SetupPlan(plan["answers"], tuple(plan["selected_capabilities"]), tuple(plan["dropped"])), plan["json"])


class ArgumentParser(argparse.ArgumentParser):
    def error(self, message: str) -> NoReturn:
        self.print_usage(sys.stderr)
        print(f"{self.prog}: error: {message}", file=sys.stderr)
        sys.exit(EXIT_USAGE)


def main() -> None:
    parser = ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    merge = commands.add_parser("merged", help="the merged capabilities, questions and presets, as bootstrap.sh offers them")
    merge.add_argument("--manifest", type=Path, required=True)
    merge.add_argument("--cache", type=Path, required=True)
    merge.add_argument("--platform", required=True)
    merge.add_argument("--homebrew-prefix", required=True)
    merge.set_defaults(run=lambda args: print(json.dumps(merged(args))))
    listing = commands.add_parser("registry", help="the merged capability registry with where each is offerable, as `tenon capabilities --json` prints it")
    listing.add_argument("--manifest", type=Path, required=True)
    listing.add_argument("--cache", type=Path, required=True)
    listing.add_argument("--platform", required=True)
    listing.add_argument("--homebrew-prefix", required=True)
    listing.set_defaults(run=registry)
    check = commands.add_parser("cycles", help="fail on a requires cycle; layer directories in ascending priority, the last winning")
    check.add_argument("layers", type=Path, nargs="+")
    check.set_defaults(run=cycles)

    manifest_only = ArgumentParser(add_help=False)
    manifest_only.add_argument("--manifest", type=Path, required=True)
    environment = ArgumentParser(add_help=False, parents=[manifest_only])
    environment.add_argument("--cache", type=Path, required=True)
    environment.add_argument("--layers-script", type=Path, required=True)
    environment.add_argument("--schema-version", type=int, required=True)
    environment.add_argument("--platform", required=True)
    environment.add_argument("--homebrew-prefix", required=True)
    environment.add_argument("--json", action="store_true")

    def command(name: str, parents: list[ArgumentParser], run: Any, summary: str) -> argparse.ArgumentParser:
        sub = commands.add_parser(name, parents=parents, help=summary)
        sub.set_defaults(run=run)
        return sub

    command("layers-list", [environment], layers_list, "the manifest's layers, lowest priority first")
    add = command("layers-add", [environment], layers_add, "add a layer, syncing it first")
    add.add_argument("name")
    add.add_argument("repo")
    add.add_argument("--priority", type=int)
    add.add_argument("--ref")
    pin = command("layers-pin", [environment], layers_pin, "pin a layer to a tag, branch or sha, or follow its branch again")
    pin.add_argument("name")
    pin.add_argument("ref", nargs="?")
    pin.add_argument("--unpin", action="store_true")
    command("layers-remove", [environment], layers_remove, "remove a layer, its cache and what only it declared").add_argument("name")
    command("questions", [environment], questions, "the merged questions with this machine's answers")
    command("presets", [environment], presets, "the merged presets, read-only")
    reply = command("answer", [environment], answer, "record the answer to a question")
    reply.add_argument("key")
    reply.add_argument("value")
    command("select", [manifest_only], lambda args: change_selection(args, add=True), "add capability ids to the selection").add_argument("ids", nargs="+")
    command("deselect", [manifest_only], lambda args: change_selection(args, add=False), "remove capability ids from the selection").add_argument("ids", nargs="+")
    command("validate", [manifest_only], validate, "check every layer entry of the manifest")
    prompts = command("setup", [environment], setup, "prompt for the layers or for the answers and capability selection, then record them")
    prompts.add_argument("--stage", choices=("layers", "answers"), default="answers")
    prompts.add_argument("--answers", type=Path)
    prompts.add_argument("--preset")
    prompts.add_argument("--plan-out", type=Path)
    command("setup-commit", [environment], setup_commit, "record the plan `setup --plan-out` wrote").add_argument("--plan", type=Path, required=True)
    command("layer-name", [], lambda args: check_layer_name(args.name, EXIT_USAGE), "check a layer name").add_argument("name")

    args = parser.parse_args()
    try:
        args.run(args)
    except MachineError as error:
        print(f"ERROR: {error}", file=sys.stderr)
        sys.exit(error.code)
    except KeyboardInterrupt:
        print(file=sys.stderr)
        print("setup cancelled, nothing written", file=sys.stderr)
        sys.exit(130)


if __name__ == "__main__":
    main()
