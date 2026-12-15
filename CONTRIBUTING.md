# Contributing

This repo is the *orchestrator* (the engine): Ansible roles, the bootstrap flow,
and the layer contract. Personal and work data live in separate **content
layers** and never belong here.

## Ground rules

- **No personal data in the orchestrator.** No repo lists, project IDs,
  usernames, emails, or machine-specific values — those belong in a layer's
  `vars.yml`. The orchestrator ships safe empty defaults.
- **No secrets anywhere.** Tokens and keys stay in the environment, keychain, or
  a password manager and are referenced at runtime — never committed, even to a
  private layer.
- **macOS on Apple Silicon, or Arch-based Linux.** The playbook asserts one of
  them. Anything platform-specific is gated on a detected fact (OS or package
  manager), never on a layer saying which platform it is; see "Platforms and
  package managers" in `docs/architecture.md`. CI runs macOS only, so run
  `check.sh` on Linux by hand after touching a platform branch.

## Development setup

```bash
brew install yq ansible-lint shellcheck          # macOS
sudo pacman -S go-yq ansible-lint shellcheck     # Arch (go-yq, not yq)
tenon apply --tags runtime    # the pinned ansible-core and mitogen
~/.local/share/tenon/runtime/bin/ansible-galaxy collection install -r requirements.yml
```

## Before opening a PR

```bash
./scripts/check.sh
```

This runs everything: bash and Jinja syntax, `shellcheck`, the `tenon setup` and bootstrap
tests, the callback plugin, the layer contract and the run-state contract with
their negative paths, and `ansible-lint`. Both linters are **required** — the
script fails if either is absent rather than skipping it, because a fresh
machine is exactly where a tool is missing and where "passed" has to mean it.

Output is quiet (one line per section, the tail of a failure, the log path);
`./scripts/check.sh <section>...` runs only those, `--list` names them, `-v`
streams everything.

`ansible-lint` rules waived on architectural grounds are documented in
[.ansible-lint](.ansible-lint). `shellcheck` findings are waived **inline, at the
line, with a reason** — never globally — so each waiver is reviewed where it
applies.

Extend the tests when you touch what they cover:

- **`tests/setup.py`** — `tenon setup` driven with scripted answers: the capability and question prompts, the precedence (default < prior < preset), a preset that is never persisted, hidden unofferable options, `validate` re-prompts, `--answers`/`--json`/`--preset`, the no-terminal exit (64), the layers stage, and that the file written is canonical. That path only executes on
  a fresh machine, which is exactly where nobody is watching: it once shipped a
  capability menu that selected nothing at all, silently, because the prompt and
  the capability list were both reading stdin. Only driving the prompts with
  scripted answers can see that class of bug.
- **`tests/bootstrap-prompts.sh`** — what bootstrap still owns: the hand-offs (layers stage, `tenon setup` with `--answers` forwarded, then the first apply through the rendered `tenon` command: busy 75, failed apply, failed check), the restore offer, checkout detection and the fork override.
- **`tests/runner.sh`** — the rendered runner with `git`/`ansible-pull`/`brew` stubbed: connectivity retry, run lock, success stamps, `status`, `history`/`log`/`progress`/`version` and their `--json` shapes (compared with the golden outputs in `tests/fixtures/golden/`; `GOLDEN_UPDATE=1` rewrites them, review the diff), `layers new`, `layers lint` through the real module, `orphans`.
- **`tests/runstate.py`** — the read-only commands' module (`scripts/tenon_runstate.py`) in-process: which run `progress.jsonl` belongs to, the stalled threshold, staleness arithmetic, history rows, the runtime-against-pins rule. `render-runner.py` deploys the module next to a rendered runner.
- **`tests/{robustness,repositories,logins,upgrade}.yml`** — roles against scratch HOME/repos and a stub `brew`.
- **`tests/{state,manifest,orphans,truncation,failure,scheduled-agents}.yml`** and `tests/packages-record.yml` —
  the run-state callback and the scheduled-agent lifecycle: what a run records,
  the inventory and its orphans (files and packages), truncation, and that a
  failed run says so.
- **`tests/fixtures/merge/`** (read by `tests/setup.py`) — the menu merge of `tenon_machine.py` (capabilities, questions, presets only; no vars): menu order, the winner of each
  overlapping id, `adopt_if_present` presence, empty and malformed files. The engine's side (vars merge, the winner as
  Ansible sees it, templated paths) is `tests/contract.yml`.
- **`tests/cli-first-run.sh`** — the `cli`-tagged play run for real with no `machine.yml` and no layer cache (what `bootstrap.sh --events` leaves), then `status`, `version`, `history`, `progress`, `log --list`, `questions`, `presets`, `layers list|add` and `setup --json --answers` through the command it deployed (which includes the `tenon_runstate.py` helper).
- **`tests/machine-cli.sh`** (with `tests/fixtures/machine-{canonical,legacy}.yml`) — the one `machine.yml` writer and the commands over it, through the rendered runner against a scratch HOME and local git repos: canonical byte-for-byte round-trip, `layers list|add|move|pin|remove` (rollback, pruning, cache deletion), `questions`, `answer`, `presets`, `capabilities select|deselect`, the `run.lock` refusal (75), and that `tenon-layers` and the module reject the same bad layer entries.
- **`tests/merge-pin.yml`** (with `tests/fixtures/merge-pin/`) — the merge outputs of a three-layer fixture (vars, questions, presets, capabilities, file/template resolution, `{{ home_dir }}` values) compared with `expected.json`; `GOLDEN_UPDATE=1 ./scripts/check.sh merge-pin` rewrites it, review the diff.
- **`tests/contract.yml`** — the merge logic. Confirm registered list vars merge by
  their type, scalar vars take the last layer's value, a shared capability id resolves to the last layer's entry, and machine-local settings stay out of layer `vars.yml`.
- **`tests/negative.yml`** — the guards, driven by the table in the `negative` section of `check.sh`: one row per bad layer written inline (reserved names and prefixes, the machine tier, a question `set:`, `schema_version`, malformed YAML and `capabilities.yml`). These assert a bad layer is
  *rejected for the stated reason*, so a guard cannot silently degrade into a
  no-op that still looks like a passing suite.
- **`tests/fixtures/lint/`** — the layer linter (also the `cycle` and `yaml11` layers; `lint-conflict/` covers machine.yml ordering, later layers replacing earlier values (noted by lint) and capability ids several layers declare). Capabilities, questions and
  presets refer to each other by id, and every such reference fails *silently*
  when wrong: a preset naming a capability that does not exist simply selects
  nothing. Each broken reference in the fixture must be reported by name.

Lint your own layers after editing them (one layer alone, or the stack in the order `machine.yml` gives):

```bash
tenon layers lint --cache ~/.local/share/tenon/layers --machine ~/.config/tenon/machine.yml
./scripts/tenon-layers lint --layer ../tenon-layer-work
```

`tenon layers lint` passes the cache and `machine.yml` itself. Without `--machine`, `--cache` reads the layers by name and notes no overrides.

Every `shell_config_files` key must resolve to `files/<key>` or `templates/<key>.j2` (in the linted layer, or anywhere in the stack with `--cache`).

It also reports capabilities that appear in no preset — a report, not an error,
since presets are curated on purpose.

## Changing the contract

There are two `schema_version`s, and only one of them is public.

The **layer contract** — the variable interface plus the `schema_version` in a
layer's `layer.yml` — is the public API; see
[docs/architecture.md](docs/architecture.md). Layers are separate repos owned by
other people, so a breaking change here strands them. Bump it, along with the
orchestrator's supported maximum in `local.yml`, `bootstrap.sh` and
`scripts/tenon-layers` — `check.sh` asserts all three agree.

The **run-state file** (`~/.local/state/tenon/last-run.json`) carries
its own `schema_version`, and it **is a contract**, as are the other state files
and the `--json` outputs: tenon-ui reads them. Bump the version on a breaking
change; see "The state-file schemas" in [docs/architecture.md](docs/architecture.md).

## Gotchas that bite engine code

- **Command tasks must use `argv:`** when any path can contain a space. The
  `code` binary lives under `/Applications/Visual Studio Code.app/...`, and a
  plain string is split on whitespace by `ansible.builtin.command`.
- **The `homebrew`/`homebrew_cask` modules skip entirely under `--check`**, so a
  dry run cannot report package drift. Where that signal matters, emit it from a
  `check_mode: false` read-only task instead.
- **A bare YAML `key:` parses to `None`, which is *defined*** — `| default([])`
  does not fire on it. The layer merge drops null-valued keys structurally for
  this reason; any new ingestion point for hand-editable YAML needs the same care.
- **Jinja reads `{#` as a comment-open, even inside a shell `#` comment.** Bash
  array-length syntax is therefore hazardous in a `.j2`; wrap it in `{% raw %}`
  or keep the file out of `templates/`.
- **`callback_plugins/` is the only Python here, and it runs inside every
  `ansible-pull`** — including the unattended ones, where a traceback surfaces
  at 09:00 in a LaunchAgent log nobody opens. Every hook is wrapped in
  `try/except` on purpose: reporting is strictly less important than converging,
  and a bug there must never fail a machine's provisioning. Reach for a plugin
  only when the alternative is parsing Ansible's console output — that was the
  justification for this one, and `ansible-pull` interleaving two JSON documents
  with `[WARNING]` lines is why.

More of these, with the failures that produced them, are in
[docs/findings.md](docs/findings.md).

## Where rationale lives

**Rationale lives in [docs/architecture.md](docs/architecture.md). Code states
the rule in a line or two and points there.**

This repo records *why* things are built the way they are, which is worth
keeping — but the same argument had been written out in full in up to six
places, and prose that exists twice is prose that goes stale in one of them. The
layers already learned this once: `capabilities.yml` in both content layers says
"the schema is defined once, in the engine — do not restate it here, that is how
the two copies drifted apart before."

So, when you are about to explain a decision in a comment:

- Is it **what this variable means**, or the **shape of an item** in it? That is
  interface documentation — it belongs next to the variable.
- Is it **why the design is this way**, what was rejected, or what broke once?
  That belongs in `docs/architecture.md`. Leave a one-line rule and a pointer.

A comment that reads like a paragraph is a signal you are writing the second
copy.

## Adding a role or capability

- New roles go under `roles/` and into the `roles:` list in `local.yml` with a
  tag (and a `when:` capability gate if optional).
- Apply the litmus test first: if configuring the tool is just placing a file,
  it is **data** — a capability `config:` entry — not a new role. Only shell out
  to a tool's CLI when a file cannot express it.
- New optional tools are **capabilities in a layer**, never in the orchestrator.
  See [examples/example-layer/capabilities.yml](examples/example-layer/capabilities.yml).
- The litmus test has one documented exception: a role is also justified when a
  file needs a **lifecycle command** run after it is written, which a `config:`
  entry cannot express. `scheduled_agents` exists only because launchd must be
  told to reload a changed plist. See "The engine names no tool" in
  [docs/architecture.md](docs/architecture.md).
- When you add a role, update the roster paragraph in `docs/architecture.md` —
  it enumerates every role by name and nothing else will catch it going stale.
- If the role exposes a variable a layer is meant to set, add a commented
  example to [examples/example-layer/vars.yml](examples/example-layer/vars.yml).
  That file is the only documentation of the public variable interface.
