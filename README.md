# tenon

Generalized macOS and Arch Linux provisioning framework. An Ansible **orchestrator** (the
engine) consumes pluggable **content layers** (your data), so the core stays
public and shareable while personal and work data live in separate repos.

Scheduled LaunchAgents (macOS) run each morning: at 09:00 managed tools are upgraded, at
10:00 the playbook re-runs in check mode and notifies you when the machine has
drifted from the declared state — across the orchestrator *and* every layer.
Layers can schedule jobs of their own on the same mechanism (see
`scheduled_agents`).

## Why layers?

The orchestrator defines *how* to configure a Mac. It contains **no personal
data** — only safe empty defaults. Everything machine-, person-, or job-specific
comes from content layers you plug in:

| | Repo | Contains |
|---|---|---|
| **Orchestrator** | this repo (public) | roles, bootstrap, contract, example layer |
| **Public layer** | `tenon-layer-public` | baseline brew tools, editor settings, prompt, capabilities |
| **Personal layer** | `tenon-layer-personal` (private) | personal repos & tools |
| **Work layer** | `tenon-layer-work` (private) | employer repos, dbt project/schema |

Changing jobs = swap one layer, touch nothing else.

## Requirements

- **macOS 13 Ventura or newer, Apple Silicon (arm64)**, with Homebrew at
  `/opt/homebrew` and the **Xcode Command Line Tools** (Homebrew's installer
  triggers the OS dialog); **or**
- **Arch-based Linux** (pacman; tested on CachyOS). `paru` and `flatpak` are used
  when present. No scheduled runs on Linux yet: run `check`/`apply` by hand.

The playbook asserts one of those; package managers are detected, and layer
content for an absent one is skipped (see "Platforms and package managers" in
[docs/architecture.md](docs/architecture.md)).

## Quick start

```bash
# One-liner on a fresh Mac (must be run from a terminal — bootstrap is interactive):
bash <(curl -fsSL https://raw.githubusercontent.com/mauro-lanza/tenon/main/bootstrap.sh)

# Or clone first after GitHub SSH auth (gives you the repo for later edits):
git clone git@github.com:mauro-lanza/tenon.git
cd tenon
./bootstrap.sh
```

Bootstrap prompts for layers and setup decisions, so it needs a terminal. Piping
(`curl … | bash`) also works — the script reattaches stdin to `/dev/tty` — but
process substitution is preferred because it never puts the script on stdin in
the first place. With no TTY at all (CI, `nohup`), bootstrap fails with an
explicit message rather than silently accepting every default.

`bootstrap.sh` runs four phases:

0. **Prerequisites + GitHub auth** — platform check → Xcode CLT → Homebrew →
   `yq`/`git`/`gh` → the pinned engine runtime (`uv`-managed Python +
   ansible-core + mitogen, from `runtime.yml`) → `gh auth login`. Auth completes
   before any layer is cloned, and readiness is confirmed with a real
   `git ls-remote` over SSH.
1. **Layer selection & fetch** — define your layers (persisted to
   `~/.config/tenon/machine.yml`); the first play clones each into
   `~/.local/share/tenon/layers/<name>/`, validating `schema_version`.
2. **Build the machine declaration** — offer the layers' presets as a starting point, then
   merge every layer's `questions.yml` into one set of decisions and every
   `capabilities.yml` into one menu, prompt for both, and write
   the same `machine.yml`. Git identity is one of those decisions, so a private
   layer can pre-fill it rather than have it retyped.
3. **Run Ansible** — `ansible-pull` this orchestrator with the merged input.

## Writing your own layer

Copy [examples/example-layer/](examples/example-layer) into a new git repo:

```
your-layer/
  layer.yml         # manifest (required): name, schema_version
  capabilities.yml  # selectable capability bundles (menu + config + adopt)
  questions.yml     # optional single-select/free-text machine decisions
  presets.yml       # optional named starting points for the `tenon setup` prompts
  vars.yml          # optional variable values (the role interface)
  files/            # optional static files roles resolve by key
  templates/        # optional templates roles resolve by key
```

Add it during `bootstrap.sh` Phase 1, or edit
the `layers:` block of `~/.config/tenon/machine.yml` directly (see
[machine.example.yml](machine.example.yml)). The list order is the merge order:
the last layer wins.

The **variable interface** plus `schema_version` is the public API. Merge rules,
the capability model, and reserved keys are all specified in
[docs/architecture.md](docs/architecture.md).

## The `tenon` command

One command in `~/.local/bin` operates the whole system. It owns the
`ansible-pull` invocation — repo, branch, machine declaration, layer cache —
so the scheduled agents and everything you type by hand can never drift apart.

- `tenon apply` — reconcile the machine now. Streams to your terminal.
- `tenon check` — the same check the 10:00 agent runs (never mutates).
- `tenon upgrade` — upgrade managed tools **including casks**, with
  confirmation. The 09:00 agent already upgrades formulae, Galaxy collections
  and Node; casks are left to this command because they can raise a `sudo`
  prompt that an unattended agent has no TTY to answer.
- `tenon log [n]` — tail the most recent run's log; `log --list` shows
  every log kept.
- `tenon status` — what the last run did, and how long since the last
  successful scheduled one. Reads a state file rather than re-running anything,
  so it is instant. `--json` for machines. The scheduled modes exit 0 when the
  repo is unreachable — a closed laptop is not a fault — so this is what makes a
  machine that quietly stopped syncing distinguishable from a healthy one.
- `tenon manifest`, `history [n]` and `progress` — what this system
  manages, the last runs, and what a run is doing now.
- `tenon machine <init|push|list|pull>` — back up this machine's
  `machine.yml` to a **private** repo, one file per machine, and restore
  another machine's. `bootstrap.sh` offers the same restore on a fresh Mac,
  before layers are configured — a restored declaration names its own. `machine.yml` is the whole declaration — layers, answers
  and selections — and `bootstrap.sh --answers` replays one non-interactively,
  so a backup *is* a restorable machine. `pull` writes a file for you to review and
  pass to `--answers`; it never overwrites the live `machine.yml`.
- `tenon repos` — scaffold a `repositories.yml` from this machine's
  checkouts. To clone the ones that are *missing*, run
  `tenon apply --tags repositories`.
- `tenon capture` — read-only; diffs this machine's live macOS
  `defaults` against the values declared by your layers and emits paste-ready
  YAML, so a setting you tweaked in System Settings can be adopted back into a
  layer. `tenon capture --domain <domain>` dumps every key in a domain.
- `tenon layers sync …` — refresh the content-layer cache. `layers lint` checks references (and `machine.yml` selections); `layers new NAME` scaffolds a layer. Fork the engine with `BOOTSTRAP_OWNER` (see `docs/operations.md`).

`tenon` with no arguments prints this list.

## Documentation

- [docs/architecture.md](docs/architecture.md) — the orchestrator + layer
  contract, and the reasoning behind it.
- [docs/operations.md](docs/operations.md) — what a run does to the machine, and
  what it will and won't touch.
- [docs/findings.md](docs/findings.md) — failures with known causes, and choices
  that look wrong until you know what went wrong.
- [CONTRIBUTING.md](CONTRIBUTING.md) — development setup and checks.

## License

[MIT](LICENSE).
