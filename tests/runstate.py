#!/usr/bin/env python3
"""`tenon_runstate.py`: the read-only run-state views, exercised in-process against scratch files.

The rendered runner's black-box tests (tests/runner.sh) cover the commands end to end; this covers the rules that need a
precise clock or lock: which run progress.jsonl belongs to, the stalled threshold, staleness arithmetic, history rows and
the runtime comparison, and an unreadable last-run.json. It needs the runtime's Python (check.sh passes it as $TENON_PY).
"""

import contextlib
import json
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timedelta
from pathlib import Path

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import tenon_runstate as r  # noqa: E402

HOLDER = "import fcntl, os, sys, time; f = open(sys.argv[1], 'a'); fcntl.flock(f, fcntl.LOCK_EX); f.truncate(0); f.write(str(os.getpid()) + '\\n'); f.flush(); print('held', flush=True); time.sleep(60)"

failures: list[str] = []


def check(label: str, expected, actual) -> None:
    if expected == actual:
        print(f"  ok  {label}")
    else:
        print(f"  FAIL {label}\n     expected {expected!r}\n     got      {actual!r}", file=sys.stderr)
        failures.append(label)


@contextlib.contextmanager
def held_lock(lock: Path):
    """run.lock's flock held by a live process, as a running tenon holds it; yields its pid."""
    holder = subprocess.Popen([sys.executable, "-c", HOLDER, str(lock)], stdout=subprocess.PIPE, text=True)
    assert holder.stdout.readline().strip() == "held"
    try:
        yield holder.pid
    finally:
        holder.kill()
        holder.wait()
        holder.stdout.close()


def write_lines(path: Path, *rows) -> None:
    path.write_text("".join((row if isinstance(row, str) else json.dumps(row)) + "\n" for row in rows))


with tempfile.TemporaryDirectory() as scratch:
    root = Path(scratch)
    progress, lock = root / "progress.jsonl", root / "run.lock"
    now = int(time.time())

    check("no lock file: no run", None, r.current_run(progress, lock, now))
    lock.write_text("1\n")
    check("an unheld lock file: no run", None, r.current_run(progress, lock, now))

    with held_lock(lock) as pid:
        start = {"event": "start", "mode": "check", "run_id": f"{pid}-9", "started": "s", "log": "/l", "total_estimate": 40}
        write_lines(progress, start, {"event": "task", "n": 1, "task": "first"}, {"event": "task", "n": 10, "task": "Install | foo"})
        check("this run's progress is reported", r.CurrentRun(f"{pid}-9", "check", pid, "s", "/l", "running", "Install | foo", 10, 40, False),
              r.current_run(progress, lock, now))

        write_lines(progress, {**start, "run_id": "1-1"}, {"event": "task", "n": 5, "task": "previous run"})
        previous = r.current_run(progress, lock, now)
        check("a previous run's progress is not this run's", ("launching", None, 0, None, None, True),
              (previous.phase, previous.run_id, previous.n, previous.task, previous.total, previous.indeterminate))

        write_lines(progress, '{"event": "start", "run_id": "' + str(pid) + '-9", "tot')
        check("a half-written header reads as launching", "launching", r.current_run(progress, lock, now).phase)

        write_lines(progress, start, {"event": "task", "n": 10, "task": "t"})
        mtime = int(progress.stat().st_mtime)
        check("300 s without progress is still running", "running", r.current_run(progress, lock, mtime + r.STALLED_AFTER_SECONDS).phase)
        check("past 300 s it is stalled", "stalled", r.current_run(progress, lock, mtime + r.STALLED_AFTER_SECONDS + 1).phase)

        write_lines(progress, start, {"event": "task", "n": 50, "task": "t"})
        check("n past the estimate is indeterminate", True, r.current_run(progress, lock, now).indeterminate)

        write_lines(progress, start, {"event": "task", "n": 3, "task": "kept"}, '{"event": "task", "n": 4, "ta')
        torn = r.current_run(progress, lock, now)
        check("a half-written last line costs only itself", (3, "kept"), (torn.n, torn.task))

    check("a dead holder is no run", None, r.current_run(progress, lock, now))

    stamp = lambda days: (datetime.now().astimezone() - timedelta(days=days)).strftime(r.STAMP_FORMAT)
    check("days since a stamp", 20, r.days_since(stamp(20), now))
    check("a day and a half is one day", 1, r.days_since(stamp(1.5), now))
    check("no stamp", None, r.days_since("", now))
    check("a stamp that does not parse", None, r.days_since("yesterday", now))
    success = root / "last-success"
    success.write_text(" 2026-01-01T00:00:00+0000 \n")
    check("a stamp file is stripped of whitespace", "2026-01-01T00:00:00+0000", r.read_stamp(success))
    check("a missing stamp file is empty", "", r.read_stamp(root / "absent"))

    status = lambda days, stale_after: r.Status(None, "", days, None, 0, stale_after, ())
    check("stale at the threshold", (True, False, False), (status(14, 14).stale, status(13, 14).stale, status(None, 14).stale))

    last_run = root / "last-run.json"
    bypassed = {"mode": "apply", "result": "ok", "merge": {"lock_bypass": ["repositories[/r/a]", "answer:x"]}}
    check("status shows the bypassed locks of the last run", "Locks bypassed: 2 (`tenon explain repositories[/r/a]`)",
          r.last_run_lines(bypassed)[-1])
    check("no bypassed locks, no line", False, any("Locks bypassed" in line for line in r.last_run_lines({**bypassed, "merge": {"lock_bypass": []}})))
    check("a run with no merge summary shows none", False, any("Locks bypassed" in line for line in r.last_run_lines({"mode": "apply", "result": "ok"})))
    unread = lambda: r.read_status(last_run, root / "absent", success, root / "absent", 14, now)
    check("no last-run.json is no warning", (), unread().warnings)
    last_run.write_text('{"mode": "check", "resu')
    corrupt = unread()
    check("a corrupt last-run.json warns with its path", (None, (f"{last_run} is unreadable, so the last run cannot be shown",)), (corrupt.last_run, corrupt.warnings))
    check("text mode warns first, then still reports sync", (f"Warning: {corrupt.warnings[0]}", True),
          (r.status_text(corrupt).split("\n")[0], r.status_text(corrupt).split("\n")[-1].startswith("Sync:      STALE")))
    check("json carries last_run null and the warnings", (None, list(corrupt.warnings)),
          (lambda doc: (doc["last_run"], doc["warnings"]))(r.status_json(corrupt, None, None)))
    last_run.write_text('{"mode": "check"}')
    check("a readable last-run.json has no warnings key", False, "warnings" in r.status_json(unread(), None, None))

    manifest = root / "managed-paths.json"
    manifest.write_text(json.dumps({"orphans": [{}, {}], "package_orphans": [{}], "unselected_packages": [{}], "files": [{}] * 9}))
    check("orphans are the three stored lists", 4, r.count_orphans(manifest))
    check("no manifest, no orphans", 0, r.count_orphans(root / "absent"))

    history = root / "history.jsonl"
    complete_finished = ("2026-09-03T21:43:28+0200", "2026-09-03T21:44:54+0200")
    write_lines(
        history,
        {"changed": 0, "duration_seconds": 48.5, "failed": 0, "finished": complete_finished[0], "mode": "check", "partial": False, "result": "ok"},
        {"changed": 2, "duration_seconds": 11.4, "failed": 1, "finished": complete_finished[1], "mode": "apply", "partial": True, "result": "failed"},
    )
    rows = r.history_text(r.history_rows(history, 20)).split("\n")
    check("history header", ["FINISHED", "MODE", "RESULT", "CHANGED", "FAILED", "DURATION"], rows[0].split())
    check("history rows keep the field order and star a partial run",
          [[complete_finished[0], "check", "ok", "0", "0", "48.5s"], [complete_finished[1], "apply*", "failed", "2", "1", "11.4s"]],
          [row.split() for row in rows[1:3]])
    check("history footnote", "* = partial run (narrowed by tags or arguments)", rows[-1])
    write_lines(history, {"mode": "a"}, {"mode": "b"}, '{"mode": "c", "resu')
    check("a truncated line is dropped after the last n lines are taken", ["b"], [row["mode"] for row in r.history_rows(history, 2)])
    check("zero rows", [], r.history_rows(history, 0))
    check("a missing history has no rows", [], r.history_rows(root / "absent", 5))

    logs = root / "logs"
    logs.mkdir()
    for name in ("20260101-000000-check.log", "20260102-000000-apply.log"):
        (logs / name).write_text("x\n")
    check("log mode", ["apply", "check"], [r.log_mode(path) for path in sorted(logs.glob("*.log"), reverse=True)])

check("schema versions are read from the callback plugin", {"last_run": 1, "manifest": 1, "history": 1, "progress": 1},
      r.read_state_schemas(ROOT / "callback_plugins" / "tenon_state.py"))
check("an unreadable callback plugin has no versions", dict.fromkeys(r.STATE_SCHEMA_CONSTANTS), r.read_state_schemas(Path("/nonexistent/tenon_state.py")))


def version(python: str, core: str, mitogen: str, pins=("3.14", "2.21.5", "0.3.54")) -> r.Version:
    return r.Version("", "main", "o", "u", r.Component(pins[0], python), r.Component(pins[1], core), r.Component(pins[2], mitogen), 2, {})


check("the runtime matches its pins, a patch release included", False, version("3.14.2", "2.21.5", "0.3.54").behind)
check("a different minor is behind", True, version("3.140", "2.21.5", "0.3.54").behind)
check("a lagging ansible-core is behind", True, version("3.14.2", "2.21.4", "0.3.54").behind)
check("a missing runtime is behind", True, version("", "", "").behind)
check("unreadable pins are unknown", None, version("3.14.2", "2.21.5", "0.3.54", pins=("", "", "")).behind)

if failures:
    print(f"runstate tests: {len(failures)} failure(s)", file=sys.stderr)
    sys.exit(1)
