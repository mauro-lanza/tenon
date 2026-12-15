#!/usr/bin/env python3
"""Read and write machine.yml, ask the setup questions, merge the layers' capabilities, questions, vars and presets, and lint them.

Run with the pinned runtime's Python (PyYAML ships with ansible-core, which reads the same YAML 1.1).
Output is JSON on stdout; an error is a message on stderr and a non-zero exit (64 for a bad argument or value).
"""

import argparse
import difflib
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from collections import Counter
from dataclasses import asdict, dataclass, field, replace
from functools import cache
from pathlib import Path
from typing import Any, NoReturn

import yaml

SCHEMA = 1
EXIT_USAGE = 64
EXIT_BUSY = 75
VALUE_WIDTH = 100
PLATFORM_DIR = Path(os.environ.get("TENON_PLATFORM_DIR") or Path(__file__).resolve().parent.parent / "roles/core/vars/platform")
HOME_DIR = re.compile(r"\{\{\s*home_dir\s*\}\}")
HOMEBREW_PREFIX = re.compile(r"\{\{\s*homebrew_prefix\s*\}\}")
GITHUB_MARKER = re.compile(r"\{\{\s*(github_name|github_noreply_email)\s*\}\}")
TEMPLATED = re.compile(r"\{\{.*\}\}")
LAYER_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
LAYER_REF = re.compile(r"[A-Za-z0-9][A-Za-z0-9._/-]*")
LAYER_KEYS = ("name", "repo", "priority", "ref")
MACHINE_KEYS = ("layers", "answers", "selected_capabilities")
PLAIN_KEY = re.compile(r"[A-Za-z][A-Za-z0-9._-]*")
YAML_WORDS = {"y", "n", "yes", "no", "on", "off", "true", "false", "null"}
BOOL_TAG, FLOAT_TAG, INT_TAG, STR_TAG = (f"tag:yaml.org,2002:{kind}" for kind in ("bool", "float", "int", "str"))
PLAIN_DECIMAL = re.compile(r"[-+]?(0|[1-9][0-9]*)")
YAML11_BOOL = re.compile(r"y|Y|yes|Yes|YES|n|N|no|No|NO|on|On|ON|off|Off|OFF")
UV_TEMPLATE = re.compile(r"\{\{[^}]*\}\}")
UV_SPEC = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*(@\S+)?|/\S*")
REMOVED_CAPABILITY_KEYS = ("type", "tap", "manager")
# Layer vars no role reads any more (renamed by the package unification); a layer still setting one would silently install nothing.
REMOVED_VARS = (
    "homebrew_baseline_formulae", "homebrew_baseline_casks", "homebrew_baseline_taps", "homebrew_adopt_casks", "homebrew_update",
    "upgrade_casks_exclude", "upgrade_casks_greedy", "packages_pacman_baseline", "packages_aur_baseline", "packages_flatpak_baseline",
)
# Layer var namespaces and names no layer may set; see "The machine tier" in docs/architecture.md.
RESERVED_PREFIXES = ("tenon_", "drift_correction_", "ansible_", "_cs_")
RESERVED_KEYS = ("selected_capabilities", "answers", "layers", "git_user_name", "git_user_email", "home_dir", "homebrew_prefix", "repositories_base_dir")
MACHINE_TIER_KEYS = (
    "repositories_base_dir", "drift_correction_enabled", "drift_correction_schedule_hour", "drift_correction_upgrade_schedule_hour",
    "git_user_name", "git_user_email",
)
QUESTION_TYPES = ("bool", "text", "path", "select")
VALIDATABLE_TYPES = ("text", "path")
DIRECTIVES = ("override", "locked", "enabled", "order")
FLAG_DIRECTIVES = DIRECTIVES[:3]
ORDER_DEFAULT = 1000
MERGE_ONLY_DIRECTIVES = ("override", "locked", "order")
# The keys an entry of each layer file may carry; the one allow-list behind lint and apply. `override` is the only directive they take.
ENTRY_KEYS = {
    "capability": ("id", "desc", "packages", "extensions", "requires", "platforms", "config", "adopt_if_present", "reminders", "override"),
    "question": ("id", "type", "desc", "default", "set_var", "set", "validate", "options", "options_from", "override"),
    "preset": ("id", "desc", "capabilities", "answers", "override"),
}
ENTRY_FILES = {"capability": ("capabilities.yml", "capabilities"), "question": ("questions.yml", "questions"), "preset": ("presets.yml", "presets")}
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
class Definition:
    """One layer's contribution to a merged key: where it came from, how it combined with the lower layers, and the value it supplied."""
    layer: str
    file: str
    action: str
    value: Any


@dataclass(frozen=True)
class Provenance:
    kind: str
    key: str
    value: Any
    definitions: list[Definition]


@dataclass(frozen=True)
class VarType:
    """How layers' values for one var combine; `shape` is how the roles read the merged registry."""
    kind: str
    key: tuple[str, ...] = ()
    fields: tuple[str, ...] = ()
    optional: tuple[str, ...] = ()
    shape: str = "list"


# The merge type of every list or dict var, declared once; "Merge types" in docs/architecture.md. Scalars need no entry.
VAR_TYPES: dict[str, VarType] = {
    "repositories": VarType("registry", ("folder",), ("remote", "branch", "active", "post_clone")),
    "shell_config_files": VarType("registry", ("key",), ("dest", "backup")),
    "shell_snippets": VarType("registry", ("name",)),
    "macos_defaults": VarType("ordered-registry", ("domain", "key", "host"), ("type", "value", "notify"), optional=("host",)),
    "macos_conditional_defaults": VarType("registry", ("app",), ("defaults",)),
    "scheduled_agents": VarType("registry", ("label",), ("program", "args", "hour", "minute", "keep_alive", "requires_capability")),
    "extension_managers": VarType("registry", ("id",), ("capability", "binary", "list_args", "install_args", "settings_key", "settings_dest")),
    "logins": VarType("registry", ("id",), ("desc", "requires_capability", "detect_file", "detect_key", "remedy")),
    "git_conditional_identities": VarType("registry", ("condition",), ("email", "name")),
    "packages_baseline": VarType("set-map"),
    "packages_cask_adopt": VarType("set"),
    "packages_cask_upgrade_exclude": VarType("set"),
    "docker_cli_plugins_extra_dirs": VarType("set"),
    "git_global_gitignore_entries": VarType("set"),
    "zsh_plugins": VarType("ordered-registry", ("path",), shape="paths"),
    "zsh_path_prepend": VarType("ordered-registry", ("path",), shape="paths"),
    "opencode_permissions": VarType("ordered-registry", ("action", "resource"), ("effect",)),
    "orchestrator_permissions": VarType("ordered-registry", ("action", "resource"), ("effect",)),
    "zsh_env": VarType("registry", ("name",), ("value",), shape="map"),
    "git_config_sections": VarType("registry", ("section", "option"), ("value",), shape="nested"),
    "editors": VarType("registry", ("id",), ("label", "git_editor", "editor_command", "capability"), shape="editors"),
}
# Registries a question's `options_from:` may name: each enabled entry is an option (value `id`, desc `label`, implying `capability`).
OPTION_SOURCES = ("editors",)
# Schema 2 names of registered vars; a schema 3 file using one is a finding.
RENAMED_VARS = {"opencode_permissions_extra": "opencode_permissions", "orchestrator_permissions_extra": "orchestrator_permissions"}
# Schema 2 vars an `editors` entry now carries; a schema 3 file setting one is a finding.
REMOVED_EDITOR_VARS = ("git_editor", "editor_command")


@dataclass(frozen=True)
class VarsFile:
    layer: str
    file: str
    priority: int | None
    data: dict[str, Any]


@dataclass(frozen=True)
class Finding:
    """A lint error the merge found; `needs_order` means it can only be judged with the layer order known."""
    message: str
    needs_order: bool


@dataclass
class VarSlot:
    position: int
    display: str
    file: VarsFile
    entry: dict[str, Any]
    history: list[Definition]
    locked: bool


@dataclass
class VarFold:
    slots: dict[str, VarSlot] = field(default_factory=dict)
    items: dict[str, list[Any]] = field(default_factory=dict)
    malformed: bool = False


@dataclass(frozen=True)
class VarsMerge:
    merged: dict[str, Any]
    values: dict[str, Any]
    definitions: dict[str, list[Definition]]
    entry_definitions: dict[str, list[Definition]]
    notes: list[str]
    findings: list[Finding]
    option_sources: dict[str, list[dict[str, Any]]]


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


def layer_entry(layer: Layer) -> dict[str, Any]:
    return {"name": layer.name, "repo": layer.repo, "priority": layer.priority, **({"ref": layer.ref} if layer.ref else {})}


def machine_model(machine: Machine) -> dict[str, Any]:
    return {
        "layers": [layer_entry(l) for l in machine.layers],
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


def layers_by_priority(layers: tuple[Layer, ...]) -> list[Layer]:
    """Lowest priority first, so the last wins; on a tie the later manifest entry comes later."""
    return sorted(layers, key=lambda layer: layer.priority)


def layer_dirs_by_priority(manifest: Path, cache: Path) -> list[Path]:
    """Highest priority first; on a tie the later manifest entry first, as the engine lets it win."""
    return [cache / layer.name for layer in reversed(layers_by_priority(load_machine(manifest).layers))]


def merge_entries(layers: list[tuple[str, list[Any]]], file: str) -> dict[str, list[Definition]]:
    """Every declaration of each id in the entries of `file` from each named layer (highest priority first), lowest priority first; the last wins wholesale."""
    found: dict[str, list[Definition]] = {}
    for name, entries in layers:
        for entry in entries:
            if isinstance(entry, dict) and entry.get("id"):
                found.setdefault(str(entry["id"]), []).append(Definition(name, file, "override", entry))
    ordered = {id_: declared[::-1] for id_, declared in found.items()}
    return {id_: [replace(declared[0], action="set"), *declared[1:]] for id_, declared in ordered.items()}


def winning_entries(definitions: dict[str, list[Definition]]) -> list[dict[str, Any]]:
    return [{**{k: v for k, v in declared[-1].value.items() if k != "override"}, "id": id_, "layer": declared[-1].layer} for id_, declared in definitions.items()]


def unknown_entry_keys(kind: str, layer: str, entries: list[Any]) -> list[str]:
    """One message per key of a `kind` entry that the layer interface does not define; a typo would otherwise be a silent no-op."""
    return [
        f"[{layer}] {kind} '{entry.get('id')}' has unknown key '{key}' (allowed: {', '.join(ENTRY_KEYS[kind])})"
        for entry in entries if isinstance(entry, dict)
        for key in entry if key not in ENTRY_KEYS[kind] and not (kind == "capability" and key in REMOVED_CAPABILITY_KEYS)
    ]


def layer_unknown_keys(layers: list[Path]) -> list[str]:
    """`unknown_entry_keys` over the capabilities, questions and presets of every layer."""
    return [
        message
        for kind, (filename, key) in ENTRY_FILES.items()
        for name, entries in layer_entries(layers, filename, key, strict=True)
        for message in unknown_entry_keys(kind, name, entries)
    ]


def layer_entries(layers: list[Path], filename: str, key: str, strict: bool) -> list[tuple[str, list[Any]]]:
    """Each layer's `key` entries from its `filename`, in the order given.

    A file with a YAML error is skipped with a warning, or with `strict` is an error naming it.
    """
    documents: list[tuple[str, list[Any]]] = []
    for layer in layers:
        path = layer / filename
        if not path.is_file():
            continue
        try:
            document = yaml.safe_load(path.read_text(encoding="utf-8"))
        except yaml.YAMLError as error:
            if strict:
                raise MachineError(f"Layer '{layer.name}' has an invalid {filename} ({path}): {error}") from error
            print(f"Layer '{layer.name}' has an invalid {filename} - skipping it.", file=sys.stderr)
            continue
        entries = (document.get(key) if isinstance(document, dict) else None) or []
        if not isinstance(entries, list):
            raise MachineError(f"Layer '{layer.name}' has a malformed {filename}: the top-level `{key}` key must be a list of entries (or the file must omit the key entirely)")
        documents.append((layer.name, entries))
    return documents


def merge_layer_file(layers: list[Path], filename: str, key: str, strict: bool = False) -> list[dict[str, Any]]:
    """Entries of `key` from each layer's `filename` (highest priority first), the first to declare an id winning wholesale."""
    return winning_entries(merge_entries(layer_entries(layers, filename, key, strict), filename))


def layers_script_env() -> dict[str, str]:
    """The environment tenon-layers needs to find this runtime and this module."""
    return {**os.environ, "TENON_RUNTIME_PY": sys.executable, "TENON_MACHINE_MODULE": str(Path(__file__).resolve())}


def platform_managers() -> dict[str, tuple[str, ...]]:
    """Each platform's package managers in profile order, from its profile."""
    if not PLATFORM_DIR.is_dir():
        raise MachineError(f"the platform profiles are missing at {PLATFORM_DIR}; run `tenon apply --tags cli`")
    return {
        profile.stem: tuple(yaml.safe_load(profile.read_text(encoding="utf-8"))["tenon_platform"]["package_managers"])
        for profile in sorted(PLATFORM_DIR.glob("*.yml"))
    }


def capability_shape_problem(capability: dict[str, Any]) -> str | None:
    """Why `requires` is not one id or `platforms` not a list; either would be matched or derived wrongly."""
    for field, kind, wanted in (("requires", str, "an id"), ("platforms", list, "a list")):
        value = capability.get(field)
        if value is not None and not isinstance(value, kind):
            return f"{field} must be {wanted}, got {value!r}"
    return None


def check_capability_shape(capability: dict[str, Any]) -> None:
    """Refuse a malformed capability where it enters the registry."""
    problem = capability_shape_problem(capability)
    if problem:
        raise MachineError(f"Layer '{capability['layer']}' capability '{capability['id']}': {problem}")


def capability_platforms(capability: dict[str, Any], managers: dict[str, tuple[str, ...]]) -> list[str]:
    """A declared `platforms:`, else those whose managers its packages use, plus every platform for extensions and each config entry's platform; none of these means all."""
    declared = capability.get("platforms")
    if isinstance(declared, list):
        return declared
    packages = capability.get("packages")
    used = set(packages) if isinstance(packages, dict) else set()
    found = {platform for platform, owned in managers.items() if used.intersection(owned)}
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


def declared_capabilities(manifest: Path, cache: Path, platform: str, strict: bool = False) -> tuple[list[dict[str, Any]], dict[str, list[str]]]:
    """The winning declaration of each capability id (highest-priority layer, wholesale) and the platforms each is offerable on."""
    managers = platform_managers()
    if platform not in managers:
        raise MachineError(f"Unknown platform: {platform} (expected one of: {' '.join(managers)})")
    declared = merge_layer_file(layer_dirs_by_priority(manifest, cache), "capabilities.yml", "capabilities", strict)
    for c in declared:
        check_capability_shape(c)
    platforms = narrow_by_requires(
        {c["id"]: capability_platforms(c, managers) for c in declared},
        {c["id"]: c.get("requires") for c in declared},
    )
    return declared, platforms


def capability_registry(manifest: Path, cache: Path, platform: str, homebrew_prefix: str) -> list[dict[str, Any]]:
    """The merged capabilities sorted by id, with where each is offerable and whether it is selected or adopted."""
    machine = load_machine(manifest)
    declared, platforms = declared_capabilities(manifest, cache, platform)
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
            "offerable": c["id"] not in unoffered(platforms, platform),
        })
    return rows


def read_registry(args: argparse.Namespace) -> list[dict[str, Any]]:
    if not args.manifest.is_file():
        raise MachineError(f"Layer manifest does not exist: {args.manifest}")
    if not args.cache.is_dir():
        raise MachineError(f"No layer cache at: {args.cache}; run `tenon layers sync`")
    return capability_registry(args.manifest, args.cache, args.platform, args.homebrew_prefix)


def registry(args: argparse.Namespace) -> None:
    print(json.dumps({"schema": SCHEMA, "capabilities": read_registry(args)}))


def is_hidden(path: Path, root: Path) -> bool:
    return any(part.startswith(".") for part in path.relative_to(root).parts)


def config_file_keys(layer: Path) -> list[tuple[str, str]]:
    """(key, path relative to the layer) of each config file the layer supplies, a `templates/<key>.j2` after a `files/<key>` so it beats it; hidden paths are skipped."""
    plain = [(path.relative_to(layer / "files").as_posix(), path) for path in sorted((layer / "files").rglob("*"))
             if path.is_file() and path.parent != layer / "files/shell" and not is_hidden(path, layer / "files")]
    templates = [(path.relative_to(layer / "templates").as_posix().removesuffix(".j2"), path)
                 for path in sorted((layer / "templates").rglob("*.j2")) if path.is_file() and not is_hidden(path, layer / "templates")]
    return [(f"file:{key}", path.relative_to(layer).as_posix()) for key, path in plain + templates]


def snippet_keys(layer: Path) -> list[tuple[str, str]]:
    """(key, path relative to the layer) of each shell snippet the layer supplies, keyed by filename without `.j2`, a template after a plain file; hidden files are skipped."""
    found = sorted((layer / "files/shell").glob("*.zsh")) + sorted((layer / "files/shell").glob("*.zsh.j2"))
    return [(f"snippet:{path.name.removesuffix('.j2')}", path.relative_to(layer).as_posix()) for path in found if not path.name.startswith(".")]


def merge_sources(layers: list[Path]) -> dict[str, list[Definition]]:
    """Every layer's source for each file or snippet key, lowest priority first; the last wins. The value is the source's absolute path."""
    found: dict[str, list[Definition]] = {}
    for layer in layers:
        for key, relative in config_file_keys(layer) + snippet_keys(layer):
            found.setdefault(key, []).append(Definition(layer.name, relative, "override", str(layer / relative)))
    return {key: [replace(declared[0], action="set"), *declared[1:]] for key, declared in found.items()}


def engine_registry(args: argparse.Namespace) -> None:
    """Write the vars file the engine's core role loads: each winning declaration as written (Jinja untouched, for Ansible to render), the ids this platform cannot offer, and the winning source of each file and shell snippet."""
    declared, platforms = declared_capabilities(args.manifest, args.cache, args.platform, strict=True)
    sources = merge_sources([args.cache / layer.name for layer in layers_by_priority(load_machine(args.manifest).layers)])
    winners = {key: {"src": found[-1].value, "template": found[-1].value.endswith(".j2")} for key, found in sources.items()}
    document = {
        "tenon_capability_registry": {c["id"]: c for c in declared},
        "tenon_unofferable_capabilities": sorted(unoffered(platforms, args.platform)),
        "tenon_file_sources": {key.removeprefix("file:"): w for key, w in winners.items() if key.startswith("file:")},
        "tenon_snippet_sources": {key.removeprefix("snippet:"): w for key, w in winners.items() if key.startswith("snippet:")},
    }
    args.out.write_text(json.dumps(document, default=str), encoding="utf-8")


def is_reserved(key: str) -> bool:
    return key in RESERVED_KEYS or key.startswith(RESERVED_PREFIXES)


def check_layer_questions(name: str, entries: list[Any]) -> None:
    """Refuse a malformed question, or a `set:` payload reaching a reserved key beyond the machine tier; questions are layer content, only the answer is machine-local."""
    for q in entries:
        if not (isinstance(q, dict) and q.get("id") and q.get("type") in QUESTION_TYPES
                and (q["type"] != "select" or isinstance(q.get("options"), list) or "options_from" in q)
                and ("options_from" not in q or (q["type"] == "select" and q["options_from"] in OPTION_SOURCES))
                and ("validate" not in q or q["type"] in VALIDATABLE_TYPES)):
            raise MachineError(
                f"Layer '{name}' has a malformed questions.yml: every entry needs an `id` and a `type` (one of {', '.join(QUESTION_TYPES)}), "
                f"every `select` needs an `options` list (or an `options_from` naming one of {', '.join(OPTION_SOURCES)}), and `validate:` applies only to {'/'.join(VALIDATABLE_TYPES)} questions.")
    keys: set[str] = set()
    for q in entries:
        if "set_var" in q:
            keys.add(str(q["set_var"]))
        for source in [q, *(o for o in q.get("options") or [] if isinstance(o, dict))]:
            if isinstance(source.get("set"), dict):
                keys |= {str(key) for key in source["set"]}
    blocked = sorted(key for key in keys if is_reserved(key) and key not in MACHINE_TIER_KEYS)
    if blocked:
        raise MachineError(
            f"Layer '{name}' declares a question setting reserved key(s): {', '.join(blocked)}. "
            f"A question's `set:` payload is layer content and cannot reach further than the layer's own vars.yml can, "
            f"except for the machine-tier keys ({', '.join(MACHINE_TIER_KEYS)}).")


def derive_options(question: dict[str, Any], sources: dict[str, list[dict[str, Any]]]) -> dict[str, Any]:
    """The question with the enabled entries of its `options_from` registry ahead of its own options; `options_from` is dropped."""
    registry_name = question.get("options_from")
    if registry_name is None:
        return question
    derived = [
        {"value": str(entry["id"]), "desc": entry.get("label", entry["id"]), **({"implies": [entry["capability"]]} if entry.get("capability") else {})}
        for entry in sources.get(registry_name, [])
    ]
    return {**{k: v for k, v in question.items() if k != "options_from"}, "options": derived + list(question.get("options") or [])}


def question_registry(layers: list[Path]) -> tuple[dict[str, dict[str, Any]], dict[str, list[Definition]]]:
    """The questions of every layer (lowest priority first) by id, the last to declare an id winning wholesale; entries as written, in order of first declaration. With every declaration of each id."""
    documents = layer_entries(layers, "questions.yml", "questions", strict=True)
    for name, entries in documents:
        check_layer_questions(name, entries)
    definitions = merge_entries([(name, entries[::-1]) for name, entries in reversed(documents)], "questions.yml")
    winners = {q["id"]: q for q in winning_entries(definitions)}
    declared = dict.fromkeys(str(q["id"]) for _, entries in documents for q in entries)
    return {id_: {key: value for key, value in winners[id_].items() if key != "layer"} for id_ in declared}, definitions


def read_layer_document(path: Path, name: str) -> Any:
    try:
        return yaml.safe_load(path.read_text(encoding="utf-8"))
    except yaml.YAMLError as error:
        raise MachineError(f"Layer '{name}' has an invalid {path.name} ({path}): {error}") from error


def v2_to_v3_vars(data: dict[str, Any]) -> dict[str, Any]:
    """A schema 2 vars document as schema 3 data: retired names renamed, bare lists and maps turned into keyed entries, every other key and value untouched.

    A value of the wrong shape is left as written, so nothing is lost and the merge treats it as malformed.
    """
    converted: dict[str, Any] = {}
    for key, value in data.items():
        var = RENAMED_VARS.get(key, key)
        shape = VAR_TYPES[var].shape if var in VAR_TYPES else ""
        if shape == "paths" and isinstance(value, list):
            value = [{"path": item} if isinstance(item, str) else item for item in value]
        elif shape == "map" and isinstance(value, dict):
            value = [{"name": name, "value": setting} for name, setting in value.items()]
        elif shape == "nested" and isinstance(value, dict) and all(isinstance(options, dict) for options in value.values()):
            value = [{"section": section, "option": option, "value": setting} for section, options in value.items() for option, setting in options.items()]
        converted[var] = value
    return converted


def migrate_vars(data: dict[str, Any]) -> dict[str, Any]:
    """A schema 2 vars document as the schema 3 document that merges to the same values: keyed entries and sorted sets."""
    converted = v2_to_v3_vars(data)
    for var, value in converted.items():
        vt = VAR_TYPES.get(var)
        if vt is None:
            continue
        if vt.kind == "set" and isinstance(value, list) and all(isinstance(item, (str, int, float)) and not isinstance(item, bool) for item in value):
            converted[var] = sorted(dict.fromkeys(value), key=str)
        elif vt.kind == "set-map" and isinstance(value, dict) and all(isinstance(items, list) and all(isinstance(item, (str, int, float)) and not isinstance(item, bool) for item in items) for items in value.values()):
            converted[var] = {manager: sorted(dict.fromkeys(items), key=str) for manager, items in value.items()}
    return converted


def migrate_layer(layer: Path) -> dict[Path, str]:
    """The new text of each file a schema 2 layer needs changed to be schema 3; empty when the layer is already schema 3."""
    manifest = layer / "layer.yml"
    if not manifest.is_file():
        raise MachineError(f"No layer.yml in {layer}")
    document = read_layer_document(manifest, layer.name)
    version = declared_schema(document)
    if version == 3:
        return {}
    if version != 2:
        raise MachineError(f"Layer '{layer.name}' has schema_version {json.dumps(version)}; migrate converts schema 2 only")
    changed = {manifest: yaml.safe_dump({**document, "schema_version": 3}, sort_keys=False, allow_unicode=True, width=1000)}
    for relative in ("vars.yml", *(f"vars/{path.name}" for path in sorted((layer / "vars").glob("*.yml")))):
        path = layer / relative
        if not path.is_file():
            continue
        incoming = read_layer_document(path, layer.name)
        if incoming is None:
            continue
        if not isinstance(incoming, dict):
            raise MachineError(f"Layer '{layer.name}' has a malformed {relative}: it must be a mapping of variables")
        changed[path] = yaml.safe_dump(migrate_vars(incoming), sort_keys=False, allow_unicode=True, width=1000)
    return changed


def migrate(args: argparse.Namespace) -> None:
    """Print a diff of the schema 3 rewrite of a schema 2 layer, or with --write apply it."""
    if not args.layer.is_dir():
        raise MachineError(f"No such layer directory: {args.layer}")
    layer = args.layer.resolve()
    changed = migrate_layer(layer)
    if not changed:
        print(f"{layer.name} is already schema 3; nothing to do")
        return
    if args.write:
        relatives = [str(path.relative_to(layer)) for path in changed]
        try:
            dirty = subprocess.run(["git", "status", "--porcelain", "--", *relatives], cwd=layer, capture_output=True, text=True)
        except FileNotFoundError:
            dirty = None
        if dirty is not None and dirty.returncode == 0 and dirty.stdout.strip():
            raise MachineError(f"{layer} has uncommitted changes in files migrate would rewrite; commit or stash them first:\n{dirty.stdout.rstrip()}")
    lossy: list[str] = []
    rewrites: list[tuple[Path, str]] = []
    for path, text in changed.items():
        old = path.read_text(encoding="utf-8")
        if text == old:
            continue
        if re.search(r"(^|\s)#", old, re.MULTILINE):
            lossy.append(str(path.relative_to(layer)))
        if args.write:
            rewrites.append((path, text))
        else:
            sys.stdout.writelines(difflib.unified_diff(old.splitlines(True), text.splitlines(True), f"a/{path.relative_to(layer)}", f"b/{path.relative_to(layer)}"))
    # layer.yml goes last: a failure part-way leaves it at schema 2, so a rerun redoes the migration.
    for path, text in sorted(rewrites, key=lambda item: item[0].name == "layer.yml"):
        temporary = path.with_name(f".{path.name}.migrate")
        temporary.write_text(text, encoding="utf-8")
        os.replace(temporary, path)
    if lossy:
        print(f"{'Rewrote' if args.write else 'Writing would rewrite'} these files without their comments: {', '.join(lossy)}")


def entry_display(vt: VarType, entry: dict[str, Any]) -> str:
    return ":".join(str(entry[field_name]) for field_name in vt.key if entry.get(field_name) is not None)


def fold_entry(var: str, vt: VarType, fold: VarFold, file: VarsFile, entry: dict[str, Any], findings: list[Finding]) -> None:
    """One registry entry applied to what the lower layers defined: whole-entry replacement, with the override, tombstone, lock and same-priority rules."""
    display = entry_display(vt, entry)
    label = f"[{file.layer}] {file.file} {var} '{display}'"
    key = json.dumps([entry.get(name) for name in vt.key], default=str)
    tombstone = entry.get("enabled") is False
    prior = fold.slots.get(key)
    if prior is None:
        if entry.get("override") is True:
            findings.append(Finding(f"{label} has override: true but no lower layer defines it", True))
        action = "disable" if tombstone else "set"
        fold.slots[key] = VarSlot(len(fold.slots), display, file, entry, [Definition(file.layer, file.file, action, entry)], entry.get("locked") is True)
        return
    if prior.file.layer == file.layer:
        if prior.entry == entry:
            return
        if prior.file.file == file.file:
            findings.append(Finding(f"{label} is declared twice in this layer with different values", False))
        action = "disable" if tombstone else "override"
    else:
        if {k: v for k, v in prior.entry.items() if k != "override"} == {k: v for k, v in entry.items() if k != "override"}:
            return
        where = f"{prior.file.layer} ({prior.file.file}) and {file.layer} ({file.file})"
        if prior.file.priority is not None and prior.file.priority == file.priority:
            findings.append(Finding(f"{var} entry '{display}' is defined differently at the same priority by {where}", True))
        elif entry.get("override") is not True:
            findings.append(Finding(f"{var} entry '{display}' from {prior.file.layer} is overridden by {file.layer} without override: true", True))
        if prior.locked:
            findings.append(Finding(f"{label} {'disables' if tombstone else 'overrides'} the entry {prior.file.layer} locked", True))
            action = "lock-bypass"
        else:
            action = "disable" if tombstone else "override"
    fold.slots[key] = VarSlot(prior.position, display, file, entry, [*prior.history, Definition(file.layer, file.file, action, entry)],
                              prior.locked or entry.get("locked") is True)


def fold_registry(var: str, vt: VarType, fold: VarFold, file: VarsFile, value: Any, findings: list[Finding]) -> None:
    where = f"[{file.layer}] {file.file} {var}"
    allowed = {*vt.key, *vt.fields, *(DIRECTIVES if vt.kind == "ordered-registry" else FLAG_DIRECTIVES)}
    if not isinstance(value, list):
        findings.append(Finding(f"{where} must be a list of entries keyed by {' + '.join(vt.key)}", False))
        fold.malformed = True
        return
    for index, entry in enumerate(value):
        problems: list[str] = []
        if not isinstance(entry, dict):
            problems.append(f"entry {index + 1} is not a mapping")
        else:
            problems += [f"entry {index + 1} has unknown key '{name}'" for name in entry if name not in allowed]
            problems += [f"entry {index + 1} sets '{name}' to null; null never deletes, use enabled: false" for name, item in entry.items() if item is None]
            problems += [f"entry {index + 1} {name} must be true or false" for name in FLAG_DIRECTIVES if name in entry and entry[name] is not None and not isinstance(entry[name], bool)]
            order = entry.get("order")
            if order is not None and (isinstance(order, bool) or not isinstance(order, (int, float))):
                problems.append(f"entry {index + 1} order must be a number")
            missing = [name for name in vt.key if entry.get(name) is None and name not in vt.optional]
            if missing:
                problems.append(f"entry {index + 1} lacks {' and '.join(missing)}")
        if problems:
            findings += [Finding(f"{where} {problem}", False) for problem in problems]
            continue
        fold_entry(var, vt, fold, file, entry, findings)


def fold_set(var: str, vt: VarType, fold: VarFold, file: VarsFile, value: Any, findings: list[Finding]) -> None:
    where = f"[{file.layer}] {file.file} {var}"
    groups = value if vt.kind == "set-map" and isinstance(value, dict) else {"": value} if vt.kind == "set" else None
    if groups is None or any(not isinstance(items, list) or any(item is None or isinstance(item, (list, dict)) for item in items) for items in groups.values()):
        findings.append(Finding(f"{where} must be {'a map of manager to a list of names' if vt.kind == 'set-map' else 'a list of plain values'}", False))
        fold.malformed = True
        return
    for name, items in groups.items():
        added = list(dict.fromkeys(items))
        fold.items[name] = [item for item in fold.items.get(name, []) if item not in added] + added


def live_entries(vt: VarType, fold: VarFold) -> list[dict[str, Any]]:
    """The enabled entries of a merged registry, in order, without merge directives."""
    def order_of(slot: VarSlot) -> tuple[Any, ...]:
        order = slot.entry.get("order")
        number = ORDER_DEFAULT if isinstance(order, bool) or not isinstance(order, (int, float)) else order
        return (number, slot.position)

    live = [slot for slot in fold.slots.values() if slot.entry.get("enabled") is not False]
    if vt.kind == "ordered-registry":
        live.sort(key=order_of)
    return [{k: v for k, v in slot.entry.items() if k not in MERGE_ONLY_DIRECTIVES} for slot in live]


def project_var(var: str, vt: VarType, fold: VarFold) -> dict[str, Any]:
    """The vars the roles read for one merged registered var, in the shape they consume."""
    if vt.kind == "set":
        return {var: sorted(fold.items[""], key=str)}
    if vt.kind == "set-map":
        return {var: {name: sorted(items, key=str) for name, items in fold.items.items()}}

    entries = live_entries(vt, fold)
    if vt.shape == "paths":
        projected: Any = [entry["path"] for entry in entries]
    elif vt.shape == "map":
        projected = {entry["name"]: entry.get("value") for entry in entries}
    elif vt.shape == "nested":
        projected = {}
        for entry in entries:
            projected.setdefault(entry["section"], {})[entry["option"]] = entry.get("value")
    elif vt.shape == "editors":
        lookup = lambda field_name: "{{ " + json.dumps({entry["id"]: entry.get(field_name, "") for entry in entries}) + ".get(tenon_answers.editor | default(''), '') }}"
        return {"git_editor": lookup("git_editor"), "editor_command": lookup("editor_command")} if entries else {}
    else:
        projected = entries
    return {var: projected}


def var_action(current: dict[str, Any], key: str, value: Any) -> str:
    """How a var's value relates to the lower layers' value in `current`, for provenance."""
    if key not in current:
        return "set"
    if isinstance(current[key], dict) and isinstance(value, dict):
        return "merge"
    return "append" if isinstance(current[key], list) and isinstance(value, list) else "override"


def merge_var_files(files: list[VarsFile]) -> VarsMerge:
    """Every layer's vars file (lowest priority first) merged by the registry of merge types; the one merge behind apply, lint and explain.

    Vars with no merge type take the scalar rule (a higher layer replaces); a list or dict among them is a finding.
    """
    findings: list[Finding] = []
    notes: list[str] = []
    lower: dict[str, Any] = {}
    definitions: dict[str, list[Definition]] = {}
    folds: dict[str, VarFold] = {}
    for file in files:
        for key, value in file.data.items():
            if value is None:
                findings.append(Finding(f"[{file.layer}] {file.file} sets '{key}' to null; null never deletes, use enabled: false or remove the key", False))
        incoming = {key: value for key, value in file.data.items() if value is not None}
        notes += [
            f"Layer '{file.layer}' overrides scalar '{key}': '{lower[key]}' -> '{value}'"
            for key, value in incoming.items()
            if key in lower and isinstance(value, (str, int, float)) and lower[key] != value
        ]
        for key, value in incoming.items():
            definitions[key] = [*definitions.get(key, []), Definition(file.layer, file.file, var_action(lower, key, value), value)]
        lower = {**lower, **incoming}
        for key, value in incoming.items():
            vt = VAR_TYPES.get(key)
            if key in RENAMED_VARS:
                findings.append(Finding(f"[{file.layer}] {file.file} uses retired var '{key}'; use '{RENAMED_VARS[key]}'", False))
            elif key in REMOVED_EDITOR_VARS:
                findings.append(Finding(f"[{file.layer}] {file.file} sets '{key}', which an 'editors' entry carries now", False))
            elif vt is None:
                if isinstance(value, (list, dict)):
                    findings.append(Finding(f"[{file.layer}] {file.file} var '{key}' is a list or dict with no merge type; declare it in VAR_TYPES in tenon_machine.py", False))
            else:
                fold_var = fold_registry if vt.kind.endswith("registry") else fold_set
                fold_var(key, vt, folds.setdefault(key, VarFold()), file, value, findings)
    merged: dict[str, Any] = {}
    values: dict[str, Any] = {}
    for key, value in lower.items():
        if key not in folds or folds[key].malformed:
            merged[key] = values[key] = value
            continue
        projected = project_var(key, VAR_TYPES[key], folds[key])
        values[key] = next(iter(projected.values())) if len(projected) == 1 else projected
        merged.update(projected)
    entry_definitions = {
        f"{var}[{slot.display}]": slot.history for var, fold in folds.items() for slot in fold.slots.values()
    }
    option_sources = {var: live_entries(VAR_TYPES[var], folds[var]) for var in OPTION_SOURCES if var in folds and not folds[var].malformed}
    return VarsMerge(merged, values, definitions, entry_definitions, notes, findings, option_sources)


def declared_schema(document: Any) -> Any:
    """A layer.yml's schema_version as written (it must be an int); an absent key means 1."""
    return document.get("schema_version", 1) if isinstance(document, dict) else 1


def layer_vars(layers: list[Path], priorities: dict[str, int], platform: str, schema_version: int, machine_file: Path) -> VarsMerge:
    """The vars of every layer (lowest priority first): `vars.yml`, then `vars/<platform>.yml`, merged."""
    files: list[VarsFile] = []
    for layer in layers:
        manifest = layer / "layer.yml"
        if not manifest.is_file():
            raise MachineError(f"Layer '{layer.name}' is missing layer.yml")
        document = read_layer_document(manifest, layer.name)
        problem = schema_problem(layer.name, document, schema_version)
        if problem:
            raise MachineError(problem)
        for relative in ("vars.yml", f"vars/{platform}.yml"):
            path = layer / relative
            if not path.is_file():
                continue
            incoming = read_layer_document(path, layer.name) or {}
            if not isinstance(incoming, dict):
                raise MachineError(f"Layer '{layer.name}' has a malformed {relative}: it must be a mapping of variables")
            blocked = [key for key in incoming if is_reserved(str(key))]
            if blocked:
                raise MachineError(
                    f"Layer '{layer.name}' ({relative}) defines reserved key(s): {', '.join(map(str, blocked))}. "
                    f"These are machine-local settings (use {machine_file}) or engine-owned vars "
                    f"(the {'*, '.join(RESERVED_PREFIXES)}* namespaces) — not layer content.")
            files.append(VarsFile(layer.name, relative, priorities.get(layer.name), incoming))
    return merge_var_files(files)


def select_problems(questions: list[dict[str, Any]], sources: dict[str, list[dict[str, Any]]], entry_definitions: dict[str, list[Definition]],
                    hidden: set[str], platform: str, answers: dict[str, str]) -> list[str]:
    """One message per select whose default, or stored answer, is not offered on `platform`: not an option, or one implying a capability in `hidden`; `questions` carry their winning `layer`."""
    problems = []
    for q in questions:
        if q.get("type") != "select":
            continue
        options = [o for o in derive_options(q, sources)["options"] if isinstance(o, dict)]
        values = [text(o.get("value")) for o in options]
        checked = [("default", text(q.get("default")))] + ([("answer", text(answers[q["id"]]))] if q["id"] in answers else [])
        for what, value in dict.fromkeys(checked):
            blocked = sorted(hidden & {capability for o in options if text(o.get("value")) == value for capability in o.get("implies") or []})
            if value in values and not blocked:
                continue
            found = entry_definitions.get(f"{q['options_from']}[{value}]") if "options_from" in q else None
            if value in values:
                reason = f"it implies {', '.join(blocked)}, which {platform} cannot offer"
            elif found and found[-1].value.get("enabled") is False:
                reason = f"layer '{found[-1].layer}' disabled it"
            else:
                reason = "no layer offers it"
            fix = "the layer that removes it must set its own default" if what == "default" else "change the answer"
            problems.append(f"[{q['layer']}] question '{q['id']}' on {platform}: {what} '{value}' is not offered ({reason}); {fix}")
    return problems


def unoffered(platforms_of: dict[str, list[str]], platform: str) -> set[str]:
    """The capability ids `platform` cannot offer, given the platforms each is offerable on."""
    return {id_ for id_, where in platforms_of.items() if platform not in where}


def unofferable_capabilities(manifest: Path, cache: Path, platform: str) -> set[str]:
    return unoffered(declared_capabilities(manifest, cache, platform)[1], platform)


def config_dest_conflicts(capabilities: list[dict[str, Any]], managers: dict[str, tuple[str, ...]], platform: str | None, active: set[str] | None) -> list[str]:
    """One message per rendered `config:` dest that two of `capabilities` deploy to on one platform (`platform`, else any): only one file can be there, so the later deploy would silently win.

    `active` limits it to those ids; `capabilities` carry their winning `layer`, lowest layer first.
    """
    deploys: dict[tuple[str, str], list[dict[str, Any]]] = {}
    for c in capabilities:
        if active is not None and c["id"] not in active:
            continue
        for entry in mapping_entries(c, "config"):
            if isinstance(entry.get("dest"), str):
                rendered = HOMEBREW_PREFIX.sub("$HOMEBREW_PREFIX", HOME_DIR.sub("$HOME", entry["dest"]))
                for where in [entry["platform"]] if isinstance(entry.get("platform"), str) and entry["platform"] in managers else capability_platforms(c, managers):
                    if platform in (None, where):
                        deploys.setdefault((rendered, where), []).append(c)
    conflicts: dict[tuple[str, str], list[str]] = {}
    for (dest, where), found in deploys.items():
        owners = {c["id"]: c for c in found}
        if len(owners) > 1:
            who = " and ".join(f"[{c['layer']}] capability '{c['id']}'" for c in owners.values())
            conflicts.setdefault((dest, who), []).append(where)
    return [f"{who} both deploy config to {dest} on {' and '.join(where)}" for (dest, who), where in conflicts.items()]


def implied_capabilities(questions: list[dict[str, Any]], answers: dict[str, str]) -> set[str]:
    """The capabilities the options chosen in `questions` (options already derived) imply, by the stored answer or else the default."""
    found: set[str] = set()
    for q in questions:
        if q.get("type") == "select":
            value = text(answers.get(q["id"], q.get("default")))
            found |= {c for o in q.get("options") or [] if isinstance(o, dict) and text(o.get("value")) == value for c in o.get("implies") or []}
    return found


def snippet_disables(layers: list[Path], entry_definitions: dict[str, list[Definition]]) -> tuple[list[str], list[str]]:
    """The snippet names a `shell_snippets` tombstone disables, and a problem for each that does nothing; `layers` lowest first.

    A tombstone disables a snippet whose winning file comes from its own or a lower layer; one naming a snippet no layer supplies, or one a higher layer supplies, is a problem.
    """
    order = [layer.name for layer in layers]
    sources = merge_sources(layers)
    disabled: list[str] = []
    problems: list[str] = []
    for key, found in sorted(entry_definitions.items()):
        if not key.startswith("shell_snippets[") or found[-1].value.get("enabled") is not False:
            continue
        name, tombstone = key.removeprefix("shell_snippets[").removesuffix("]"), found[-1]
        supplied = sources.get(f"snippet:{name}")
        if supplied is None:
            problems.append(f"[{tombstone.layer}] {tombstone.file} shell_snippets disables '{name}', which no layer supplies")
        elif order.index(supplied[-1].layer) > order.index(tombstone.layer):
            problems.append(f"[{tombstone.layer}] {tombstone.file} shell_snippets disables '{name}', but [{supplied[-1].layer}] supplies it and ranks higher")
        else:
            disabled.append(name)
    return disabled, problems


def answer_vars(questions: list[dict[str, Any]], answers: dict[str, str]) -> dict[str, Any]:
    """The vars the answers (stored, else default) set to play scope, by `set_var` and the chosen option's `set`; `questions` have their options derived."""
    values: dict[str, Any] = {}
    for q in questions:
        chosen = text(answers.get(q["id"], q.get("default")))
        if "set_var" in q:
            values[str(q["set_var"])] = answers.get(q["id"], q.get("default"))
        for option in q.get("options") or []:
            if isinstance(option, dict) and text(option.get("value")) == chosen and isinstance(option.get("set"), dict):
                values |= {str(name): value for name, value in option["set"].items()}
    return values


def lock_bypasses(entry_definitions: dict[str, list[Definition]], answered: dict[str, Any]) -> dict[str, str]:
    """Each locked entry a higher layer overrode or disabled (`<var>[<key>]`), and each var (`answer:<var>`) whose answer drops a locked entry or sets it to something other than its merged value, with who bypassed it."""
    def comparable(entry: dict[str, Any]) -> dict[str, Any]:
        return {name: value for name, value in entry.items() if name not in MERGE_ONLY_DIRECTIVES}

    bypasses: dict[str, str] = {}
    for key, found in sorted(entry_definitions.items()):
        locker = next((d.layer for d in found if d.value.get("locked") is True), None)
        if locker is None:
            continue
        for d in found:
            if d.action == "lock-bypass":
                bypasses[key] = f"[{d.layer}] {d.file} {'disables' if d.value.get('enabled') is False else 'overrides'} {key}, which {locker} locked"
        var, display = key.removesuffix("]").split("[", 1)
        if var not in answered:
            continue
        answer_entries = {entry_display(VAR_TYPES[var], entry): comparable(entry) for entry in answered[var] if isinstance(entry, dict)} if isinstance(answered[var], list) else {}
        if answer_entries.get(display) != comparable(found[-1].value):
            bypasses.setdefault(f"answer:{var}", f"an answer sets {var} to something other than the merged value, replacing {key}, which {locker} locked")
    return bypasses


def merge_summary(directories: list[Path], entry_definitions: dict[str, list[Definition]], bypassed: list[str]) -> dict[str, Any]:
    """The history row's provenance of this merge: each layer's commit, how many registry entries layers overrode or disabled, and the bypassed locks."""
    def commit(directory: Path) -> str:
        try:
            done = subprocess.run(["git", "-C", str(directory), "rev-parse", "--short=12", "HEAD"], capture_output=True, text=True, timeout=10)
        except (OSError, subprocess.SubprocessError):
            return ""
        return done.stdout.strip() if done.returncode == 0 else ""

    actions = [d.action for found in entry_definitions.values() for d in found]
    return {
        "layers": [{"name": directory.name, "sha": commit(directory)} for directory in directories],
        "overrides": actions.count("override"),
        "disabled": actions.count("disable"),
        "lock_bypass": bypassed,
    }


def engine_layers(args: argparse.Namespace) -> None:
    """Write the vars file the engine's core role loads: the layers in merge order, their merged vars and the question registry, Jinja untouched; print the scalar overrides."""
    machine = load_machine(args.manifest)
    layers = layers_by_priority(machine.layers)
    directories = [args.cache / layer.name for layer in layers]
    result = layer_vars(directories, {layer.name: layer.priority for layer in layers}, args.platform, args.schema_version, args.manifest)
    shape_errors = [finding.message for finding in result.findings if not finding.needs_order] + layer_unknown_keys(directories)
    if shape_errors:
        raise MachineError("a layer is malformed:\n  " + "\n  ".join(shape_errors))
    merged_vars, notes = result.merged, result.notes
    questions, question_definitions = question_registry(directories)
    capabilities, platforms_of = declared_capabilities(args.manifest, args.cache, args.platform)
    problems = select_problems([{**q, "layer": question_definitions[id_][-1].layer} for id_, q in questions.items()], result.option_sources, result.entry_definitions,
                               unoffered(platforms_of, args.platform), args.platform, machine.answers)
    if problems:
        raise MachineError("a select question's default or answer is not offered:\n  " + "\n  ".join(problems))
    derived = [derive_options(q, result.option_sources) for q in questions.values()]
    active = set(machine.selected_capabilities) | implied_capabilities(derived, machine.answers)
    clashes = config_dest_conflicts(sorted(capabilities, key=lambda c: directories.index(args.cache / c["layer"])), {args.platform: platform_managers()[args.platform]}, args.platform, active)
    if clashes:
        raise MachineError("two active capabilities deploy to one file:\n  " + "\n  ".join(clashes))
    bypasses = lock_bypasses(result.entry_definitions, answer_vars(derived, machine.answers))
    document = {
        "tenon_active_layers": [layer_entry(layer) for layer in layers],
        "tenon_lock_findings": list(bypasses.values()),
        "tenon_merge_summary": merge_summary(directories, result.entry_definitions, list(bypasses)),
        "tenon_merged_vars": merged_vars,
        "tenon_disabled_snippets": sorted(snippet_disables(directories, result.entry_definitions)[0]),
        "tenon_question_registry": dict(zip(questions, derived)),
    }
    args.out.write_text(json.dumps(document, default=str), encoding="utf-8")
    print("\n".join(notes))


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


@cache
def github_profile_values() -> dict[str, str]:
    """The GitHub marker values from `gh api user`; empty strings on any failure."""
    values = {"github_name": "", "github_noreply_email": ""}
    try:
        result = subprocess.run(["gh", "api", "user"], capture_output=True, text=True, timeout=10, stdin=subprocess.DEVNULL,
                                env={**os.environ, "GH_PROMPT_DISABLED": "1"}, check=True)
        user = json.loads(result.stdout)
        login = user["login"]
        values["github_name"] = str(user.get("name") or login)
        values["github_noreply_email"] = f"{user['id']}+{login}@users.noreply.github.com"
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError):
        return {"github_name": "", "github_noreply_email": ""}
    return values


def merged_questions(layers: list[Path], hidden: set[str], sources: dict[str, list[dict[str, Any]]]) -> list[dict[str, Any]]:
    """An option implying a hidden capability is not offered, and a default on one moves to the first shown."""
    rows = []
    for q in (derive_options(q, sources) for q in merge_layer_file(layers, "questions.yml", "questions")):
        options = [o for o in q.get("options") or [] if isinstance(o, dict)]
        shown = [text(o.get("value")) for o in options if not hidden & set(o.get("implies") or [])]
        default = text(q.get("default"))
        if GITHUB_MARKER.search(default):  # markers: "The question model" in docs/architecture.md
            default = GITHUB_MARKER.sub(lambda m: github_profile_values()[m.group(1)], default)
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
    hidden = unofferable_capabilities(args.manifest, args.cache, args.platform)
    priorities = {layer.name: layer.priority for layer in load_machine(args.manifest).layers}
    vars_merge = layer_vars(layers[::-1], priorities, args.platform, args.schema_version, args.manifest)
    sources = vars_merge.option_sources
    default_problems = select_problems(merge_layer_file(layers, "questions.yml", "questions"), sources, vars_merge.entry_definitions, hidden, args.platform, {})
    if default_problems:
        raise MachineError("a select question's default is not offered:\n  " + "\n  ".join(default_problems))
    presets, presets_dropped = merged_presets(layers, hidden)
    return {
        "schema": SCHEMA,
        "capabilities": merged_capabilities(layers, hidden, Path.home(), args.homebrew_prefix),
        "questions": merged_questions(layers, hidden, sources),
        "presets": presets,
        "presets_dropped": presets_dropped,
    }


def lint_capability_label(layer_name: str, capability: dict[str, Any]) -> str:
    return f"[{layer_name}] capability '{capability.get('id')}'"


@dataclass(frozen=True)
class LintLayer:
    path: Path
    capabilities: list[dict[str, Any]]
    questions: list[dict[str, Any]]
    presets: list[dict[str, Any]]
    vars_files: list[tuple[str, Any]]
    invalid: frozenset[Path]
    priority: int | None

    @property
    def name(self) -> str:
        return self.path.name


@dataclass
class LintReport:
    single_layer: bool
    errors: int = 0

    def error(self, message: str) -> None:
        print(f"  ERROR: {message}", file=sys.stderr)
        self.errors += 1

    def note(self, message: str) -> None:
        print(f"  note:  {message}")

    def warn(self, message: str) -> None:
        print(f"  warn:  {message}")

    def unresolved(self, message: str) -> None:
        """An id that resolves nowhere is certainly wrong only with every layer in view; one layer alone may rely on another."""
        if self.single_layer:
            self.note(f"{message} (unresolved here; may resolve against another layer)")
        else:
            self.error(message)


def mapping_entries(document: Any, key: str) -> list[dict[str, Any]]:
    value = document.get(key) if isinstance(document, dict) else None
    return [entry for entry in value if isinstance(entry, dict)] if isinstance(value, list) else []


def strings(value: Any) -> list[str]:
    return [str(item) for item in value] if isinstance(value, list) else []


def read_layer_yaml(path: Path, report: LintReport, invalid: set[Path]) -> Any:
    """A layer file's data; None when it is absent or malformed, which is reported once here so nothing downstream repeats it."""
    if not path.is_file():
        return None
    try:
        return yaml.safe_load(path.read_text(encoding="utf-8"))
    except yaml.YAMLError:
        report.error(f"{path.parent.name}/{path.name} is not valid YAML")
        invalid.add(path)
        return None


def schema_problem(name: str, document: Any, supported: int) -> str | None:
    """Why a layer's schema_version is unusable; an absent key means 1, an explicit null or false is refused."""
    version = declared_schema(document)
    if isinstance(version, bool) or not isinstance(version, int):
        return f"Layer '{name}' has a non-integer schema_version: '{json.dumps(version)}'"
    if version != supported:
        hint = "; run `tenon-layers migrate --layer DIR` to convert it" if version == 2 else ""
        return f"Layer '{name}' requires schema_version {version}, but this orchestrator supports {supported}{hint}"
    return None


def check_synced_layer(args: argparse.Namespace) -> None:
    """Fail unless a synced layer directory has a layer.yml named for its manifest entry and on the supported schema_version."""
    path = args.directory / "layer.yml"
    if not path.is_file():
        raise MachineError(f"Layer '{args.name}' is missing layer.yml")
    try:
        document = yaml.safe_load(path.read_text(encoding="utf-8"))
    except yaml.YAMLError as error:
        raise MachineError(f"Layer '{args.name}' layer.yml is not valid YAML") from error
    declared_name = document.get("name") if isinstance(document, dict) else None
    if str(declared_name or "") != args.name:
        raise MachineError(f"Layer '{args.name}' layer.yml name is '{declared_name or ''}'")
    problem = schema_problem(args.name, document, args.schema_version)
    if problem:
        raise MachineError(problem)


def load_lint_layer(path: Path, supported_schema: int, platforms: dict[str, tuple[str, ...]], priority: int | None, report: LintReport) -> LintLayer:
    """Read one layer's files, reporting a missing layer.yml, a wrong schema, malformed YAML, platform-less vars files and repeated ids."""
    name = path.name
    invalid: set[Path] = set()
    layer_document = read_layer_yaml(path / "layer.yml", report, invalid)
    if not (path / "layer.yml").is_file():
        report.error(f"[{name}] is missing layer.yml")
    elif path / "layer.yml" not in invalid:
        problem = schema_problem(name, layer_document, supported_schema)
        if problem:
            report.error(problem)
    documents = {stem: read_layer_yaml(path / f"{stem}.yml", report, invalid) for stem in ("capabilities", "questions", "vars", "presets")}
    vars_files: list[tuple[str, Any]] = [("vars.yml", documents["vars"])]
    for file in sorted((path / "vars").glob("*.yml")):
        vars_files.append((f"vars/{file.name}", read_layer_yaml(file, report, invalid)))
        if file.stem not in platforms:
            report.error(f"[{name}] vars/{file.name} names no platform (expected one of: {' '.join(platforms)})")
    layer = LintLayer(
        path, mapping_entries(documents["capabilities"], "capabilities"), mapping_entries(documents["questions"], "questions"),
        mapping_entries(documents["presets"], "presets"), vars_files, frozenset(invalid), priority,
    )
    for kind, entries in (("capability", layer.capabilities), ("question", layer.questions)):
        ids = [str(entry["id"]) for entry in entries if entry.get("id") is not None]
        repeated = sorted({i for i in ids if ids.count(i) > 1})
        if repeated:
            report.error(f"[{name}] {kind} id declared twice in this layer: {' '.join(repeated)}")
    return layer


def yaml_child(node: yaml.Node | None, key: str) -> yaml.Node | None:
    if isinstance(node, yaml.MappingNode):
        for key_node, value_node in node.value:
            if isinstance(key_node, yaml.ScalarNode) and key_node.value == key:
                return value_node
    return None


def yaml_items(node: yaml.Node | None) -> list[yaml.Node]:
    return list(node.value) if isinstance(node, yaml.SequenceNode) else []


def is_ambiguous_scalar(node: yaml.Node | None) -> bool:
    """An unquoted scalar that YAML 1.1 reads as a bool, float or non-decimal integer, which YAML 1.2 reads differently or not as a number."""
    return (
        isinstance(node, yaml.ScalarNode) and node.style is None
        and (
            node.tag == FLOAT_TAG
            or (node.tag in (BOOL_TAG, STR_TAG) and bool(YAML11_BOOL.fullmatch(node.value)))
            or (node.tag == INT_TAG and not PLAIN_DECIMAL.fullmatch(node.value))
        )
    )


def ambiguous_question_values(path: Path) -> list[tuple[str, str]]:
    """(question id, text) of each unquoted default or option value that is ambiguous; needs the node style, which loading discards."""
    found = []
    for question in yaml_items(yaml_child(yaml.compose(path.read_text(encoding="utf-8")), "questions")):
        question_id = yaml_child(question, "id")
        candidates = [yaml_child(question, "default")] + [yaml_child(option, "value") for option in yaml_items(yaml_child(question, "options"))]
        found += [(question_id.value if isinstance(question_id, yaml.ScalarNode) else "null", node.value) for node in candidates if is_ambiguous_scalar(node)]
    return found


def check_lint_layer(layer: LintLayer, layers: list[LintLayer], capability_ids: set[str], question_ids: set[str],
                platforms: dict[str, tuple[str, ...]], report: LintReport) -> None:
    """Every cross-reference and shape rule for one layer; an id is resolved against all `layers`, as at runtime."""
    name = layer.name
    managers = list(dict.fromkeys(manager for owned in platforms.values() for manager in owned))
    platform_names = " or ".join(platforms)
    capabilities = layer.capabilities

    def resolves(key: Any) -> bool:
        return any((other.path / "files" / str(key)).exists() or (other.path / "templates" / f"{key}.j2").exists() for other in layers)

    for kind, entries in (("capability", capabilities), ("question", layer.questions), ("preset", layer.presets)):
        for message in unknown_entry_keys(kind, name, entries):
            report.error(message)
    for c in capabilities:
        required = c.get("requires")
        if required and not isinstance(required, str):
            report.error(f"{lint_capability_label(name, c)} requires: must be a single capability id")
        elif required and required not in capability_ids:
            report.unresolved(f"[{name}] capability requires '{required}', which no layer declares")
    for c in capabilities:
        for key in c:
            if key in REMOVED_CAPABILITY_KEYS:
                report.error(f"{lint_capability_label(name, c)} uses removed key '{key}:' (see packages:/extensions: in the example layer)")
    for c in capabilities:
        for key in c:
            if key in ("packages", "extensions") and not isinstance(c[key], dict):
                report.error(f"{lint_capability_label(name, c)} {key}: must be a mapping of manager -> names")
    for c in capabilities:
        if isinstance(c.get("packages"), dict):
            for manager, names in c["packages"].items():
                if manager not in managers or not isinstance(names, str):
                    report.error(f"{lint_capability_label(name, c)} packages: key '{manager}' must be one of {' '.join(managers)}, with a string value")
    for c in capabilities:
        if isinstance(c.get("packages"), dict) and isinstance(c["packages"].get("uv"), str):
            for spec in UV_TEMPLATE.sub("/x", c["packages"]["uv"]).split(" "):
                if spec and not UV_SPEC.fullmatch(spec):
                    report.error(f"{lint_capability_label(name, c)} packages: uv spec '{spec}' must be a bare PyPI name, name@url or an absolute directory")
    config_rules = (
        (lambda entry: not ("src" in entry and "dest" in entry), "has a config: entry missing src: or dest:"),
        (lambda entry: "mode" in entry, "config: uses mode: -- replaced by 'executable: true'"),
        (lambda entry: "executable" in entry and not isinstance(entry["executable"], bool), "config: has a non-boolean executable:"),
        (lambda entry: "platform" in entry and not (isinstance(entry["platform"], str) and entry["platform"] in platforms),
         f"config: has a platform: that is not {platform_names}"),
    )
    for broken, problem in config_rules:
        for c in capabilities:
            if any(broken(entry) for entry in mapping_entries(c, "config")):
                report.error(f"{lint_capability_label(name, c)} {problem}")
    for c in capabilities:
        listed = c.get("platforms")
        if "platforms" in c and not (isinstance(listed, list) and listed and all(isinstance(p, str) and p in platforms for p in listed)):
            report.error(f"{lint_capability_label(name, c)} platforms: must be a non-empty list of {platform_names}")
    for c in capabilities:
        for entry in mapping_entries(c, "config"):
            if entry.get("src") is not None and not resolves(entry["src"]):
                report.unresolved(f"[{name}] config src '{entry['src']}' matches no files/{entry['src']} or templates/{entry['src']}.j2")
    for file_name, document in layer.vars_files:
        for entry in mapping_entries(document, "shell_config_files"):
            if entry.get("key") is not None and not resolves(entry["key"]):
                report.unresolved(f"[{name}] shell_config_files key '{entry['key']}' matches no files/{entry['key']} or templates/{entry['key']}.j2")
        for entry in mapping_entries(document, "editors"):
            if entry.get("capability") is not None and entry["capability"] not in capability_ids:
                report.unresolved(f"[{name}] editor '{entry.get('id')}' implies capability '{entry['capability']}', which no layer declares")
        for var in document if isinstance(document, dict) else []:
            if var in REMOVED_VARS:
                report.error(f"[{name}] {file_name} sets '{var}', which no role reads any more (see packages_baseline in the example layer)")
    for preset in layer.presets:
        for capability in strings(preset.get("capabilities")):
            if capability not in capability_ids:
                report.unresolved(f"[{name}] preset selects capability '{capability}', which no layer declares")
    for preset in layer.presets:
        answers = preset.get("answers")
        for question in answers if isinstance(answers, dict) else []:
            if str(question) not in question_ids:
                report.unresolved(f"[{name}] preset answers question '{question}', which no layer declares")
    for question in layer.questions:
        if "options_from" in question and (question.get("type") != "select" or question["options_from"] not in OPTION_SOURCES):
            report.error(f"[{name}] question '{question.get('id')}' options_from must be on a select and name one of {', '.join(OPTION_SOURCES)}")
        for option in mapping_entries(question, "options"):
            for capability in strings(option.get("implies")):
                if capability not in capability_ids:
                    report.unresolved(f"[{name}] question implies capability '{capability}', which no layer declares")
    questions_path = layer.path / "questions.yml"
    if questions_path.is_file() and questions_path not in layer.invalid:
        for question_id, value in ambiguous_question_values(questions_path):
            report.note(f"[{name}] question '{question_id}' value {value} is unquoted; YAML 1.1 reads it as a bool or number, so quote it")


def check_overrides(layers: list[LintLayer], platforms: dict[str, tuple[str, ...]], report: LintReport) -> None:
    """Overriding a scalar var is how layers combine, so it is a warning; two layers of one priority defining it differently is an error, as is an id or registry entry redefined without `override: true` (or marked with a stale one). `layers` run from lowest to highest priority."""
    priorities = {layer.name: layer.priority for layer in layers}
    findings: dict[str, bool] = {}

    def judge(kind: str, key: str, found: list[Definition]) -> None:
        for lower, higher in zip(found, found[1:]):
            if lower.layer != higher.layer and priorities[lower.layer] == priorities[higher.layer] and lower.value != higher.value:
                findings[f"{kind} '{key}' is defined differently at the same priority by {lower.layer} ({lower.file}) and {higher.layer} ({higher.file})"] = True
        overridden = list(dict.fromkeys(d.layer for d in found if d.layer != found[-1].layer))
        if overridden:
            findings.setdefault(f"{kind} '{key}' from {', '.join(overridden)} is overridden by {found[-1].layer}", False)

    def judge_entries(kind: str, key: str, found: list[Definition]) -> None:
        for index, higher in enumerate(found):
            lower = [d for d in found[:index] if d.layer != higher.layer]
            if not lower:
                if higher.value.get("override") is True:
                    findings[f"[{higher.layer}] {higher.file} {kind} '{key}' has override: true but no lower layer defines it"] = True
            elif {k: v for k, v in lower[-1].value.items() if k != "override"} != {k: v for k, v in higher.value.items() if k != "override"}:
                if priorities[lower[-1].layer] == priorities[higher.layer]:
                    findings[f"{kind} '{key}' is defined differently at the same priority by {lower[-1].layer} ({lower[-1].file}) and {higher.layer} ({higher.file})"] = True
                elif higher.value.get("override") is not True:
                    findings[f"{kind} '{key}' from {lower[-1].layer} is overridden by {higher.layer} without override: true"] = True

    for kind, (file, attribute) in ENTRY_FILES.items():
        for key, found in merge_entries([(layer.name, getattr(layer, attribute)) for layer in reversed(layers)], file).items():
            judge_entries(kind, key, found)
    for platform in platforms:
        result = merge_var_files(platform_var_files(layers, platform))
        for key, found in result.definitions.items():
            if all(isinstance(d.value, (str, int, float)) for d in found) and len({d.value for d in found}) > 1:
                judge("var", key, found)
        for finding in result.findings:
            if finding.needs_order:
                findings.setdefault(finding.message, True)
    for message, is_error in findings.items():
        if is_error:
            report.error(message)
        else:
            report.warn(message)


def platform_var_files(layers: list[LintLayer], platform: str) -> list[VarsFile]:
    """The vars files that apply on `platform`, layer by layer, for the merge."""
    return [
        VarsFile(layer.name, file_name, layer.priority, document)
        for layer in layers
        for file_name, document in layer.vars_files
        if file_name in ("vars.yml", f"vars/{platform}.yml") and isinstance(document, dict)
    ]


def check_var_shapes(layers: list[LintLayer], platforms: dict[str, tuple[str, ...]], report: LintReport) -> None:
    """The errors of a vars file that need no layer order: nulls, retired or unknown keys, malformed entries, untyped lists and dicts."""
    found = {finding.message for platform in platforms for finding in merge_var_files(platform_var_files(layers, platform)).findings if not finding.needs_order}
    for message in found:
        report.error(message)


def check_offerable(layers: list[LintLayer], platforms: dict[str, tuple[str, ...]], order_known: bool, report: LintReport) -> None:
    """A requires cycle, and a capability (or a preset naming one) offerable on no platform, judged on the winning declaration of each id.

    Without a known order the winner of an id several layers declare is arbitrary, so such ids are left out of the platform check.
    """
    winners = winning_entries(merge_entries([(layer.name, layer.capabilities) for layer in reversed(layers)], "capabilities.yml"))
    usable = [c for c in winners if capability_shape_problem(c) is None]
    cycle = find_requires_cycle({c["id"]: text(c.get("requires")) for c in usable})
    if cycle:
        report.error("requires cycle: " + " -> ".join(cycle))
    declared_in = Counter(str(c["id"]) for layer in layers for c in layer.capabilities if c.get("id"))
    checked = [c for c in usable if order_known or declared_in[c["id"]] == 1]
    offered = narrow_by_requires({c["id"]: capability_platforms(c, platforms) for c in checked}, {c["id"]: c.get("requires") for c in checked})
    dead = sorted(capability for capability, where in offered.items() if not where)
    for capability in dead:
        report.error(f"capability '{capability}' is offerable on no platform: its platforms and those of what it requires share none")
    for layer in layers:
        for preset in layer.presets:
            for capability in strings(preset.get("capabilities")):
                if capability in dead:
                    report.error(f"[{layer.name}] preset selects capability '{capability}', which is offerable on no platform")


def check_config_dests(layers: list[LintLayer], platforms: dict[str, tuple[str, ...]], machine: Machine | None, report: LintReport) -> None:
    """Two capabilities deploying config to one dest: an error when both are active on the machine (selected or implied) on a platform, else a warning, as they may be alternatives behind one question.

    Judged on the winning declaration of each id, and without a machine (so no layer order) only on ids one layer declares.
    """
    declared_in = Counter(str(c["id"]) for layer in layers for c in layer.capabilities if c.get("id"))
    names = [layer.name for layer in layers]
    winners = sorted(
        (c for c in winning_entries(merge_entries([(layer.name, layer.capabilities) for layer in reversed(layers)], "capabilities.yml"))
         if capability_shape_problem(c) is None and (machine is not None or declared_in[c["id"]] == 1)),
        key=lambda c: names.index(c["layer"]),
    )
    if machine is None:
        for message in config_dest_conflicts(winners, platforms, None, None):
            report.warn(f"{message}; fine if they are alternatives, an error once a machine has both active")
        return
    questions = winning_entries(merge_entries([(layer.name, layer.questions) for layer in reversed(layers)], "questions.yml"))
    for platform in platforms:
        options = merge_var_files(platform_var_files(layers, platform)).option_sources
        active = set(machine.selected_capabilities) | implied_capabilities([derive_options(q, options) for q in questions], machine.answers)
        for message in config_dest_conflicts(winners, platforms, platform, active):
            report.error(message)


def lint(args: argparse.Namespace) -> None:
    """Check that capabilities, questions and presets resolve against each other, as `tenon-layers lint` reports.

    One --layer is judged alone; --cache judges the layers machine.yml lists, lowest priority first, or every layer in the cache by name when no machine.yml is given.
    """
    platforms = platform_managers()
    report = LintReport(single_layer=args.layer is not None)
    if args.machine is not None and not args.machine.is_file():
        raise MachineError(f"No such machine file: {args.machine}")
    ordered = args.machine is not None
    priorities = {layer.name: layer.priority for layer in load_machine(args.machine).layers} if ordered else {}
    if args.layer is not None:
        if not args.layer.is_dir():
            raise MachineError(f"No such layer directory: {args.layer}")
        directories = [args.layer]
    elif args.cache is not None:
        if not args.cache.is_dir():
            raise MachineError(f"No such layer cache: {args.cache}")
        if ordered:
            declared = layers_by_priority(load_machine(args.machine).layers)
            if not declared:
                raise MachineError(f"No layers in {args.machine}")
            directories = [args.cache / layer.name for layer in declared]
            for directory in directories:
                if not directory.is_dir():
                    report.error(f"[{directory.name}] is in {args.machine} but not in the cache {args.cache}; run `tenon layers sync`")
            directories = [directory for directory in directories if directory.is_dir()]
        else:
            directories = sorted(d for d in args.cache.iterdir() if (d / "layer.yml").is_file())
            if not directories:
                raise MachineError(f"No layers found in {args.cache}")
            report.note("no --machine, so the layer order is unknown: layers are read by name, overrides are not noted, and ids declared in several layers are not checked for platforms")
    else:
        raise MachineError("lint needs --cache DIR or --layer DIR")

    layers = [load_lint_layer(directory, args.schema_version, platforms, priorities.get(directory.name), report) for directory in directories]
    capability_ids = [str(c["id"]) for layer in layers for c in layer.capabilities if c.get("id") is not None]
    question_ids = [str(q["id"]) for layer in layers for q in layer.questions if q.get("id") is not None]
    for layer in layers:
        check_lint_layer(layer, layers, set(capability_ids), set(question_ids), platforms, report)
    check_var_shapes(layers, platforms, report)
    if ordered:
        check_overrides(layers, platforms, report)
    check_offerable(layers, platforms, ordered, report)
    check_config_dests(layers, platforms, load_machine(args.machine) if ordered else None, report)
    if ordered or args.layer is not None:
        lint_answers = load_machine(args.machine).answers if ordered else {}
        winners = winning_entries(merge_entries([(layer.name, layer.questions) for layer in reversed(layers)], "questions.yml"))
        capabilities = [c for c in winning_entries(merge_entries([(layer.name, layer.capabilities) for layer in reversed(layers)], "capabilities.yml")) if capability_shape_problem(c) is None]
        offered = narrow_by_requires({c["id"]: capability_platforms(c, platforms) for c in capabilities}, {c["id"]: c.get("requires") for c in capabilities})
        snippet_problems: dict[str, None] = {}
        for platform in platforms:
            result = merge_var_files(platform_var_files(layers, platform))
            hidden = unoffered(offered, platform)
            for problem in dict.fromkeys(select_problems(winners, result.option_sources, result.entry_definitions, hidden, platform, lint_answers)):
                report.error(problem)
            for problem in snippet_disables([layer.path for layer in layers], result.entry_definitions)[1]:
                snippet_problems[problem] = None
        for problem in snippet_problems:
            report.error(problem)

    in_a_preset = {capability for layer in layers for preset in layer.presets for capability in strings(preset.get("capabilities"))}
    uncovered = sorted(set(capability_ids) - in_a_preset)
    if uncovered:
        report.note(f"{len(uncovered)} capability(ies) in no preset: {' '.join(uncovered)}")
    if args.machine is not None:
        for selected in load_machine(args.machine).selected_capabilities:
            if selected not in capability_ids:
                report.error(f"[machine] selected_capabilities names '{selected}', which no layer declares")
    if report.errors:
        raise MachineError(f"{report.errors} cross-reference problem(s)")
    print(f"  ok  {len(capability_ids)} capabilities, {len(question_ids)} questions: all references resolve")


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
    print(json.dumps({"schema": SCHEMA, **payload}, default=str) if args.json else summary)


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
            for layer in layers_by_priority(load_machine(args.manifest).layers)]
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


def shorten(value: Any) -> str:
    rendered = json.dumps(value, default=str)
    return rendered if len(rendered) <= VALUE_WIDTH else rendered[:VALUE_WIDTH - 1] + "…"


def provenance(layers: list[Path], priorities: dict[str, int], platform: str, schema_version: int, machine_file: Path) -> list[Provenance]:
    """Every capability, question, preset, top-level var, registry entry (`<var>[<key>]`), config file (`file:<key>`) and shell snippet (`snippet:<filename>`) with the definitions the merges behind apply recorded; `layers` lowest priority first."""
    merged_vars = layer_vars(layers, priorities, platform, schema_version, machine_file)
    entries = {
        "capability": merge_entries(layer_entries(layers[::-1], "capabilities.yml", "capabilities", strict=True), "capabilities.yml"),
        "question": question_registry(layers)[1],
        "preset": merge_entries(layer_entries(layers[::-1], "presets.yml", "presets", strict=True), "presets.yml"),
    }
    order = {layer.name: index for index, layer in enumerate(layers)}

    def snippet_definitions(key: str, found: list[Definition]) -> list[Definition]:
        """A snippet's files and its `shell_snippets` entries together, by layer order; a layer's file comes before its own entry."""
        entry = merged_vars.entry_definitions.get(f"shell_snippets[{key.removeprefix('snippet:')}]", []) if key.startswith("snippet:") else []
        return sorted([*found, *entry], key=lambda definition: order[definition.layer])

    return [Provenance("var", key, merged_vars.values[key], found) for key, found in merged_vars.definitions.items()] + [
        Provenance("entry", key, found[-1].value, found) for key, found in merged_vars.entry_definitions.items()
    ] + [
        Provenance(kind, id_, found[-1].value, found) for kind, declared in entries.items() for id_, found in declared.items()
    ] + [
        Provenance(key.split(":")[0], key, found[-1].value, found)
        for key, sourced in merge_sources(layers).items() for found in [snippet_definitions(key, sourced)]
    ]


def explain(args: argparse.Namespace) -> None:
    """Show where a capability, question, preset or var came from: the winner first, then each definition it overrode."""
    machine_layers = layers_by_priority(load_machine(args.manifest).layers)
    layers = [args.cache / layer.name for layer in machine_layers]
    priorities = {layer.name: layer.priority for layer in machine_layers}
    matches = [p for p in provenance(layers, priorities, args.platform, args.schema_version, args.manifest) if p.key == args.key]
    if not matches:
        raise MachineError(f"nothing named '{args.key}': no layer declares a capability, question or preset with that id, sets that var or supplies that `file:<key>` or `snippet:<name>`", EXIT_USAGE)
    lines = []
    for match in matches:
        lines.append(f"{match.kind} '{match.key}' = {shorten(match.value)}")
        lines += [f"  {'*' if rank == 0 else ' '} {d.layer}  {d.file}  {d.action}  {shorten(d.value)}" for rank, d in enumerate(reversed(match.definitions))]
    payload = [{"kind": m.kind, "value": m.value, "definitions": [asdict(d) for d in reversed(m.definitions)]} for m in matches]
    report(args, {"key": args.key, "matches": payload}, "\n".join(lines))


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
    """Validated up front so a typo changes nothing; a stale id already selected may still be deselected."""
    machine = load_machine(args.manifest)
    ids = list(dict.fromkeys(args.ids))
    known = {c["id"]: c for c in read_registry(args)}
    for capability in ids:
        if add and capability in known and not known[capability]["offerable"]:
            raise MachineError(f"capability '{capability}' is not offerable on {args.platform}: it targets {', '.join(known[capability]['platforms'])}", EXIT_USAGE)
        if capability not in known and (add or capability not in machine.selected_capabilities):
            raise MachineError(f"no layer declares capability '{capability}'", EXIT_USAGE)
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


def plan_from_file(path: Path, questions: list[dict[str, Any]], talk: bool) -> SetupPlan:
    """A partial file is valid: unanswered questions take their layer default (recorded, so no marker reaches Ansible) and an empty file selects nothing."""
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
    declared = {q["id"] for q in questions}
    defaults = {q["id"]: q["default"] for q in questions if q["default"] and q["id"] not in answers}
    return SetupPlan({**defaults, **{k: v for k, v in answers.items() if k in declared}}, selected, tuple(k for k in answers if k not in declared))


def plan_setup(args: argparse.Namespace) -> SetupPlan:
    machine = load_machine(args.manifest)
    menus = merged(args)
    talk = not args.json
    if talk:
        describe_menus(args, menus)
    if args.answers is not None:
        return plan_from_file(args.answers, menus["questions"], talk)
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
    manifest_only = ArgumentParser(add_help=False)
    manifest_only.add_argument("--manifest", type=Path, required=True)
    registry_source = ArgumentParser(add_help=False, parents=[manifest_only])
    registry_source.add_argument("--cache", type=Path, required=True)
    registry_source.add_argument("--platform", required=True)
    registry_source.add_argument("--homebrew-prefix", required=True)
    merged_source = ArgumentParser(add_help=False, parents=[registry_source])
    merged_source.add_argument("--schema-version", type=int, required=True)
    commands.add_parser("merged", parents=[merged_source], help="the merged capabilities, questions and presets, as bootstrap.sh offers them").set_defaults(
        run=lambda args: print(json.dumps(merged(args))))
    commands.add_parser("registry", parents=[registry_source], help="the merged capability registry with where each is offerable, as `tenon capabilities --json` prints it").set_defaults(run=registry)
    engine = commands.add_parser("engine-registry", help="write the capability registry the engine's core role loads as vars")
    engine.add_argument("--manifest", type=Path, required=True)
    engine.add_argument("--cache", type=Path, required=True)
    engine.add_argument("--platform", required=True)
    engine.add_argument("--out", type=Path, required=True)
    engine.set_defaults(run=engine_registry)
    engine_merge = commands.add_parser("engine-layers", help="write the layer order, merged layer vars and question registry the engine's core role loads as vars")
    engine_merge.add_argument("--manifest", type=Path, required=True)
    engine_merge.add_argument("--cache", type=Path, required=True)
    engine_merge.add_argument("--platform", required=True)
    engine_merge.add_argument("--schema-version", type=int, required=True)
    engine_merge.add_argument("--out", type=Path, required=True)
    engine_merge.set_defaults(run=engine_layers)
    check = commands.add_parser("lint", help="check that capabilities, questions and presets resolve against each other")
    check.add_argument("--layer", type=Path)
    check.add_argument("--cache", type=Path)
    check.add_argument("--machine", type=Path, help="machine.yml: orders the cache's layers and has its selections checked")
    check.add_argument("--schema-version", type=int, required=True)
    check.set_defaults(run=lint)
    migrating = commands.add_parser("migrate", help="rewrite a schema 2 layer as schema 3 (diff without --write)")
    migrating.add_argument("--layer", type=Path, required=True)
    migrating.add_argument("--write", action="store_true")
    migrating.set_defaults(run=migrate)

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
    command("explain", [environment], explain, "where a capability, question, preset or var came from, and what it overrode").add_argument("key")
    reply = command("answer", [environment], answer, "record the answer to a question")
    reply.add_argument("key")
    reply.add_argument("value")
    command("select", [registry_source], lambda args: change_selection(args, add=True), "add capability ids to the selection").add_argument("ids", nargs="+")
    command("deselect", [registry_source], lambda args: change_selection(args, add=False), "remove capability ids from the selection").add_argument("ids", nargs="+")
    command("validate", [manifest_only], validate, "check every layer entry of the manifest")
    prompts = command("setup", [environment], setup, "prompt for the layers or for the answers and capability selection, then record them")
    prompts.add_argument("--stage", choices=("layers", "answers"), default="answers")
    prompts.add_argument("--answers", type=Path)
    prompts.add_argument("--preset")
    prompts.add_argument("--plan-out", type=Path)
    command("setup-commit", [environment], setup_commit, "record the plan `setup --plan-out` wrote").add_argument("--plan", type=Path, required=True)
    command("layer-name", [], lambda args: check_layer_name(args.name, EXIT_USAGE), "check a layer name").add_argument("name")
    synced = command("check-layer", [], check_synced_layer, "check a synced layer's layer.yml: its name and schema_version")
    synced.add_argument("name")
    synced.add_argument("directory", type=Path)
    synced.add_argument("--schema-version", type=int, required=True)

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
