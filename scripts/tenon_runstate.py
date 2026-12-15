#!/usr/bin/env python3
"""Read-only views of the run state that the `tenon` command prints: status, progress, history, version and the run logs.

Standard library only. Output is JSON with a top-level `schema` under --json and plain text otherwise;
a bad argument is a message on stderr and exit 64. Why this is its own module: "Run state module" in docs/architecture.md.
"""

from __future__ import annotations

import argparse
import fcntl
import json
import re
import subprocess
import sys
import time
from collections import deque
from dataclasses import asdict, dataclass
from datetime import datetime
from pathlib import Path
from typing import Any, NoReturn

SCHEMA = 1
EXIT_USAGE = 64
STALLED_AFTER_SECONDS = 300
UPGRADE_BEHIND_DAYS = 3
SECONDS_PER_DAY = 86400
PROGRESS_TAIL_LINES = 20
PROGRESS_BAR_WIDTH = 20
DEFAULT_HISTORY_ROWS = 20
DEFAULT_LOG_LINES = 100
STAMP_FORMAT = "%Y-%m-%dT%H:%M:%S%z"
ORPHAN_KEYS = ("orphans", "package_orphans", "unselected_packages")
STATE_SCHEMA_CONSTANTS = {
    "last_run": "STATE_SCHEMA_VERSION",
    "manifest": "MANIFEST_SCHEMA_VERSION",
    "history": "HISTORY_SCHEMA_VERSION",
    "progress": "PROGRESS_SCHEMA_VERSION",
}
CORE_VERSION = re.compile(r".*core ([^\]]*)\]")
REPO_OWNER = re.compile(r"^.*[:/]([^:/]*)/[^/]*$")
WHOLE_NUMBER = re.compile(r"[0-9]+")

Row = dict[str, Any]


class UsageError(Exception):
    pass


@dataclass(frozen=True)
class CurrentRun:
    run_id: str | None
    mode: str | None
    pid: int
    started: str | None
    log: str | None
    phase: str
    task: str | None
    n: int
    total: int | None
    indeterminate: bool


@dataclass(frozen=True)
class Status:
    last_run: Row | None
    last_success: str
    days_since_success: int | None
    days_since_upgrade_success: int | None
    orphans: int
    stale_after_days: int
    warnings: tuple[str, ...]
    @property
    def stale(self) -> bool:
        return self.days_since_success is not None and self.days_since_success >= self.stale_after_days


@dataclass(frozen=True)
class Component:
    pinned: str
    installed: str


@dataclass(frozen=True)
class Version:
    commit: str
    branch: str
    owner: str
    repo_url: str
    python: Component
    ansible_core: Component
    mitogen: Component
    layer_schema: int
    state_schemas: dict[str, int | None]

    @property
    def behind(self) -> bool | None:
        """Whether the installed runtime lags its pins; None when a pin cannot be read."""
        if not all(c.pinned for c in (self.python, self.ansible_core, self.mitogen)):
            return None
        python_matches = self.python.installed == self.python.pinned or self.python.installed.startswith(self.python.pinned + ".")
        return not (python_matches and self.ansible_core.installed == self.ansible_core.pinned
                    and self.mitogen.installed == self.mitogen.pinned)


def read_lines(path: Path) -> list[str]:
    """The lines of a file, none when it cannot be read."""
    try:
        lines = path.read_text(encoding="utf-8", errors="replace").split("\n")
    except OSError:
        return []
    return lines[:-1] if lines[-1] == "" else lines


def parse_object(line: str) -> Row | None:
    """The JSON object on one line; None for anything else, such as a half-written line."""
    try:
        value = json.loads(line)
    except ValueError:
        return None
    return value if isinstance(value, dict) else None


def read_object(path: Path) -> Row | None:
    try:
        return parse_object(path.read_text(encoding="utf-8"))
    except OSError:
        return None


def modified_epoch(path: Path) -> int:
    try:
        return int(path.stat().st_mtime)
    except OSError:
        return 0


def live_lock_pid(lock: Path) -> int | None:
    """The pid in run.lock while a process holds its flock; None when no run is in progress (docs/architecture.md, "Run lock")."""
    try:
        with lock.open() as stream:
            try:
                fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                holder = stream.read().strip()
                return int(holder) if WHOLE_NUMBER.fullmatch(holder) else None
    except OSError:
        pass
    return None


def current_run(progress: Path, lock: Path, now: int) -> CurrentRun | None:
    """The run in progress: only a live lock says so, and progress.jsonl describes it only once its run id carries the lock holder's pid."""
    pid = live_lock_pid(lock)
    if pid is None:
        return None
    lines = read_lines(progress)
    head = parse_object(lines[0]) if lines else None
    if head is None or not str(head.get("run_id") or "").startswith(f"{pid}-"):
        head = {}
    phase, last_task = "launching", {}
    if head.get("event") == "start":
        phase = "stalled" if now - modified_epoch(progress) > STALLED_AFTER_SECONDS else "running"
        tasks = [row for row in map(parse_object, lines[-PROGRESS_TAIL_LINES:]) if row is not None and row.get("event") == "task"]
        last_task = tasks[-1] if tasks else {}
    n = last_task.get("n") if isinstance(last_task.get("n"), int) else 0
    task = last_task.get("task")
    total = head.get("total_estimate") if isinstance(head.get("total_estimate"), int) else None
    return CurrentRun(
        run_id=head.get("run_id"), mode=head.get("mode"), pid=pid, started=head.get("started"), log=head.get("log"),
        phase=phase, task=task if isinstance(task, str) and task else None, n=n, total=total,
        indeterminate=total is None or n > total,
    )


def read_stamp(path: Path) -> str:
    """The stamp in a success file with its whitespace stripped; empty when the file is missing."""
    try:
        return "".join(path.read_text(encoding="utf-8", errors="replace").split())
    except OSError:
        return ""


def days_since(stamp: str, now: int) -> int | None:
    """Whole days since a stamp; None when there is none or it does not parse."""
    try:
        then = int(datetime.strptime(stamp, STAMP_FORMAT).timestamp())
    except ValueError:
        return None
    return int((now - then) / SECONDS_PER_DAY)


def count_orphans(manifest: Path) -> int:
    """Stored orphans only: `brew list` is too slow for a command a UI polls."""
    document = read_object(manifest) or {}
    return sum(len(document[key]) for key in ORPHAN_KEYS if isinstance(document.get(key), list))


def read_status(last_run: Path, manifest: Path, last_success: Path, upgrade_success: Path, stale_after_days: int, now: int) -> Status:
    stamp = read_stamp(last_success)
    last = read_object(last_run)
    # A missing file means no run yet; one that exists but does not parse is a fault to show, not an empty state.
    warnings = (f"{last_run} is unreadable, so the last run cannot be shown",) if last is None and last_run.exists() else ()
    return Status(
        last_run=last, last_success=stamp, days_since_success=days_since(stamp, now),
        days_since_upgrade_success=days_since(read_stamp(upgrade_success), now), orphans=count_orphans(manifest),
        stale_after_days=stale_after_days, warnings=warnings,
    )


def shown(value: Any) -> str:
    """A field as text; absent and false read as empty."""
    return "" if value is None or value is False else str(value)


def task_lines(entries: Any) -> list[str]:
    """One line per recorded task; `dest` is optional, so a task with neither it nor `item` has no arrow."""
    lines = []
    for entry in entries if isinstance(entries, list) else []:
        if isinstance(entry, dict):
            where = shown(entry.get("dest") or entry.get("item"))
            lines.append(f"  - {shown(entry.get('task'))}" + (f"  →  {where}" if where else ""))
    return lines


def last_run_lines(last: Row) -> list[str]:
    duration = shown(last.get("duration_seconds"))
    lines = [f"Last run:  {shown(last.get('mode')) or '?'} — {shown(last.get('result')) or '?'} at {shown(last.get('finished')) or '?'}"
             + (f" ({duration}s)" if duration else "")]
    if last.get("partial") is True:
        lines.append("           (partial run — only part of the configuration was evaluated)")

    # `changed` is the length of the recorded list, not totals.changed: Ansible counts a looped task once.
    changed = last.get("changed")
    changed_count = len(changed) if isinstance(changed, list) else 0
    if changed_count:
        lines.append(f"Drift:     {changed_count} task(s) would change:" if last.get("mode") == "check" else f"Changed:   {changed_count} task(s):")
        lines += task_lines(changed)
        if last.get("truncated") is True:
            lines.append("  … list truncated")
    else:
        lines.append("Drift:     none")

    merge = last.get("merge")
    bypassed = merge.get("lock_bypass") if isinstance(merge, dict) else None
    if isinstance(bypassed, list) and bypassed:
        lines.append(f"Locks bypassed: {len(bypassed)} (`tenon explain {shown(bypassed[0]).removeprefix('answer:')}`)")
    totals = last.get("totals")
    failed_count = totals.get("failed") if isinstance(totals, dict) else None
    if isinstance(failed_count, int) and failed_count > 0:
        lines.append(f"Failed:    {failed_count} task(s):")
        lines += task_lines(last.get("failed"))
        lines.append("           Run `tenon log` for the detail.")
    return lines


def status_text(status: Status) -> str:
    if status.last_run is not None:
        lines = last_run_lines(status.last_run)
    elif status.warnings:
        lines = [f"Warning: {status.warnings[0]}"]
    else:
        return "No run recorded yet. Run `tenon check` to populate it."

    if status.orphans > 0:
        lines.append(f"Orphans:   {status.orphans} file(s) or package(s) no longer managed but still present")
        lines.append("           See `tenon orphans`. Nothing is removed unless you confirm it.")

    days = status.days_since_success
    if days is None:
        lines.append("Sync:      no successful scheduled run recorded yet")
    elif status.stale:
        lines.append(f"Sync:      STALE — last successful scheduled run was {days} day(s) ago")
    else:
        lines.append(f"Sync:      ok — last successful scheduled run {days} day(s) ago")
    upgrade_days = status.days_since_upgrade_success
    if upgrade_days is not None and upgrade_days >= UPGRADE_BEHIND_DAYS:
        lines.append(f"Upgrade:   BEHIND — last successful scheduled upgrade was {upgrade_days} day(s) ago (see `tenon log --list`)")
    return "\n".join(lines)


def status_json(status: Status, current: CurrentRun | None, schedule: dict[str, str] | None) -> Row:
    payload: Row = {
        "schema": SCHEMA,
        "current_run": asdict(current) if current else None,
        "last_success": status.last_success or None,
        "days_since_success": status.days_since_success,
        "stale": status.stale,
        "schedule": schedule,
        "days_since_upgrade_success": status.days_since_upgrade_success,
        "orphans": status.orphans,
        "last_run": status.last_run,
    }
    if status.warnings:
        payload["warnings"] = list(status.warnings)
    return payload


def progress_text(progress: Path, lock: Path, now: int) -> str:
    if not progress.is_file():
        return "No run has recorded progress yet."
    lines = read_lines(progress)
    head = parse_object(lines[0]) if lines else None
    last = parse_object(lines[-1]) if lines else None
    mode = shown((head or {}).get("mode"))
    total = (head or {}).get("total_estimate")
    total = total if isinstance(total, int) else 0
    # A half-written last line leaves n unknown, not zero.
    n = None if last is None else (last["n"] if isinstance(last.get("n"), int) else 0)
    task = shown((last or {}).get("task"))

    if last is not None and last.get("event") == "end" and last.get("result"):
        return f"Not running. Last run: {mode} — {last['result']} ({shown(last.get('tasks'))} task(s))"
    # No end marker does not mean live: the run may have been killed, and only the lock tells the two apart.
    if live_lock_pid(lock) is None:
        return f"Not running. The last run ({mode}) was interrupted at task {n or 0}."
    if (head or {}).get("event") == "launching":
        return f"{mode}  starting — syncing layers and fetching the orchestrator"
    age = now - modified_epoch(progress)
    if age > STALLED_AFTER_SECONDS:
        return f"Stalled — no progress for {age // 60}m, at task {'?' if n is None else n}.\n  last: {task}"
    at = "" if n is None else n
    if total > 0:
        # The estimate is the previous run of this mode, so clamp rather than render past 100%.
        percent = min(100, 100 * (n or 0) // total)
        bar = "#" * (percent * PROGRESS_BAR_WIDTH // 100) + "." * (PROGRESS_BAR_WIDTH - percent * PROGRESS_BAR_WIDTH // 100)
        return f"{mode}  [{bar}] {percent}%  {at}/{total}\n  now: {task}"
    return f"{mode}  task {at} (no estimate yet — needs one completed run of this mode)\n  now: {task}"


def history_rows(history: Path, count: int) -> list[Row]:
    """The last `count` lines of history.jsonl that are complete JSON objects: a half-written line costs only itself."""
    lines = read_lines(history)[-count:] if count else []
    return [row for row in map(parse_object, lines) if row is not None]


def history_text(rows: list[Row]) -> str:
    def cell(row: Row, key: str) -> str:
        return shown(row.get(key)) or "?"

    lines = ["{:<26} {:<8} {:<8} {:>8} {:>8} {:>9}".format("FINISHED", "MODE", "RESULT", "CHANGED", "FAILED", "DURATION")]
    for row in rows:
        mode = cell(row, "mode") + ("*" if row.get("partial") is True else "")
        lines.append("{:<26} {:<8} {:<8} {:>8} {:>8} {:>8}s".format(
            cell(row, "finished"), mode, cell(row, "result"), cell(row, "changed"), cell(row, "failed"), cell(row, "duration_seconds")))
    return "\n".join(lines) + "\n\n* = partial run (narrowed by tags or arguments)"


def read_state_schemas(callback: Path) -> dict[str, int | None]:
    """The schema versions the callback plugin defines, the one place that does; read as text because the plugin imports ansible."""
    try:
        source = callback.read_text(encoding="utf-8")
    except OSError:
        source = ""
    found = {}
    for key, constant in STATE_SCHEMA_CONSTANTS.items():
        match = re.search(rf"^{constant} = ([0-9]+)$", source, re.MULTILINE)
        found[key] = int(match.group(1)) if match else None
    return found


def read_pin(runtime_yml: Path, key: str) -> str:
    """One of the flat scalars of runtime.yml; empty when absent."""
    try:
        match = re.search(rf"^{key}:[ \t]*[\"']?([^\"'#\s]*)", runtime_yml.read_text(encoding="utf-8"), re.MULTILINE)
    except OSError:
        return ""
    return match.group(1) if match else ""


def command_output(command: list[str]) -> str:
    """What a command printed, empty when it cannot run: a missing or broken runtime reads as not installed, whatever its exit status."""
    try:
        return subprocess.run(command, capture_output=True, text=True, errors="replace", check=False).stdout.strip()
    except OSError:
        return ""


def read_version(pull_dir: Path, runtime_py: Path, runtime_bin: Path, repo_url: str, branch: str, layer_schema: int) -> Version:
    pins = {key: read_pin(pull_dir / "runtime.yml", key) for key in ("python", "ansible_core", "mitogen")}
    ansible_banner = command_output([str(runtime_bin / "ansible"), "--version"]).split("\n")[0]
    core = CORE_VERSION.match(ansible_banner)
    owner = REPO_OWNER.match(repo_url)
    return Version(
        commit=command_output(["git", "-C", str(pull_dir), "rev-parse", "HEAD"]), branch=branch, owner=owner.group(1) if owner else "",
        repo_url=repo_url,
        python=Component(pins["python"], command_output([str(runtime_py), "-c", "import platform; print(platform.python_version())"])),
        ansible_core=Component(pins["ansible_core"], core.group(1) if core else ""),
        mitogen=Component(pins["mitogen"], command_output([str(runtime_py), "-c", "import mitogen; print('.'.join(str(p) for p in mitogen.__version__))"])),
        layer_schema=layer_schema, state_schemas=read_state_schemas(pull_dir / "callback_plugins" / "tenon_state.py"),
    )


def version_text(version: Version) -> str:
    lines = [
        f"Engine:    {version.commit[:12]}{' ' if version.commit else ''}({version.branch}, {version.owner or '?'})",
        f"Python:    {version.python.installed or 'missing'} (pinned {version.python.pinned or '?'})",
        f"ansible:   {version.ansible_core.installed or 'missing'} (pinned {version.ansible_core.pinned or '?'})",
        f"mitogen:   {version.mitogen.installed or 'missing'} (pinned {version.mitogen.pinned or '?'})",
    ]
    if version.behind:
        lines.append("Runtime:   BEHIND its pins — run `tenon apply --tags runtime`")
    lines.append(f"Layer schema: {version.layer_schema}")
    return "\n".join(lines)


def version_json(version: Version) -> Row:
    def component(c: Component) -> Row:
        return {"pinned": c.pinned or None, "installed": c.installed or None}

    return {
        "schema": SCHEMA,
        "engine": {"commit": version.commit or None, "branch": version.branch or None, "owner": version.owner or None,
                   "repo_url": version.repo_url or None},
        "runtime": {"python": component(version.python), "ansible_core": component(version.ansible_core),
                    "mitogen": component(version.mitogen), "behind": version.behind},
        "layer_schema_version": version.layer_schema,
        "state_schemas": version.state_schemas,
    }


def log_mode(log: Path) -> str:
    """The mode in `YYYYmmdd-HHMMSS-<mode>.log`."""
    parts = log.name.split("-", 2)
    return (parts[2] if len(parts) == 3 else log.name).removesuffix(".log")


def emit(payload: Row) -> None:
    print(json.dumps(payload))


def show_status(args: argparse.Namespace) -> None:
    now = int(time.time())
    status = read_status(args.last_run, args.manifest, args.last_success, args.upgrade_success, args.stale_after_days, now)
    if not args.json:
        print(status_text(status))
        return
    schedule = {"upgrade": args.schedule[0], "check": args.schedule[1]} if args.schedule else None
    emit(status_json(status, current_run(args.progress, args.lock, now), schedule))


def show_progress(args: argparse.Namespace) -> None:
    now = int(time.time())
    if not args.json:
        print(progress_text(args.progress, args.lock, now))
        return
    lines = read_lines(args.progress)
    current = current_run(args.progress, args.lock, now)
    emit({"schema": SCHEMA, "current_run": asdict(current) if current else None,
          "head": parse_object(lines[0]) if lines else None, "last": parse_object(lines[-1]) if lines else None})


def show_history(args: argparse.Namespace) -> None:
    words = [word for word in args.rest if word != "--json"]
    count = words[-1] if words else str(DEFAULT_HISTORY_ROWS)
    if not WHOLE_NUMBER.fullmatch(count):
        raise UsageError(f"history: expected a number, got '{count}'")
    if "--json" in args.rest:
        emit({"schema": SCHEMA, "entries": history_rows(args.history, int(count))})
    elif not args.history.is_file():
        print("No history yet. It is appended to by every run.")
    else:
        print(history_text(history_rows(args.history, int(count))))


def show_version(args: argparse.Namespace) -> None:
    version = read_version(args.pull_dir, args.runtime_py, args.runtime_bin, args.repo_url, args.repo_branch, args.layer_schema_version)
    if args.json:
        emit(version_json(version))
    else:
        print(version_text(version))


def show_log(args: argparse.Namespace) -> None:
    """Log names are `YYYYmmdd-HHMMSS-<mode>.log`, so name order is chronological."""
    first = args.rest[0] if args.rest else str(DEFAULT_LOG_LINES)
    as_json = first == "--list" and args.rest[1:2] == ["--json"]
    logs = sorted((log for log in args.log_dir.glob("*.log") if log.is_file()), key=lambda log: log.name, reverse=True)
    if not logs and as_json:
        emit({"schema": SCHEMA, "logs": []})
    elif not logs:
        print(f"No logs yet in {args.log_dir}")
    elif as_json:
        emit({"schema": SCHEMA, "logs": [{"path": str(log), "mode": log_mode(log)} for log in logs]})
    elif first == "--list":
        print("\n".join(str(log) for log in logs))
    elif not WHOLE_NUMBER.fullmatch(first):
        raise UsageError(f"log: expected a number, got '{first}'")
    else:
        print(f"── {logs[0]}\n")
        with logs[0].open("rb") as stream:
            tail = deque(stream, maxlen=int(first))
        sys.stdout.flush()
        sys.stdout.buffer.write(b"".join(tail))
        sys.stdout.buffer.flush()


class ArgumentParser(argparse.ArgumentParser):
    def error(self, message: str) -> NoReturn:
        self.print_usage(sys.stderr)
        print(f"{self.prog}: error: {message}", file=sys.stderr)
        sys.exit(EXIT_USAGE)


def main() -> None:
    parser = ArgumentParser(prog="tenon", description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)

    def command(name: str, run: Any, summary: str) -> argparse.ArgumentParser:
        sub = commands.add_parser(name, help=summary)
        sub.set_defaults(run=run)
        return sub

    def internal(sub: argparse.ArgumentParser, *flags: str, **options: Any) -> None:
        """Flags the runner supplies; hidden from the user-facing help and usage."""
        for flag in flags:
            sub.add_argument(flag, required=True, help=argparse.SUPPRESS, **options)

    def json_flag(sub: argparse.ArgumentParser) -> None:
        sub.add_argument("--json", action="store_true")

    def passthrough(sub: argparse.ArgumentParser) -> None:
        """The runner passes the user's own arguments after `--`: this module owns their grammar, `-1` and `--json` included."""
        sub.add_argument("rest", nargs="*")

    status = command("status", show_status, "what the last run did, and whether syncing has gone stale")
    internal(status, "--last-run", "--manifest", "--progress", "--lock", "--last-success", "--upgrade-success", type=Path)
    internal(status, "--stale-after-days", type=int)
    status.add_argument("--schedule", nargs=2, metavar=("UPGRADE", "CHECK"), help=argparse.SUPPRESS)
    json_flag(status)
    progress = command("progress", show_progress, "what a run is doing right now, if one is running")
    internal(progress, "--progress", "--lock", type=Path)
    json_flag(progress)
    history = command("history", show_history, "the last n runs")
    internal(history, "--history", type=Path)
    passthrough(history)
    version = command("version", show_version, "engine commit, runtime against its pins, schema versions")
    internal(version, "--pull-dir", "--runtime-py", "--runtime-bin", type=Path)
    internal(version, "--repo-url", "--repo-branch")
    internal(version, "--layer-schema-version", type=int)
    json_flag(version)
    log = command("log", show_log, "the newest run log's tail, or the list of logs")
    internal(log, "--log-dir", type=Path)
    passthrough(log)

    args = parser.parse_args()
    try:
        args.run(args)
    except UsageError as error:
        print(error, file=sys.stderr)
        sys.exit(EXIT_USAGE)


if __name__ == "__main__":
    main()
