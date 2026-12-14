#!/usr/bin/env python3
"""`tenon_machine.py setup`: the prompts, the precedence, the headless modes and the file they write.

Driven in-process with scripted stdin (builtins.input patched) against layers written to a scratch
directory, so nothing under the real ~/.config/tenon or ~/.local/share/tenon is read or written.
Run with the runtime's Python (PyYAML); check.sh passes it as $TENON_PY.
"""

import argparse
import builtins
import contextlib
import hashlib
import io
import json
import os
import platform as host
import subprocess
import sys
import tempfile
from pathlib import Path

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import tenon_machine as m  # noqa: E402
import yaml  # noqa: E402

LAYERS_SCRIPT = ROOT / "scripts" / "tenon-layers"
HOST = host.system()
BOTH = ["Darwin", "Linux"]

CAPS = [
    {"id": "alpha", "desc": "Alpha tool", "platforms": BOTH},
    {"id": "vscode", "desc": "Visual Studio Code", "platforms": BOTH, "adopt_if_present": "{{ home_dir }}/vscode-present"},
    {"id": "ext-pack", "desc": "Editor extension pack", "requires": "vscode", "platforms": BOTH},
    {"id": "zzz-last", "desc": "Last capability", "platforms": BOTH},
    {"id": "feat-gated", "desc": "Config-only tool", "requires": "vscode", "platforms": BOTH},
]
# The module orders a capability after the one it requires.
CAP_ORDER = ["alpha", "vscode", "ext-pack", "feat-gated", "zzz-last"]
QUESTIONS = [
    {"id": "editor", "type": "select", "desc": "Default editor", "default": "vscode", "options": [{"value": "vscode"}, {"value": "zed"}, {"value": "none"}]},
    {"id": "scratch", "type": "text", "desc": "Scratch dir", "default": "/tmp/scratch"},
    {"id": "email", "type": "text", "desc": "Git email", "default": "default@example.com", "validate": r"^[^ @]+@[^ @]+\.[^ @]+$"},
    {"id": "flag", "type": "bool", "desc": "A flag", "default": "false"},
    {"id": "repos", "type": "path", "desc": "Where repos go", "default": "{{ home_dir }}/Projects", "validate": "^[^ ]+$"},
]
PRESETS = [
    {"id": "everything", "desc": "Everything", "capabilities": ["alpha", "zzz-last"], "answers": {"editor": "zed"}},
    {"id": "nothing", "desc": "Nothing", "capabilities": [], "answers": {}},
]

failures: list[str] = []


def check(label: str, expected, actual) -> None:
    if expected == actual:
        print(f"  ok  {label}")
    else:
        print(f"  FAIL {label}\n     expected {expected!r}\n     got      {actual!r}", file=sys.stderr)
        failures.append(label)


class Lab:
    """One layer in a scratch cache and a manifest naming it."""

    def __init__(self, root: Path, caps=CAPS, questions=QUESTIONS, presets=(), with_manifest=True):
        self.root = root
        self.cache, self.home, self.brew = root / "cache", root / "home", root / "brew"
        self.manifest = root / "config" / "machine.yml"
        for directory in (self.home, self.brew, self.cache / "lay"):
            directory.mkdir(parents=True, exist_ok=True)
        layer = self.cache / "lay"
        (layer / "layer.yml").write_text("name: lay\nschema_version: 2\n")
        for filename, key, rows in (("capabilities.yml", "capabilities", caps), ("questions.yml", "questions", questions), ("presets.yml", "presets", list(presets))):
            if rows:
                (layer / filename).write_text(yaml.safe_dump({key: rows}))
        if with_manifest:
            m.write_machine(self.manifest, m.Machine((m.Layer("lay", "r", 10),), {}, ()))

    def seed(self, answers=None, selected=()):
        m.write_machine(self.manifest, m.Machine((m.Layer("lay", "r", 10),), dict(answers or {}), tuple(selected)))

    def machine(self) -> m.Machine:
        return m.load_machine(self.manifest)

    def fingerprint(self) -> str:
        return hashlib.sha256(self.manifest.read_bytes()).hexdigest() if self.manifest.exists() else "absent"


class Result:
    def __init__(self, code, out, err, unread):
        self.code, self.out, self.err, self.unread = code, out, err, unread


def run(lab: Lab, *args: str, command="setup", inputs=(), tty=True, target="Darwin") -> Result:
    script = iter(inputs)

    def fake_input(prompt=""):
        print(prompt, end="")
        try:
            return next(script)
        except StopIteration:
            raise EOFError from None

    argv = ["tenon_machine.py", command, "--manifest", str(lab.manifest), "--cache", str(lab.cache), "--layers-script", str(LAYERS_SCRIPT),
            "--schema-version", "2", "--platform", target, "--homebrew-prefix", str(lab.brew), *args]
    out, err = io.StringIO(), io.StringIO()
    saved = (builtins.input, m.has_terminal, sys.argv, os.environ.get("HOME"))
    builtins.input, m.has_terminal, sys.argv = fake_input, (lambda: tty), argv
    os.environ["HOME"] = str(lab.home)
    code = 0
    try:
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            try:
                m.main()
            except SystemExit as exit_:
                code = exit_.code or 0
    finally:
        builtins.input, m.has_terminal, sys.argv = saved[:3]
        os.environ["HOME"] = saved[3] or ""
    return Result(code, out.getvalue(), err.getvalue(), list(script))


def is_canonical(lab: Lab) -> bool:
    text = lab.manifest.read_text()
    return m.emit_machine(lab.machine()) == text and oct(lab.manifest.stat().st_mode & 0o777) == "0o600"


def selected(lab: Lab) -> list[str]:
    return list(lab.machine().selected_capabilities)


with tempfile.TemporaryDirectory() as scratch:
    base = Path(scratch)
    counter = iter(range(1000))

    def lab(**kwargs) -> Lab:
        return Lab(base / f"lab{next(counter)}", **kwargs)

    print("==> setup: the capability prompts")
    one = lab()
    result = run(one, inputs=[""] * 5 + ["y"] * 5)
    check("answering yes selects every capability, in the module's order", CAP_ORDER, selected(one))
    check("  and the prompts consumed exactly the scripted answers", (0, []), (result.code, result.unread))
    check("  the file written is canonical (round-trips byte for byte, 0600)", True, is_canonical(one))
    check("  every question is recorded, defaults included",
          {"editor": "vscode", "scratch": "/tmp/scratch", "email": "default@example.com", "flag": "false", "repos": "{{ home_dir }}/Projects"}, one.machine().answers)

    one = lab()
    run(one, inputs=[""] * 5 + ["n"] * 5)
    check("answering no selects nothing, and the file stays valid", ([], True), (selected(one), is_canonical(one)))
    one = lab()
    run(one, inputs=[""] * 5 + [""] * 5)
    check("bare Enter defaults to no on a first run", [], selected(one))

    one = lab()
    one.seed(selected=("alpha", "zzz-last"))
    run(one, inputs=[""] * 5 + [""] * 5)
    check("bare Enter keeps prior selections on a re-run", ["alpha", "zzz-last"], selected(one))

    one = lab()
    run(one, inputs=[""] * 5 + ["n", "y", "y", "n", "n"])
    check("selecting a capability in this run unlocks the entries requiring it", ["vscode", "ext-pack"], selected(one))
    one = lab()
    result = run(one, inputs=[""] * 5 + ["y", "n", "y"])
    check("an entry whose requirement is unmet is skipped without consuming an answer", (["alpha", "zzz-last"], []), (selected(one), result.unread))
    one = lab()
    (one.home / "vscode-present").write_text("")
    result = run(one, inputs=[""] * 5 + ["y", "n", "y", "n", "n"])
    check("an already-present requirement (adopt_if_present) satisfies the gate", ["alpha", "ext-pack"], selected(one))

    print("==> setup: the question prompts")
    one = lab()
    run(one, inputs=["2", "/tmp/mine", "", "", ""] + ["n"] * 5)
    check("select by number returns the option value, and typed text is taken", ("zed", "/tmp/mine"), (one.machine().answers["editor"], one.machine().answers["scratch"]))
    one = lab()
    run(one, inputs=["none", "", "", "", ""] + ["n"] * 5)
    check("select accepts the option typed literally; Enter takes the default for text", ("none", "/tmp/scratch"), (one.machine().answers["editor"], one.machine().answers["scratch"]))
    one = lab()
    result = run(one, inputs=["99", "zed", "", "", "", ""] + ["n"] * 5)
    check("an out-of-range choice re-prompts instead of being accepted", ("zed", True), (one.machine().answers["editor"], "Not one of the offered options." in result.err))

    for default, replies, expected in (("true", [""], "true"), ("true", ["n"], "false"), ("false", ["y"], "true"), ("false", [""], "false")):
        flags = lab(caps=[], questions=[{"id": "flag", "type": "bool", "desc": "A flag", "default": default}])
        run(flags, inputs=replies)
        check(f"bool default {default}: {replies[0] or 'Enter'} answers {expected}", expected, flags.machine().answers["flag"])

    one = lab()
    result = run(one, inputs=["", "", "not-an-email", "second@example.com", "", ""] + ["n"] * 5)
    check("an answer failing validate re-prompts instead of being stored", ("second@example.com", True),
          (one.machine().answers["email"], "does not match the expected format" in result.err))
    one = lab()
    run(one, inputs=["", "", "", "", "has space", "ok-value"] + ["n"] * 5)
    check("a non-templated answer is still validated against its pattern", "ok-value", one.machine().answers["repos"])

    print("==> setup: presets and precedence")
    pre = lab(presets=PRESETS)
    pre.seed({"editor": "none"}, ("zzz-last",))
    result = run(pre, inputs=["3"] + [""] * 5 + [""] * 3)
    check("precedence, no preset: the prior answer beats the layer default (Custom starts from it)", ("none", ["zzz-last"]), (pre.machine().answers["editor"], selected(pre)))
    check("  a re-run says it found the prior declaration", True, "Found existing machine declaration" in result.out and "your previous answers" in result.out)

    pre = lab(presets=PRESETS)
    pre.seed({"editor": "none"}, ("zzz-last", "feat-gated"))
    result = run(pre, inputs=["1", ""])
    check("precedence, preset: the preset beats the prior answer, and its capabilities replace the prior selection",
          ("zed", ["alpha", "zzz-last"]), (pre.machine().answers["editor"], selected(pre)))
    check("  declining the review consumes no further input", [], result.unread)
    text = pre.manifest.read_text()
    check("  a preset is a prefill: it is not recorded, and the file is canonical", (False, False, True),
          ("everything" in text, "preset" in text.replace("presets", ""), is_canonical(pre)))

    pre = lab(presets=PRESETS)
    run(pre, inputs=["1", "y", "", "", "", "", ""] + ["", "", "", ""] )
    check("reviewing a preset walks the prompts prefilled (editor stays zed on Enter)", "zed", pre.machine().answers["editor"])

    print("==> setup: unofferable options are hidden")
    def pick_lab() -> Lab:
        return lab(caps=[{"id": "caskapp", "desc": "Cask app", "packages": {"cask": "x"}}, {"id": "cfg", "desc": "Config", "config": [{"src": "a", "dest": "/tmp/a"}]}],
                   questions=[{"id": "pick", "type": "select", "desc": "Pick", "default": "gui", "options": [{"value": "gui", "implies": ["caskapp"]}, {"value": "zed"}, {"value": "none"}]}])

    result = run(pick_lab(), "--json", target="Linux")
    check("a default implying a capability the platform cannot offer is an error naming the question and platform", (True, True, True),
          (result.code != 0, "question 'pick' on Linux" in result.err, "implies caskapp" in result.err))
    result = run(lab(caps=[{"id": "caskapp", "desc": "Cask app", "packages": {"cask": "x"}}, {"id": "cfg", "desc": "Config", "config": [{"src": "a", "dest": "/tmp/a"}]}],
                     questions=[{"id": "pick", "type": "select", "desc": "Pick", "default": "zed", "options": [{"value": "gui", "implies": ["caskapp"]}, {"value": "zed"}, {"value": "none"}]}]),
                 "--json", target="Linux")
    check("  with a default that stays offered, Linux hides the option and sets it", "zed", json.loads(result.out)["answers"]["pick"])
    result = run(pick_lab(), "--json", target="Darwin")
    check("  Darwin keeps it", "gui", json.loads(result.out)["answers"]["pick"])
    cask = lab(caps=[{"id": "caskapp", "desc": "Cask app", "packages": {"cask": "x"}}],
               questions=[{"id": "pick", "type": "select", "desc": "Pick", "default": "zed", "options": [{"value": "gui", "implies": ["caskapp"]}, {"value": "zed"}]}])
    result = run(cask, inputs=[""] , target="Linux")
    check("  the prompt lists only what the platform can offer", (False, True), ("gui" in result.out, "zed" in result.out))

    print("==> setup: headless")
    one = lab()
    one.seed({"editor": "none"}, ("alpha",))
    answers_file = base / "answers.yml"
    answers_file.write_text("---\nanswers:\n  editor: zed\n  flag: true\n  phantom: gone\nselected_capabilities:\n  - alpha\n  - ripgrep\n")
    result = run(one, "--answers", str(answers_file), tty=False)
    defaults = {"scratch": "/tmp/scratch", "email": "default@example.com", "repos": "{{ home_dir }}/Projects", "editor": "vscode", "flag": "false"}
    check("an answers file supplies answers and selections, asks nothing, needs no terminal", (0, {**defaults, "editor": "zed", "flag": "true"}, ["alpha", "ripgrep"], []),
          (result.code, one.machine().answers, selected(one), result.unread))
    check("  a YAML bool survives as the string the engine reads, and the file is canonical", True, is_canonical(one))
    result = run(one, "--answers", str(answers_file), "--json", tty=False)
    report = json.loads(result.out)
    check("  --json reports the written data, with the unknown answer dropped", (1, False, ["phantom"], {**defaults, "editor": "zed", "flag": "true"}),
          (report["schema"], report["written"], report["dropped"], report["answers"]))
    answers_file.write_text("")
    run(one, "--answers", str(answers_file), tty=False)
    check("an empty answers file is valid: the layer defaults, no selections", (defaults, []), (one.machine().answers, selected(one)))
    answers_file.write_text("answers:\n  editor: none\n")
    run(one, "--answers", str(answers_file), tty=False)
    check("a partial file is valid: unanswered questions take their default", ({**defaults, "editor": "none"}, []), (one.machine().answers, selected(one)))

    source = lab()
    run(source, inputs=["2", "/tmp/rt", "rt@example.com", "y", ""] + ["y", "y", "y", "n", "n"])
    target_lab = lab()
    run(target_lab, "--answers", str(source.manifest), tty=False)
    check("the file setup writes is a valid --answers file (restore)", (source.machine().answers, selected(source)), (target_lab.machine().answers, selected(target_lab)))

    one = lab()
    before = one.fingerprint()
    result = run(one, tty=False)
    check("no terminal and no --answers or --json exits 64 and changes nothing", (64, True, before), (result.code, "needs a terminal" in result.err, one.fingerprint()))
    proc = subprocess.run([sys.executable, str(ROOT / "scripts" / "tenon_machine.py"), "setup", "--manifest", str(one.manifest), "--cache", str(one.cache),
                           "--layers-script", str(LAYERS_SCRIPT), "--schema-version", "2", "--platform", HOST, "--homebrew-prefix", str(one.brew)],
                          stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
    check("  the real stdin check agrees (no tty: 64)", 64, proc.returncode)
    result = run(one, "--answers", str(base / "no-such.yml"), tty=False)
    check("a missing answers file exits 64", 64, result.code)
    result = run(one, "--answers", str(answers_file), "--preset", "x", tty=False)
    check("--answers with --preset exits 64", 64, result.code)

    pre = lab(presets=PRESETS)
    result = run(pre, "--preset", "everything", "--json", tty=False)
    report = json.loads(result.out)
    check("--json takes the defaults, and --preset prefills them, headless", (1, True, "zed", ["alpha", "zzz-last"], []),
          (report["schema"], report["written"], report["answers"]["editor"], report["selected_capabilities"], report["dropped"]))
    check("  a preset is not persisted", False, "everything" in pre.manifest.read_text())
    result = run(pre, "--preset", "nope", "--json", tty=False)
    check("  an unknown preset exits 64", 64, result.code)
    result = run(pre, "--preset", "everything", "--json", tty=False)
    check("  a second identical run writes nothing", False, json.loads(result.out)["written"])

    one = lab()
    one.seed({"editor": "none", "email": "kept@example.com"}, ("zzz-last",))
    report = json.loads(run(one, "--json", tty=False).out)
    check("--json on a re-run keeps the prior answers and selections (default < prior)", ("none", "kept@example.com", ["zzz-last"]),
          (report["answers"]["editor"], report["answers"]["email"], report["selected_capabilities"]))

    print("==> setup: plan and commit (the CLI's locked write)")
    one = lab()
    before = one.fingerprint()
    plan = base / "plan.json"
    answers_file.write_text("answers:\n  editor: zed\nselected_capabilities: [alpha]\n")
    run(one, "--answers", str(answers_file), "--plan-out", str(plan), tty=False)
    check("setup --plan-out writes the plan and leaves machine.yml alone", (True, before), (plan.exists(), one.fingerprint()))
    result = run(one, "--plan", str(plan), command="setup-commit")
    check("setup-commit records the plan", ({"editor": "zed", "scratch": "/tmp/scratch", "email": "default@example.com", "flag": "false", "repos": "{{ home_dir }}/Projects"}, ["alpha"], True), (one.machine().answers, selected(one), "Machine declaration saved" in result.out))
    run(one, "--answers", str(answers_file), "--json", "--plan-out", str(plan), tty=False)
    result = run(one, "--plan", str(plan), command="setup-commit")
    check("  a json plan commits to the json report", (1, False), (json.loads(result.out)["schema"], json.loads(result.out)["written"]))

    print("==> setup --stage layers")
    one = lab(with_manifest=False)
    run(one, "--stage", "layers", inputs=["n"])
    check("declining every layer still writes a manifest with none", ((), True), (one.machine().layers, is_canonical(one)))
    one = lab(with_manifest=False)
    run(one, "--stage", "layers", inputs=["y", "pub", "git@github.com:o/r.git", "", "n"])
    check("one layer is written with the default priority", [("pub", 10)], [(layer.name, layer.priority) for layer in one.machine().layers])
    one = lab(with_manifest=False)
    run(one, "--stage", "layers", inputs=["y", "a", "r1", "", "y", "b", "r2", "", "n"])
    check("the default priority steps by 10", [("a", 10), ("b", 20)], [(layer.name, layer.priority) for layer in one.machine().layers])
    one = lab()
    one.seed({"editor": "zed"}, ("alpha",))
    before = one.fingerprint()
    result = run(one, "--stage", "layers", inputs=["n"])
    check("an existing manifest is shown and kept on `Reconfigure layers? n`", (before, True), (one.fingerprint(), "Keeping existing layer manifest" in result.out and "• lay (priority 10)" in result.out))
    run(one, "--stage", "layers", inputs=["y", "y", "x", "rx", "5", "n"])
    check("reconfiguring replaces the layers and keeps the answers and selections", ([("x", 5)], {"editor": "zed"}, ["alpha"]),
          ([(layer.name, layer.priority) for layer in one.machine().layers], one.machine().answers, selected(one)))
    one = lab()
    m.write_machine(one.manifest, m.Machine((m.Layer("lay", "r", 10, "v1"), m.Layer("old", "ro", 20, "v2")), {"editor": "zed"}, ("alpha",)))
    run(one, "--stage", "layers", inputs=["y", "y", "lay", "r2", "30", "y", "new", "rn", "", "n"])
    check("reconfiguring keeps the answers and selections, and the ref of a layer that stays (by name); a new layer has none",
          ([("lay", 30, "v1"), ("new", 20, "")], {"editor": "zed"}, ["alpha"]),
          ([(layer.name, layer.priority, layer.ref) for layer in one.machine().layers], one.machine().answers, selected(one)))
    one = lab(with_manifest=False)
    result = run(one, "--stage", "layers", inputs=["y", "../bad", "r", "", "x", "r", "abc", "x", "r", "", "n"])
    check("an invalid layer name or priority is re-prompted, not written", ([("x", 10)], True), ([(layer.name, layer.priority) for layer in one.machine().layers], "invalid" in result.out and "whole number" in result.out))
    one = lab(with_manifest=False)
    result = run(one, "--stage", "layers", "--answers", str(answers_file), tty=False)
    check("--answers without an existing manifest fails, telling the user how to configure layers", (1, True, "absent"),
          (result.code, "needs an existing layer manifest" in result.err, one.fingerprint()))
    one = lab()
    before = one.fingerprint()
    result = run(one, "--stage", "layers", "--answers", str(answers_file), tty=False)
    check("--answers with an existing manifest uses it as it is", (0, before), (result.code, one.fingerprint()))
    result = run(one, "--stage", "layers", tty=False)
    check("the layer prompts without a terminal exit 64", 64, result.code)

    one = lab()
    before = one.fingerprint()
    plan = base / "layers-plan.json"
    run(one, "--stage", "layers", "--plan-out", str(plan), inputs=["y", "y", "x", "rx", "5", "n"])
    check("the layer prompts with --plan-out write a plan and leave machine.yml alone", (True, before), (plan.exists(), one.fingerprint()))
    run(one, "--plan", str(plan), command="setup-commit")
    check("  setup-commit records the layers, keeping answers", [("x", 5)], [(layer.name, layer.priority) for layer in one.machine().layers])
    run(one, "--stage", "layers", "--plan-out", str(plan), inputs=["y", "y", "y", "ry", "7", "n"])
    m.write_machine(one.manifest, m.Machine(one.machine().layers, {"scratch": "/concurrent"}, ()))
    changed = one.fingerprint()
    result = run(one, "--plan", str(plan), command="setup-commit")
    check("  a layers plan made before another write is refused with 75", (75, changed), (result.code, one.fingerprint()))
    plan.write_text("")
    run(one, "--stage", "layers", "--plan-out", str(plan), inputs=["n"])
    check("  keeping the layers leaves the plan file empty (nothing to write)", True, not plan.read_text())

    print("==> setup: robustness")
    import pty
    import signal
    import select as selectors
    import time

    one = lab(presets=PRESETS)
    master, slave = pty.openpty()
    child = subprocess.Popen([sys.executable, str(ROOT / "scripts" / "tenon_machine.py"), "setup", "--manifest", str(one.manifest), "--cache", str(one.cache),
                              "--layers-script", str(LAYERS_SCRIPT), "--schema-version", "2", "--platform", HOST, "--homebrew-prefix", str(one.brew)],
                             stdin=slave, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True, text=True)
    before = one.fingerprint()
    time.sleep(1.5)
    os.killpg(child.pid, signal.SIGINT)
    out_text, err_text = child.communicate(timeout=10)
    check("Ctrl-C during setup exits 130 with one line, no traceback, nothing written", (130, True, False, before),
          (child.returncode, "setup cancelled, nothing written" in err_text, "Traceback" in err_text, one.fingerprint()))

    one = lab()
    one.seed()
    plan = base / "stale.json"
    answers_file.write_text("answers:\n  editor: zed\n")
    run(one, "--answers", str(answers_file), "--plan-out", str(plan), tty=False)
    m.write_machine(one.manifest, m.Machine(one.machine().layers, {"scratch": "/concurrent"}, ()))
    changed = one.fingerprint()
    result = run(one, "--plan", str(plan), command="setup-commit")
    check("a stale plan is refused with 75 and writes nothing", (75, True, changed), (result.code, "machine.yml changed while setup was open; re-run tenon setup" in result.err, one.fingerprint()))
    ghost = lab(with_manifest=False)
    plan.write_text(json.dumps({"answers": {}, "selected_capabilities": [], "dropped": [], "json": True, "digest": "absent"}))
    ghost.seed()
    check("  a plan made while machine.yml was absent is stale once it exists", 75, run(ghost, "--plan", str(plan), command="setup-commit").code)
    ghost.manifest.unlink()
    check("  and commits while it is still absent", 0, run(ghost, "--plan", str(plan), command="setup-commit").code)

    one = lab()
    (base / "hard.yml").write_text('answers:\n  scratch: "q\\"uote \\\\ back é ✓"\n', encoding="utf-8")
    run(one, "--answers", str(base / "hard.yml"), tty=False)
    check("answers with quotes, backslashes and unicode round-trip through setup", ('q"uote \\ back é ✓', True),
          (one.machine().answers["scratch"], is_canonical(one)))

    first = lab(presets=PRESETS)
    first.manifest.write_text('---\nlayers:\n  - name: "lay"\n    repo: "r"\n    priority: 10\nanswers:\nselected_capabilities:\n')
    result = run(first, inputs=["3"] + [""] * 10)
    check("a layers-only or null-answers machine.yml is not an existing machine", (False, True), ("Found existing machine declaration" in result.out, "the defaults" in result.out))

    sel = lab(caps=[], questions=[{"id": "pick", "type": "select", "desc": "Pick", "default": "a", "options": [{"value": "a"}, {"value": "5"}]}])
    result = run(sel, inputs=["5", "7", "2"])
    check("an out-of-range number is rejected even when it equals an option string", ("5", 0), (sel.machine().answers["pick"], len(result.unread)))
    result = run(lab(), inputs=["", "", "bad", "ok@x.io", "", ""] + ["n"] * 5)
    check("an invalid text answer prints the warning on stderr", True, "does not match the expected format" in result.err and result.err.lstrip().startswith("⚠"))

    print("==> setup: the merged menus")
    fixtures = argparse.Namespace(manifest=ROOT / "tests/fixtures/machine.yml", cache=ROOT / "tests/fixtures/layers_cache", layers_script=LAYERS_SCRIPT,
                                  homebrew_prefix="/opt/homebrew", platform="Darwin", schema_version=3)

    def menus(target: str) -> dict:
        fixtures.platform = target
        os.environ["HOME"] = str(base)
        return m.merged(fixtures)

    darwin, linux = menus("Darwin"), menus("Linux")
    check("layers merge highest-priority-first, deduped by id; Linux keeps config-only, pacman and flatpak items",
          ("nvm vscode dbt vscode-peacock ripgrep opencode zed adopted", "dbt vscode-peacock ripgrep pacman-only"),
          (" ".join(c["id"] for c in darwin["capabilities"]), " ".join(c["id"] for c in linux["capabilities"])))
    check("  the higher-priority layer's definition wins", "Node Version Manager (override wins)", next(c["desc"] for c in darwin["capabilities"] if c["id"] == "nvm"))
    check("questions merge deduped by id, the higher layer's winning", ("editor unanswered repositories-dir drift-agents git-email", "Default editor (override)"),
          (" ".join(q["id"] for q in darwin["questions"]), next(q["desc"] for q in darwin["questions"] if q["id"] == "editor")))
    check("presets load from the layers with their capabilities and answers", ("everything nothing", ["alpha", "zzz-last"], "picked"),
          (" ".join(p["id"] for p in darwin["presets"]), next(p["capabilities"] for p in darwin["presets"] if p["id"] == "everything"), next(p["answers"]["editor"] for p in darwin["presets"] if p["id"] == "everything")))

    cask = lab(caps=[{"id": "caskapp", "desc": "Cask app", "packages": {"cask": "x"}}, {"id": "cfg", "desc": "Config only", "config": [{"src": "a", "dest": "/tmp/a"}]},
                     {"id": "paru-app", "desc": "AUR app", "packages": {"aur": "y"}}, {"id": "cask", "desc": "Prefix of caskapp", "packages": {"aur": "z"}}],
               questions=[{"id": "editor", "type": "select", "desc": "Editor", "default": "zed", "options": [{"value": "gui", "implies": ["caskapp"]}, {"value": "zed"}, {"value": "none"}]}],
               presets=[{"id": "p", "desc": "P", "capabilities": ["caskapp", "cfg", "paru-app"]}])
    for target, ids in (("Linux", "cfg paru-app cask"), ("Darwin", "caskapp cfg")):
        fixtures.manifest, fixtures.cache, fixtures.platform = cask.manifest, cask.cache, target
        os.environ["HOME"] = str(cask.home)
        menu = m.merged(fixtures)
        check(f"{target} offers only what its package managers can install", ids, " ".join(c["id"] for c in menu["capabilities"]))
    check("  a hidden `cask` is a prefix of the offered `caskapp`: matching is by whole id, so the option survives on Darwin",
          ["gui", "zed", "none"], next(q["options"] for q in menu["questions"]))
    check("  presets lose the capabilities the platform cannot offer", ["cfg", "paru-app"], m.merged(argparse.Namespace(**{**vars(fixtures), "platform": "Linux"}))["presets"][0]["capabilities"])

    print("==> setup: options derived from a registry")
    derived = lab(caps=[{"id": "zed", "desc": "Zed", "packages": {"cask": "zed"}}, {"id": "code", "desc": "Code", "packages": {"cask": "vscode"}}],
                  questions=[{"id": "editor", "type": "select", "desc": "Editor", "default": "zed", "options_from": "editors", "options": [{"value": "none"}]}])
    layer_dir = derived.cache / "lay"
    (layer_dir / "layer.yml").write_text("name: lay\nschema_version: 3\n")
    editor_entries = [{"id": "zed", "label": "Zed", "capability": "zed"}, {"id": "vscode", "label": "VS Code", "capability": "code"}]

    def derived_menu(entries: list) -> list:
        (layer_dir / "vars.yml").write_text(yaml.safe_dump({"editors": entries}))
        fixtures.manifest, fixtures.cache, fixtures.platform = derived.manifest, derived.cache, "Darwin"
        os.environ["HOME"] = str(derived.home)
        return m.merged(fixtures)["questions"]

    shown = derived_menu(editor_entries)[0]

    def layered_problems(over_questions: bool, answers: dict | None = None) -> list[str]:
        root = base / f"layered{next(counter)}"
        editor_question = {"id": "editor", "type": "select", "desc": "Editor", "options_from": "editors", "options": [{"value": "none"}]}
        layers = {"base": {"questions": [{**editor_question, "default": "zed"}], "vars": {"editors": editor_entries}},
                  "over": {"vars": {"editors": [{"id": "zed", "enabled": False, "override": True}]}}}
        if over_questions:
            layers["over"]["questions"] = [{**editor_question, "default": "vscode"}]
        for name, files in layers.items():
            (root / "cache" / name).mkdir(parents=True)
            (root / "cache" / name / "layer.yml").write_text(f"name: {name}\nschema_version: 3\n")
            for key, document in files.items():
                (root / "cache" / name / f"{key}.yml").write_text(yaml.safe_dump({"questions": document} if key == "questions" else document))
        m.write_machine(root / "machine.yml", m.Machine((m.Layer("base", "r", 10), m.Layer("over", "r", 20)), dict(answers or {}), ()))
        try:
            m.engine_layers(argparse.Namespace(manifest=root / "machine.yml", cache=root / "cache", platform="Darwin", schema_version=3, out=root / "out.json"))
        except m.MachineError as error:
            return str(error).splitlines()[1:]
        return []

    check("a select takes its options from the enabled registry entries, its own fixed options last", ["zed", "vscode", "none"], shown["options"])
    try:
        m.check_answer(shown, "emacs")
        check("an answer outside the derived options is refused", "refused", "accepted")
    except m.MachineError:
        check("an answer outside the derived options is refused", "refused", "refused")
    m.check_answer(shown, "vscode")
    check("  a derived option is a valid answer", True, True)
    check("an entry with enabled: false is not an option", ["zed", "none"], derived_menu([editor_entries[0], {**editor_entries[1], "enabled": False}])[0]["options"])
    check("  a default on a disabled entry is an error naming the question and the layer that disabled it", True,
          any("question 'editor' on Darwin: default 'zed'" in p and "layer 'over' disabled it" in p for p in layered_problems(over_questions=False)))
    check("  the layer that disables it can set its own default", [], layered_problems(over_questions=True))
    check("a stored answer to a disabled entry is an error naming the question, the answer and the layer", True,
          any("question 'editor' on Darwin: answer 'zed'" in p and "layer 'over' disabled it" in p for p in layered_problems(over_questions=True, answers={"editor": "zed"})))
    check("  a stored answer that is still offered passes", [], layered_problems(over_questions=True, answers={"editor": "vscode"}))
    hidden_answer = lab(caps=[{"id": "caskapp", "desc": "Cask app", "packages": {"cask": "x"}}, {"id": "cfg", "desc": "Config", "config": [{"src": "a", "dest": "/tmp/a"}]}],
                        questions=[{"id": "pick", "type": "select", "desc": "Pick", "default": "zed", "options": [{"value": "gui", "implies": ["caskapp"]}, {"value": "zed"}]}])
    hidden_answer.seed(answers={"pick": "gui"})
    for target, expected in (("Linux", True), ("Darwin", False)):
        try:
            m.engine_layers(argparse.Namespace(manifest=hidden_answer.manifest, cache=hidden_answer.cache, platform=target, schema_version=3, out=hidden_answer.root / "out.json"))
            refused = False
        except m.MachineError as error:
            refused = "question 'pick' on Linux: answer 'gui'" in str(error) and "caskapp" in str(error)
        check(f"  a stored answer implying a capability {target} cannot offer is {'an error' if expected else 'fine'}", expected, refused)
    derived_registry, _ = m.question_registry([layer_dir])
    check("the engine's question registry carries the derived options with the capability each implies",
          [{"value": "zed", "desc": "Zed", "implies": ["zed"]}, {"value": "vscode", "desc": "VS Code", "implies": ["code"]}, {"value": "none"}],
          m.derive_options(derived_registry["editor"], {"editors": editor_entries})["options"])

    print("==> setup: the merge fixture (winners, order, presence, malformed input)")
    merge_dir = ROOT / "tests/fixtures/merge"
    merge_home, merge_brew = base / "merge-home", base / "merge-brew"
    for directory in (merge_home, merge_brew):
        directory.mkdir()
        (directory / "present").touch()
    os.environ["HOME"] = str(merge_home)
    merge_args = argparse.Namespace(manifest=merge_dir / "machine.yml", cache=merge_dir / "cache", platform=HOST, homebrew_prefix=str(merge_brew), schema_version=3)

    def merge_with(machine_file: str) -> dict:
        return m.merged(argparse.Namespace(**{**vars(merge_args), "manifest": merge_dir / machine_file}))

    menu = merge_with("machine.yml")
    check("highest layer first, the first declaration of an id, a capability after its requirement",
          ("shared present-tight mid-only alpha beta gamma uni quoted tab present-spaced absent orphan brew-present", "pick editor name quoted nodesc", "base mid-preset plain"),
          tuple(" ".join(i["id"] for i in menu[kind]) for kind in ("capabilities", "questions", "presets")))
    caps = {c["id"]: c for c in menu["capabilities"]}
    check("  the winning layer replaces an id wholesale, whatever the characters in its text",
          {"shared": ("from high", "", "high"), "alpha": ("low alpha", "", "low"), "gamma": ("high gamma", "beta", "high"), "uni": ("Ünï: it's # not a comment, a=b", "", "low"),
           "quoted": ('say "hi"', "", "low"), "tab": ("back\\slash", "", "low")},
          {i: (caps[i]["desc"], caps[i]["requires"], caps[i]["layer"]) for i in ("shared", "alpha", "gamma", "uni", "quoted", "tab")})
    check("  adopt_if_present is probed with {{ home_dir }} and {{ homebrew_prefix }} in any spacing",
          {"present-tight", "present-spaced", "brew-present"}, {c["id"] for c in menu["capabilities"] if c["present"]})
    questions_by_id = {q["id"]: q for q in menu["questions"]}
    check("  questions keep unicode and quotes, a missing desc is the id, and a default on a hidden option stays",
          ("Editor (mid)", "b", "nodesc", "", "Ünï: name", "Ünï: x", 'say "hi"', "y", ["y"]),
          (questions_by_id["editor"]["desc"], questions_by_id["editor"]["default"], questions_by_id["nodesc"]["desc"], questions_by_id["nodesc"]["default"],
           questions_by_id["name"]["desc"], questions_by_id["name"]["default"], questions_by_id["quoted"]["desc"], questions_by_id["pick"]["default"], questions_by_id["pick"]["options"]))
    check("  presets lose what the platform cannot offer, and say so",
          ({"base": (["gamma"], {"editor": "b"}), "plain": (["beta"], {}), "mid-preset": ([], {"port": "8080", "flag": "true"})}, ["nowhere"]),
          ({p["id"]: (p["capabilities"], p["answers"]) for p in menu["presets"]}, menu["presets_dropped"]))
    empty = merge_with("machine-empty.yml")
    check("empty layer files declare nothing", [[], [], []], [empty[kind] for kind in ("capabilities", "questions", "presets")])
    check("a manifest without layers is an empty menu", [0, 0, 0], [len(merge_with("machine-nolayers.yml")[kind]) for kind in ("capabilities", "questions", "presets")])
    try:
        merge_with("machine-cycle.yml")
        cycle = ""
    except SystemExit as error:
        cycle = str(error.code)
    check("a requires cycle stops the menu, naming the cycle", "requires cycle: cyc-a -> cyc-b -> cyc-a", cycle)
    try:
        merge_with("machine-nopriority.yml")
        missing = ""
    except m.MachineError as error:
        missing = str(error)
    check("a layer without a priority is a clear error", True, "priority must be a whole number" in missing)

if failures:
    print(f"setup tests: {len(failures)} failure(s)", file=sys.stderr)
    sys.exit(1)
print("setup tests passed")
