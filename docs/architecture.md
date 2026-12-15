# Architecture

`tenon` is the orchestrator: it owns bootstrap, the Ansible roles, the
merge logic, and the layer contract. Personal, work, and shareable machine
content live in content layers.

## Layer contract

Each layer is a git repo with this structure:

```text
layer.yml         # required manifest: name, schema_version
capabilities.yml  # optional selectable capabilities (packages, config, adopt, reminders)
questions.yml     # optional setup questions that set layer vars
presets.yml       # optional named bundles of answers + capabilities
vars.yml          # optional role variable values
files/            # optional static files resolved by roles
templates/        # optional templates resolved by roles
```

Merge `priority` is declared in the *manifest*
(the `layers:` block of `~/.config/tenon/machine.yml`), not in
`layer.yml` — one source of
truth, so a layer cannot disagree with the machine about its own ordering.

The public API is the role variable interface plus this `schema_version`. A
layer must declare exactly the version the orchestrator supports, so a breaking
change (3: vars merge by registered type; 2: `packages:` mappings replace `homebrew_baseline_*`) rejects old layers
instead of silently ignoring their vars. Bump it in all three places that state it —
`tenon_schema_version` in `local.yml`, `SCHEMA_VERSION_MAX` in
`bootstrap.sh`, and the default in `scripts/tenon-layers` — when
changing that contract in a breaking way. They cannot import from each other, so
`check.sh` asserts they agree instead.

A layer that disagrees with the engine is repaired, not just rejected: core's
pre-tasks compare each cached layer's version with the engine's and, on a
mismatch, re-run the engine's own `scripts/tenon-layers sync` with the
engine's version. The installed runner bakes the version in at deploy time, so
after an engine update it still syncs with the old one; this step is what lets
the first run after the update succeed. A layer whose origin has not moved to
the new schema still fails, with `engine-layers` (`tenon_machine.py`) naming the layer.

Not to be confused with the `schema_version` on the state files below, which
are a separate contract.

### Trust, and pinning a layer

A layer is code that runs as you, not configuration. It can add shell snippets
that execute at every shell start, `post_clone` commands, and LaunchAgents, so it
can already do anything its path-based limits would try to forbid. That is why
`dest` is not confined to `$HOME`: it would only catch typos, and would read as
a security boundary it is not. The boundaries that do hold are the reserved keys
and the machine tier (see below), which stop a layer reaching the engine itself.

Layers are trusted code, self-hosted by the user or their organization. The
reserved-key guard protects machine-tier settings from accidental or
mis-scoped overrides, not against a hostile layer, so `post_clone` and layer vars
that reach a shell are by design.

What a layer repo is trusted *not to do* is change under you. By default a layer
follows its repo's default branch, hard-reset on every sync, so a push reaches
every machine at the next 09:00 run. The sync is fetch plus hard-reset, not `pull`:
`pull --ff-only` succeeds when the cache is *ahead* of origin, so a stray local
commit would survive and drift checks would run against modified layer content.
For a layer you do not control, set `ref:`
in its `machine.yml` entry (a tag, branch or commit sha). The cache is then held
at exactly that commit and moves only when the `ref:` is edited. A pinned layer
is always a detached checkout, so unpinning returns it to the branch
(`tenon layers pin NAME REF|--unpin`).

### machine.yml has one writer and one validator

`scripts/tenon_machine.py` reads and writes `machine.yml`; nothing else does.
`load_machine` rejects, naming the key, a layer-entry key other than `name`,
`repo`, `priority`, `ref` and a top-level key other than `layers`, `answers`,
`selected_capabilities`; it also holds the only definition of a valid entry
(`check_layer`: a name that becomes a path segment, a `repo` and `ref` that may
not start with `-` because they reach `git`, a numeric priority, no duplicate
names). `tenon-layers sync` calls it (`tenon_machine.py validate`) before any git
call, as do `layers add|pin`, so the rules exist once.

`emit_machine` is a hand emitter: PyYAML's dump cannot place the section
comments and blank lines, and quotes by heuristic. Its output is the canonical
text, which `load_machine` plus `emit_machine` reproduce byte for byte (the
fixed header carries no date, so a rewrite of a canonical file is a no-op). A
file in another layout, such as the dated one an older bootstrap wrote, keeps its data and
takes the canonical layout on its next write. `write_machine` checks that the
text parses back to the same data, writes a temp file in the same directory
(mode 0600), fsyncs and `os.replace`s it, and refuses control characters. The
reserved-key guard stays in the layer merge: the writer emits only the three
top-level keys, and `answers` are values of declared questions, never var names.

`tenon setup` is the one place the questions are asked. Its prompts are plain
stdin/stdout in `tenon_machine.py` (a bash prompt in `tenon.j2` would duplicate
the module's validation and merge). Prompting takes no lock; through the CLI the
module writes its plan to a file and `tenon.j2` records it with `setup-commit`
under `run.lock`, as a child process. Starting values follow the precedence
below (declared default, prior answer, preset); `--json` and `--answers` run
without prompts, and a run that changes nothing writes nothing.

A layer added or pinned is synced before it is recorded, so a bad repo, ref or
`layer.yml` never reaches `machine.yml`; a failed pin syncs the previous ref again
(its current commit, not necessarily the one it was on). Removing a layer deletes its cache and
drops the answers and selections that only it declared (ids no remaining layer
declares, on any platform); ids that were already undeclared are left for lint.

## Merge rules

Layers form a deterministic total order: `priority`, then manifest order in
`machine.yml` (on a tie the later entry is higher). The merge is a pure function of
the layers and `machine.yml`; rendered files, the layer cache and provenance are
derived from it. It has one implementation, `scripts/tenon_machine.py`; Ansible
receives the merged result and never merges layers itself, so lint, `tenon explain`,
tenon-ui and apply see the same values.

This is not last-writer-wins. Nothing writes concurrently, so there are no true
conflicts, only deliberate overrides by a layer the user ranked higher: a fold over
an ordered log of inputs, with state derived from it
([Kleppmann and Beresford](https://arxiv.org/abs/1608.03960),
[Kleppmann on Samza](https://www.confluent.io/blog/turning-the-database-inside-out-with-apache-samza/)).

### Merge types

Every list or dict var has exactly one merge type, declared once in `VAR_TYPES`;
layers never choose it ([Nix option types](https://github.com/NixOS/nixpkgs/blob/master/lib/types.nix)).
A list or dict var with no entry is an error at apply and in lint. A scalar var is
won by the highest layer, and apply prints each such override. A var set to null,
or an entry field set to null, is an error: null never deletes
([RFC 7386](https://datatracker.ietf.org/doc/html/rfc7386) deletes on null, a trap
Helm inherits); use `enabled: false`.

| Type | Rule |
|---|---|
| `set`, and `set-map` (a map of package manager to a set) | Union across layers, sorted, no duplicates. No per-item deletion: disable or override the entry that contributes the item. |
| `registry` | Entries keyed by declared fields; a higher layer replaces a whole entry. |
| `ordered-registry` | `registry` plus an optional numeric `order:` (default 1000, as Nix `mkOrder`); sorted by `order`, then by the position the key was first declared (lowest layer first, then file order). An override keeps that position. |

Ordering is its own axis, not part of the key
([Kubernetes `$setElementOrder`](https://github.com/kubernetes/community/blob/master/contributors/devel/sig-api-machinery/strategic-merge-patch.md)
keeps it separate too).

| Var | Type | Key |
|---|---|---|
| `repositories` | registry | `folder` |
| `shell_config_files` | registry | `key` |
| `shell_snippets` | registry | `name` (the snippet filename without `.j2`) |
| `macos_defaults` | ordered-registry | `domain` + `key` + `host` (`host` optional: ByHost entries use `currentHost`) |
| `macos_conditional_defaults` | registry | `app` |
| `scheduled_agents` | registry | `label` |
| `extension_managers`, `logins`, `editors` | registry | `id` |
| `git_conditional_identities` | registry | `condition` |
| `git_config_sections` | registry | `section` + `option` |
| `zsh_env` | registry | `name` |
| `zsh_plugins`, `zsh_path_prepend` | ordered-registry | `path` |
| `opencode_permissions`, `orchestrator_permissions` | ordered-registry | `action` + `resource` (`effect` is the value) |
| `packages_baseline` | set-map | manager |
| `packages_cask_adopt`, `packages_cask_upgrade_exclude`, `docker_cli_plugins_extra_dirs`, `git_global_gitignore_entries` | set | |

The permission rules are layer data only; the roles and templates read the merged
`opencode_permissions` and `orchestrator_permissions` directly. Without `order:`
they keep layer order, then declaration order. The template's own rules (catch-all
`*` ask, the built-in allows and denies) stay in the template; opencode is
last-match-wins (see `tenon-layer-public/templates/opencode.jsonc.j2`). An `editors`
entry carries both `git_editor` and `editor_command`.

Capabilities, questions and presets merge by `id` as registries too, and each
layer's files form registries keyed by filename or path ("Files and snippets").
Capability `config:` entries belong to their capability and are overridden only by
overriding it. Two capabilities whose `config:` entries render to the same `dest`
on one platform (`{{ home_dir }}` and `{{ homebrew_prefix }}` expanded; an entry's
`platform:`, else the capability's platforms) cannot both deploy: only one file can
be there. It is an error, naming both capabilities and layers, in `lint --machine`
and in `engine-layers` when both are active on that machine and platform (selected,
or implied by an answer or default). In a layer-only lint, with no machine to say
what is active, it is a warning: they may be alternatives behind one question.
Judged on the winning declaration of each id.

An entry in `capabilities.yml`, `questions.yml` or `presets.yml` may carry only the
keys the layer interface defines (`ENTRY_KEYS` in `tenon_machine.py`, the one
allow-list) plus `override`. An unknown key is a lint error and fails `engine-layers`
at apply, like a var shape error; a typo would otherwise be a silent no-op.

### The entry is the unit of override

A higher layer replaces the whole entry; fields are never merged. Field merge needs
a typed field set per entry, which Nix has and a YAML layer does not; Kubernetes needs
`$patch: replace` and `$retainKeys` to get whole-entry semantics back. Whole-entry
replacement keeps the result readable from one file.

### Overrides, deletion and locks

These rules apply to var registries (`override`, `locked`, `enabled`; `order` on
ordered ones). Capabilities, questions and presets take `override` only.

- Redefining an entry a lower layer defined needs `override: true` on the higher
  entry (a var registry entry, capability, question or preset); an identical entry
  is a no-op. Without it, lint fails naming both layers and files, and the higher
  layer still wins at apply. `override` is a merge directive: the merged output of
  capabilities, questions and presets does not carry it.
- `override: true` on an entry nothing lower defines is a lint error: it is stale.
- Same priority, same key, different value is a lint error naming both files (Nix
  "defined multiple times"), for registry entries, capabilities, questions,
  presets and scalar vars. Within one layer, a key declared twice in one file
  with different values is an error at apply.
- `enabled: false` is the only tombstone ([systemd masking](https://www.freedesktop.org/software/systemd/man/latest/systemctl.html#mask%20UNIT%E2%80%A6));
  absence means enabled. Tombstones stay in the merge, so `explain` shows who
  disabled what.
- A lower layer may set `locked: true`. Overriding or disabling the entry is a lint
  error, and `explain` shows the action `lock-bypass`. Locks are advisory: the user
  owns layer order ("Trust"), so a lock states an organization's intent and does
  not enforce it; hard enforcement is MDM. An answer outranks a lock like any
  layer var. `engine-layers` lists every bypass (a higher layer's override or
  disable, or an answer that sets a var holding a locked entry to something other
  than its merged value) as `tenon_lock_findings`; the core role logs each and the
  keys go to the `merge` field of the run summary and history row. Bypasses are
  advisory, not drift: apply proceeds, `tenon check` counts nothing, and
  `tenon status` shows `Locks bypassed: N` from the last run until a run has none. Not adopted: CSS
  [`!important`](https://developer.mozilla.org/en-US/docs/Web/CSS/Guides/Cascade/Introduction#cascading_order),
  which reverses layer order, and VS Code
  [policy scope](https://code.visualstudio.com/docs/enterprise/policies), which
  needs an authority outside the user.
- Overriding a scalar var of a lower layer is how layers are meant to combine: a
  lint warning, never an error.

Every directive is declared in the engine; an unknown key on a registry entry, a
non-boolean flag or a non-numeric `order` is an error at apply. Kubernetes silently
ignores unknown fields, which hides typos as no-ops.

### Files and snippets

| Input | Resolution |
|---|---|
| `files/`, `templates/` (config files) | The highest layer supplying the key wins; within one layer `templates/<key>.j2` beats `files/<key>`. Absent files are skipped, not an error. |
| Shell snippets (`files/shell/*.zsh[.j2]`) | Keyed by filename without `.j2`; a higher layer's snippet shadows a lower one of the same name ([systemd drop-ins](https://www.freedesktop.org/software/systemd/man/latest/systemd.unit.html#Description)), so renaming one breaks shadowing. |

A snippet is disabled by data: a `shell_snippets` entry `{name: <filename without
.j2>, enabled: false}` (a higher layer re-enables it with `override: true`). Like
every registry it follows layer order: the entry disables a snippet whose winning
file comes from its own or a lower layer. A lower layer's entry for a snippet a
higher layer supplies has no effect and, like an entry naming a snippet no layer
supplies, is a lint error. `engine-layers` lists the disabled names as
`tenon_disabled_snippets`; the shell role keeps them as candidates that are never
deployed, so a copy from an earlier run is removed with the other stale snippets.
`explain snippet:<name>` shows the entry's `disable` after the files that supply it.
Never disable by an empty file. "File vs template resolution" covers the lookup.

### Questions and answers

A question's `options_from` derives its options from a registry (see "The
question model"). Answers stay in `machine.yml` as the user's explicit pin of a value
([update-alternatives manual mode](https://manpages.debian.org/stable/dpkg/update-alternatives.1.en.html))
and are applied after the var merge. A `select` whose `default` or stored answer is
not offered, because a layer disabled its entry or the platform cannot offer the
capability it implies, is an error at apply and in lint.

### Provenance

For every merged capability, question, preset, top-level var, registry entry
(`<var>[<key>]`, key fields joined with `:`), config file (`file:<key>`) and snippet
(`snippet:<filename>`) the merge records each layer's `Definition`, lowest first:
layer, file, `action` and value supplied. Actions are `set`, `override`, `merge` (a
dict var over a lower one), `append` (a list var over a lower one), `disable` and
`lock-bypass`. `tenon explain <key> [--json]` prints the winner first, then each
definition it overrode; tenon-ui consumes the JSON. Lint and `explain` read the
record the merge functions produce (`merge_entries`, `merge_var_files`); neither
recomputes a merge. Layers are hard-reset on sync, so earlier inputs cannot be
recomputed after the fact; each history row therefore carries a `merge` summary
(layer commits, override and tombstone counts, bypassed locks; "Run history").

### Schema evolution

- The engine accepts exactly its own `schema_version` (3). A layer on another
  version is refused naming `tenon-layers migrate`.
- `tenon-layers migrate --layer DIR [--write]` rewrites a schema 2 layer
  mechanically (renamed vars, keyed entries, sorted sets, new version), printing a
  diff unless `--write`. It preserves unknown keys ([Protobuf](https://protobuf.dev/programming-guides/proto3/#unknowns)),
  not comments, and refuses to rewrite files with uncommitted changes.
- A retired var or capability key (`opencode_permissions_extra`, `git_editor`,
  `homebrew_baseline_*`, `type:`) is reserved: using it fails with a rename or
  removal message (Nix `mkRenamedOptionModule`;
  [Protobuf `reserved`](https://protobuf.dev/programming-guides/proto3/#fieldreserved)).

### Not adopted

| Feature | Reason |
|---|---|
| Extra priority levels (Ansible's 22 variable levels, Nix `mkForce`) | One total order is explainable; more levels need a second table to read. |
| Field-level merge | Needs typed fields per entry. |
| Before/after ordering | Numeric `order:` is enough and cannot cycle. |
| Global merge switches (Ansible `hash_behaviour`) | One setting changes every layer's meaning. |
| Preset composition | Presets are a pure prefill, not merge inputs. |

## The capability model

Selecting a tool records its capability `id` in `selected_capabilities` — the
only selection state in `~/.config/tenon/machine.yml`. The engine merges every layer's
`capabilities.yml` into a registry (in `tenon_machine.py`, see "Merge rules") and derives the whole role interface from it,
so the engine hardcodes no package names or paths:

- **active capabilities** = `selected_capabilities` ∪ any capability whose
  `adopt_if_present` path exists (adopting an already-installed tool).
- **packages** (`tenon_packages_optional`, manager -> names) come from
  the *selected* capabilities' `packages:` mapping, and **extensions**
  (`extension_optional`, extension manager -> ids) from their `extensions:`
  mapping. The engine names no editor; extension managers are layer data
  (`extension_managers`). There is no `type`: what a capability installs is
  exactly the keys it declares.
- a capability may declare `requires: <id>`, and is then **offered** only when
  that one is selected earlier in the run or already present (via its
  `adopt_if_present` path). This replaced a hardcoded `command -v code` probe.
  Note the scope: `requires` is a *menu* gate, enforced in `tenon setup`
  against the merged registry. The engine does not re-check it, so a
  `selected_capabilities` list that names a gated id — hand-edited, or carried
  in via `--answers` from an older machine — still installs it. That is
  tolerable because machine.yml is the machine's own declaration, but it
  means `requires` constrains what you are *asked*, not what can be *applied*.
- **config deploys** (`tenon_config_deploys`) and **reminders**
  (`tenon_reminders`) come from the *active* capabilities. A `config:`
  entry is `{src, dest, executable?}`. The deployed file's **mode is left
  unmanaged** unless `executable: true` asks for `0755` — pinning a mode makes
  any tool that chmods its own config file register as drift on every scheduled
  check, forever. `executable` exists because a `templates/<src>.j2` cannot
  inherit the source file's exec bit the way a `files/<src>` copy does.
- Roles and shell snippets gate on membership in the active set; a snippet
  self-declares its gate with a `# cs:requires-capability: <id>` directive.

That selected/active split is deliberate: install only what you asked for, but
manage the config of anything already present.

Always-on **baseline** content (`packages_baseline`, `macos_defaults`,
`git_config_sections`, …) is plain flat layer vars, separate from opt-in
capabilities.

## Platforms and package managers

The engine runs on macOS (Apple Silicon) and Arch-based Linux. Two rules keep
platform differences in one place and out of the files it writes.

**One platform profile.** Everything that differs between platforms is in
`roles/core/vars/platform/<system>.yml`, which `core` loads first by
`ansible_facts['system']`: `homebrew_prefix`, the uv and log paths, which role
owns scheduling (`launchd` or none) and system settings (`osx_defaults` or
none), the candidate package managers with their probe paths, and the notification command the
runner needs. `local.yml` and the
roles read the profile; nothing else branches on the OS. `check.sh` asserts
every profile has the same keys, and that `bootstrap.sh` (which runs before any
profile can be read) agrees on `homebrew_prefix`.

**Render for the platform, never branch at runtime.** Templates take their
platform-specific parts from the profile (engine) or from per-platform layer
vars (layers), so a deployed file contains only this machine's code: the Linux
runner has no `osascript`, the Linux `.zshrc` names no Homebrew path. Layers do
this with `vars/<platform>.yml`, merged after `vars.yml` on that platform only;
a template reads a plain value (`zsh_theme`) instead of testing which platform
it is on. `check.sh` renders the runner once per profile and checks each.

A capability's `config:` entry may carry `platform: Darwin|Linux` for files that
only make sense on one OS (a macOS app bundle). `core` drops the other
platform's entries when it flattens `tenon_config_deploys`, so they are neither
deployed, recorded in the manifest nor reported as drift.

**Package managers are detected, not declared.** `core` stats the profile's
candidate managers (macOS: `brew`, `cask`, `uv`; Linux: `pacman`, `aur` via paru,
`flatpak`, `uv`) into `tenon_package_managers`, then resolves
`tenon_packages` (manager -> names): each layer's `packages_baseline`
plus the selected capabilities' `packages:`, for detected managers only. The
`packages` role loops over those, one task file per manager and action
(`converge/<m>.yml`, `upgrade/<m>.yml`), so adding a manager is a profile entry
plus two task files. Homebrew taps are derived from
`owner/tap/name`, so a tapped package cannot forget its tap.

**Capability platforms.** `scripts/tenon_machine.py` owns the capability registry
(`registry`, printed by `tenon capabilities --json`; `merged` and `tenon-layers
capabilities` read it). Where a capability applies is derived there from the
winning layer's declaration: its optional `platforms: [Darwin|Linux]` if set, else
the platforms whose managers (the `package_managers` of each
`roles/core/vars/platform/*.yml`, read at run time from `TENON_PLATFORM_DIR`, the
copies the CLI deploys to `~/.local/share/tenon/platform/`; a checkout uses the repo's) appear in its `packages:`, plus any
`extensions:` (every platform) and the `platform:` of its config entries; nothing
platform-specific means both. Each list is then narrowed by the capability's
`requires` chain, reported as `platforms` and `offerable`.
Bootstrap's layer prompts and `tenon setup` (menu, preset entries, question options via `implies:`, through the
merge module), `capabilities
select` (exit 64) and `lint` (a capability offerable nowhere, or a preset naming
one) all use it; apply only warns about a selected capability that is not
offerable (`tenon_unofferable_selections`), the backstop for a hand-edited
`machine.yml` or an `--answers` file. Lint judges the winning layer's declaration
of each id too, not a union across layers.

Derivation was chosen over a layer-declared platform list because a declared list
is one more string that can be wrong, and the failure is the same silent "found
nothing" every other id lookup here suffers from; `platforms:` exists only for
what cannot be derived (a config-only capability for one platform). Layers split by owner
(public, personal, work), never by platform: a platform-only value goes in that
layer's `vars/<platform>.yml`.

**pacman is install-only.** Missing names come from `pacman -T` (local database,
honours `provides`, no root), and installs use `pacman -S --needed` against the
current sync database. Never `-Sy`: refreshing the database without upgrading is
a partial upgrade, which Arch does not support. For the same reason the upgrade
role does not upgrade pacman or AUR packages one by one; that is the system
updater's job (`pacman -Syu`, `paru`, Shelly). Flatpak apps go to the **user**
installation, which needs no root; an app already present system-wide counts
as installed and is not duplicated. Nothing is ever removed.

**uv installs Python tools.** `packages: {uv: …}` takes `uv tool install`
targets: a PyPI name, `name@git+https://…`, or an absolute directory. Capability
strings are templated, so a layer installs its own checkout as
`{{ tenon_layer_cache }}/<layer>`. uv rebuilds a directory source on every
install, so the engine installs one only when no tool receipt records it or a
file in it is newer than that receipt (which uv rewrites on each install): this
catches edits without a version bump, and a layer re-sync only costs one reinstall.
Named tools install once and move with `tenon upgrade` (`uv tool upgrade`);
directory sources are left to converge.

### sudo on Linux

pacman, AUR installs and `chsh` need root, and an Ansible task never has a
terminal to prompt on. On Linux, `tenon apply` (and `bootstrap.sh`)
asks for the sudo password up front, **validates it once** with
`sudo -S -k true`, and exports it as `TENON_SUDO_PASSWORD` — never `-e`, which
would show it in the process list. Tasks run `sudo -A` with `scripts/askpass` as
`SUDO_ASKPASS`; the script holds no secret, it echoes the variable the task
inherited. The password is never put in a fact (`-v` prints facts).

Validating in the runner matters: a wrong password replayed by askpass is tried
`passwd_tries` times per task, and PAM's faillock then locks the account.
Passwordless sudo (`sudo -n true` succeeds) skips all of this. With neither,
the steps that need root are skipped and reported at the end of the play, like
casks that need a password on macOS.

`--password-stdin` (on `apply` here, `upgrade` on macOS) takes the same password
as one stdin line for callers with no terminal; it is validated once the same
way, and a wrong one exits 65 before anything runs.

## The question model

A capability answers "do I want this tool?" — independently, yes or no. Some
decisions are not that shape: which editor is *the* editor, where repositories
live, which address commits carry. Those have exactly one answer. Without a
representation for them they end up hardcoded in engine code, which is what this
mechanism exists to prevent.

A layer declares questions in `questions.yml`; they merge as a registry by `id`, like capabilities ("Merge rules"). The **answer** is machine-local
and lives under `answers:` in `~/.config/tenon/machine.yml`.

A default may contain `{{ github_name }}` and `{{ github_noreply_email }}`; setup
fills them from `gh api user` (name falls back to the login; empty when `gh` is
missing, logged out or times out), and `--answers` records the filled default of
every question the file leaves out.

| Field | Meaning |
|---|---|
| `id` | Stable token; keys the stored answer. Never rename. |
| `type` | `select` \| `bool` \| `text` \| `path` |
| `default` | Used when unanswered — a fresh machine, or a question added after this machine's declaration was written |
| `set_var` | Optional: assign the raw answer to this variable |
| `validate` | Optional (`text`/`path`): regex the answer must match |
| `options[].set` | Optional: literal vars applied when that option is chosen |
| `options[].implies` | Optional: capability ids added to the selection |
| `options_from` | Optional (`select`): a registry var (`editors`) whose enabled entries become options, ahead of the question's own `options` |

`implies` is the generic dependency edge: choosing an editor selects the
capability that installs it.

`options_from: editors` makes each enabled `editors` entry (`id`, `label`,
`git_editor`, `editor_command`, optional `capability`) an option: value `id`,
desc `label`, implying `capability`. A higher layer adds an editor with an
`editors` entry and disables one with `enabled: false`, without redefining the
question. The question's own options (such as `none`) follow the derived ones;
answers are validated against the derived list. A `select` whose `default` is not
among its options (a layer disabled the entry) is an error in `tenon-layers lint`
and `engine-layers`; the layer that removes it must declare the question again
with its own default.

`validate` is a Python regex everywhere: `tenon setup` and `tenon answer` check
it with `re.match` and apply checks it again with Ansible's `is match` (so a
hand-edited machine.yml or an `--answers` file is held to it too); no bash
evaluates it, so a pattern needs no common subset and may use `\s`, `\d` or `\w`.
It is `re.match`, anchored at the start only, with no POSIX classes such as
`[[:space:]]`: the same rule at the prompt and on apply.
A value containing `{{ … }}` is not checked at the prompt, because the engine
renders it later and the pattern would reject the braces.

Resolution order, all in `pre_tasks`:

1. answers = declared defaults, overridden by stored answers
2. an answer to a question no layer declares any more is **dropped**, not
   carried into play scope as a phantom var
3. every `select` answer is validated against its options, and every answer to
   a question declaring `validate` is checked against that pattern; a stale or
   malformed one fails loudly rather than silently falling back
4. `set_var` / `set` payloads become play-scope facts
5. `implies` folds into `selected_capabilities`

This runs **after** the layer var merge, so an answer outranks a layer var: the
machine is more specific than the layer that proposed the question.

### The machine tier

A few keys are neither layer content nor engine constants: they are decisions
the *machine* makes. `repositories_base_dir` is the clearest — `~/Projects` was
a play var, reserved, and duplicated as a literal in the shell CLI, so there was
no way to answer it at all.

`MACHINE_TIER_KEYS` (`tenon_machine.py`) is the enumeration of keys a **question** may
set although a layer's `vars.yml` may not:

| Key | Decision |
|---|---|
| `repositories_base_dir` | where repositories are cloned |
| `drift_correction_enabled` | whether the engine's own drift/upgrade agents exist at all |
| `drift_correction_schedule_hour` | when the drift check runs |
| `drift_correction_upgrade_schedule_hour` | when the unattended upgrade runs |
| `git_user_name`, `git_user_email` | commit identity |

These are *where things go*, *when the agent runs*, and *who the commits are
from* — not *what code runs*.

Commit identity is the case that shows why the tier is a tier and not simply an
unreserving. A GitHub noreply address is a property of the **account**, not of
the machine, so a private layer should be able to carry it — retyping it at
every rebuild is how a real address ends up in a public commit, and that cannot
be retracted. But it must stay *proposed*: a layer supplies the `default:`, the
prompt shows it, and the machine's answer wins. Unreserving the keys outright
would invert that, because a layer's `vars.yml` is merged by `set_fact` and
would silently beat the machine's own declaration.
Everything that decides *what code runs* stays unreachable from every
direction: `tenon_repo_url`, `tenon_repo_branch`, the upgrade
auto-approval switches and the `ansible_*` controls are not in the tier and must
not be added to it. Widening the tier is a security decision, which is why it is
an enumeration rather than a prefix.

Both halves are asserted: `tests/contract.yml` proves a question *can* set a
tier key, and `tests/fixtures/negative/machine-tier/` proves a layer's `vars.yml`
naming the same key is still rejected. A door, not a hole.

### Questions are an escalation path, and are guarded as one

A `set:` payload lands in play scope exactly as a layer var does. Questions are
**layer** content — only the answer is machine-local. So without a guard, a
layer that cannot write `tenon_repo_url` in its `vars.yml` could declare a
question whose only option sets it, and redirect the unattended morning
`ansible-pull` at its own playbook.

`check_layer_questions` (`tenon_machine.py`) therefore applies the **same**
reserved-key and reserved-prefix guard to every `set:` payload that `layer_vars`
applies to `vars.yml`. A question cannot reach further than the layer's own vars
can. `tests/fixtures/negative/question/` asserts this rejects, for the right
reason.

## Presets

A fresh machine faces ~50 capability prompts plus every question. Presets make
that survivable: `tenon setup` offers the layers' `presets.yml` entries, and
declining "review every individual answer?" accepts the bundle wholesale.

A preset is a **pure prefill**. It supplies the defaults the prompts start from
and is never recorded in machine.yml, so a machine set up from a preset is
indistinguishable from one answered by hand. That means presets can be edited
later without silently reconfiguring machines that once used them — the reason
not to store a live binding.

Precedence for a question's starting value: declared default, then this
machine's prior answer, then the preset. The preset wins because choosing one on
a re-run is a deliberate "start from that instead".

Presets are read by one place, the merge module (`scripts/tenon_machine.py`), and
only by `tenon setup` and `tenon presets --json`; they are never persisted, and
no engine role reads them.

**How the merge reaches Ansible.** `scripts/tenon_machine.py` merges ("Merge rules")
and its callers read that one result. `merged` prints the menus (`capabilities`,
`questions`, `presets`, each item carrying its winning `layer`, and `presets_dropped`)
that `tenon setup|questions|presets|answer` read; `registry` prints the
`tenon capabilities --json` shape; `engine-registry` writes the winning capabilities as
written (Jinja untouched), the ids the platform cannot offer and the winning source of
each file and snippet to a temporary vars file, which the core role loads with
`include_vars` (trusted, so a `{{ home_dir }}` in a config `dest` still renders; `-e`
would outrank the `selected_capabilities` fold, and command output is untrusted).
`engine-layers` writes the layers in merge order (`tenon_active_layers`), the merged vars
(`tenon_merged_vars`) and the question registry (`tenon_question_registry`) the same way,
and prints each scalar a higher layer overrides. Jinja strings pass through untouched.
Ansible renders `adopt_if_present`, package strings and config paths itself; what stays
in Ansible is what needs its templating: exposing the merged vars as play scope, answers
and their `set`/`set_var` payloads, and deploying the resolved file or template. The
module runs with the runtime's Python, which has PyYAML because ansible-core depends on
it. Bootstrap runs the script from its engine clone and the CLI from `~/.local/bin`,
where it is deployed next to the other helpers with the `cli` tag.

It filters for display only: capabilities the platform cannot offer are dropped,
options implying one are hidden; a default on one is an error in `tenon questions`,
setup, `engine-layers` and lint, and so is a stored answer in `engine-layers` and
`lint --machine`; each message names the question and platform. Presets lose such capabilities. Which capabilities those are comes
from the registry ("Capability platforms"). Capabilities are ordered so one follows the capability it
`requires`, because the prompt gate is a single forward pass; a requirement no
layer declares leaves the entry in place. Each capability carries `present`: its
`adopt_if_present` with `{{ home_dir }}` and `{{ homebrew_prefix }}` expanded,
probed for existence.

`tests/contract.yml` runs the engine over `tests/fixtures/layers_cache` (the winner of an
overlapping id, templated paths and packages, the vars merge) and `tests/setup.py` the menus
over `tests/fixtures/merge` (order, winners, presence, malformed input).

The module reads YAML with PyYAML, as Ansible does, so it follows YAML 1.1: an
unquoted `yes`/`no`/`on`/`off` is a bool and `1.50` is `1.5`. A `requires` cycle is
an error: `tenon_machine.py merged` fails on one among the offerable
capabilities, and lint on any.

**Lint.** `tenon_machine.py lint` (run by `tenon-layers lint`, the only bash
left besides the git sync) checks every id reference and shape rule a layer can get
silently wrong, on the same registry: ids resolve across all layers, a capability
(or a preset naming one) offerable nowhere is an error, and unquoted question
values that YAML 1.1 reads as a bool or number are a note. `--layer DIR` judges one
layer alone (unresolved ids are then notes). `--cache DIR --machine FILE` judges the
layers machine.yml lists in merge order and also checks its `selected_capabilities`; a
layer in the cache but not in machine.yml is not read. Without `--machine`, `--cache`
reads the layers by name, which fixes which declaration wins but is not a priority
order, so it says so once and checks no overrides. The override, lock and
same-priority findings are those of "Merge rules"; apply does not refuse on them.

`tenon setup --answers <file>` (which `bootstrap.sh --answers <file>` passes
through) skips every prompt and takes the whole preference set from a file with
the same shape `emit_machine` writes — so a previous machine's
`~/.config/tenon/machine.yml` works directly, and "rebuild this machine" is one
command — the file names its own layers, so nothing has to guess which layers a
machine wants. Nothing in it is required: answers to questions no layer declares
are dropped (reported as `dropped`), unanswered questions keep their layer
default at apply, and an empty file selects nothing.

## The engine's own runtime

Pinned in `runtime.yml`, which is read by **both** `bootstrap.sh` and the
playbook:

```yaml
python:       "3.14"
ansible_core: "2.21.5"
mitogen:      "0.3.54"
```

A standalone file rather than play vars, because bootstrap has to install this
before anything can read `local.yml`; it reads it from its engine clone. One source of truth read by both, so
unlike `PULL_DIR` there is no second spelling to drift and no gate is needed.

**Why pinned.** `brew upgrade` runs unattended at 09:00. Left to Homebrew,
ansible-core could cross a *major* on every machine in the fleet overnight, and
the first anyone would know is a failed run. Bumping `runtime.yml` is what moves
the fleet, through the normal sync.

**Why not a venv on Homebrew's Python.** A venv records the interpreter it was
built from — `/opt/homebrew/Cellar/python@3.14/3.14.7/bin` — so when Homebrew
moves Python the venv is dead. That relocates the breakage rather than removing
it. `uv` installs a standalone interpreter under `~/.local/share/uv/python`,
keyed on the *minor* so it survives patch upgrades. Verified: the runtime runs
with `/opt/homebrew` off `PATH` entirely and links no Homebrew dylibs.

**Why Python 3.14, not 3.15.** Mitogen supports 3.15 for its own library but not
for Ansible, and 3.14 is what Homebrew ships.

**Why `ansible-core`, not `ansible`.** The formula is the 530M community bundle
of ~800 collections. This playbook uses exactly two — `ansible.builtin` and
`community.general` — and the second is already installed separately and pinned
by `requirements.yml`. ansible-core is ~34M.

It lives in `~/.local/share/tenon/runtime/` and **nothing puts it on
`PATH`**. This is the engine's private interpreter, not an `ansible` for the
user; develop against the repo with a project venv, as with any Python project.

### Mitogen

Replaces Ansible's fork-and-exec per task with a persistent interpreter.
Measured on this playbook: **48.6s → 15.4s**, identical results, and the
run-state callback produces byte-identical artifacts under it.

The cost being removed is per *module invocation*, not per task — measured at
~0.008s for an in-process task (`debug`, `set_fact`) against ~0.47s for a forked
one (`copy`, `template`). That is also why batching deploys into a `loop` does
nothing: a loop still invokes the module per item. Measured, 24 separate tasks
vs one loop: 11.20s vs 10.97s.

Pinned alongside ansible-core, and that pairing is what makes it usable at all:
Mitogen monkey-patches Ansible internals, so a core it has not seen can break
it. Its known risks land where this playbook is not — the open macOS bug is
about HTTP lookups (none here; only `env`, `first_found`, `file`), and most
recent fixes are in `become`/sudo (no `become:` anywhere).

**`TENON_NO_MITOGEN=1` disables it**, and that switch matters more than it looks:
the runner is also how a machine *pulls a fix*, so a Mitogen that broke
`ansible-playbook` would leave the machine unable to heal itself. The runner
additionally refuses to enable it unless the strategy plugin is present.
`check.sh` runs under Mitogen by default, because a suite testing a different
execution model than production is testing something else.

## Runtime flow

1. `bootstrap.sh` installs prerequisites (Homebrew, yq, git, gh, uv) and
   authenticates GitHub over SSH, uploading a key.
2. It clones the engine over SSH, at `BOOTSTRAP_BRANCH` (a branch or tag), into
   `~/.ansible/pull/tenon`. Every engine file bootstrap needs comes from that one
   clone: `runtime.yml`, `requirements.yml`, `scripts/tenon_machine.py`,
   `scripts/tenon-layers`, `scripts/tenon-machine`. Nothing else is downloaded
   except Homebrew's installer, so a private fork bootstraps and a network that
   blocks `raw.githubusercontent.com` does not matter. A re-bootstrap takes
   `run.lock` before this step (see "Run lock") and holds it until the command is
   rendered.
3. The pinned runtime and the Galaxy collections are installed from the clone.
4. The user defines the layers (`tenon_machine.py setup --stage layers`, run by
   bootstrap before the CLI exists) in `~/.config/tenon/machine.yml`.
5. Layers are cloned to `~/.local/share/tenon/layers/<name>/`.
6. `bootstrap.sh` renders the `tenon` command (`ansible-pull --tags cli`: the
   command and its helpers only). That play reads `machine.yml` and each layer's
   `layer.yml`, so the layers must be recorded and cloned first; it needs no
   answers, since a question without one takes its default. `ansible-pull` keeps
   the clone bootstrap made: its git module updates a checkout it did not create
   (branch, detached tag, changed origin) and refuses only a modified tree.
7. `tenon setup` merges the layers' `capabilities.yml`, `questions.yml` and
   `presets.yml`, prompts, and writes the answers and selections to the same
   `machine.yml`.
8. `bootstrap.sh` runs the first apply through `tenon apply`, so that run has the
   lock, progress, history and state files like every later one. `tenon apply`
   owns the `ansible-pull` argument set from then on.
9. Thereafter the scheduled agents refresh the orchestrator and the layer cache
   before every check, so drift covers layer content too.

A tag pin persists: bootstrap passes `-e tenon_repo_branch=<tag>` to the render
play, the rendered command bakes it into every `ansible-pull -C`, and a re-bootstrap
resets the clone to the same tag. Moving a fleet to another tag is a new
`BOOTSTRAP_BRANCH`. A fork keeps the repo name `tenon`: bootstrap clones
`git@github.com:$BOOTSTRAP_OWNER/tenon.git`. The owner and tag are stamped through
`BOOTSTRAP_OWNER`/`BOOTSTRAP_BRANCH` (the app build stamps them into its bundled copy).

### Bootstrap events

`bootstrap.sh --events FILE` never prompts and appends one JSON object per line to FILE, which the UI tails; it is macOS-only (Tenon.app is the only reader) and exits 64 on Linux. FILE is created or truncated with mode 0600 when the run starts, and its directory must exist: a missing directory, no file argument or Linux is exit 64 with a message on stderr, since there is no events file yet. Human output stays on stdout and stderr exactly as in a terminal run (there is nothing to separate it from, since the events have their own file), so nothing a child prints can reach the events. It installs the prerequisites and the `tenon` command only: it needs no `machine.yml` and no layers, and `--answers` is refused with exit 64 (the answers belong to `tenon setup --answers`). After `done` the UI drives the CLI: `tenon layers add`, then `tenon setup --json`, then `tenon apply`. Every object has `"schema": 1` and a `type`:

| `type` | Fields |
|---|---|
| `step` | `id`, `status` (`start`, `ok`, `skip`, `fail`), `message` |
| `needs-user` | `kind` (`gh-device-code`), `code`, `url` |
| `error` | `message`, `exit` (number) |
| `done` | none |

Step ids, in order: `sudo`, `clt` (macOS), `homebrew` (macOS), `prereqs`, `github`, `engine`, `runtime`, `collections`, `cli` (a terminal run continues with `layers`, `clone` before it and `setup`, `apply` after it; events mode ends at `cli`). A step is `ok` when the next starts or the run ends; `clt` is emitted only as `skip` when the tools are missing, otherwise `start` then `ok`. `engine` is the engine clone, preceded on a re-bootstrap by the run lock; `clone` is the layers. A failure emits the step's `fail`, then `error` with the exit code (64 missing input, 65 wrong sudo password, 75 another run holds the lock, 130 SIGINT or SIGTERM), and the process exits with it; success ends with `done`. The `error` message is the last fatal message of the failing step. Strings are JSON-escaped by a bash encoder, since `jq` does not exist before the runtime; invalid UTF-8 is dropped with `iconv -c`.

Events are appended with one `printf` per line, so **the reader contract** is: keep an unterminated tail and parse only `\n`-terminated lines (a long line may land in several writes); the end of a run is the `done` or `error` event, or the process exiting; and the file is private (0600). The file must be a regular file you own and not a symlink, else exit 64 on stderr. **Cancel** is SIGTERM to the process group: the reader starts bootstrap as a session leader, the children die with the group, bootstrap's trap sets a cancel flag and exits 130 with exactly one `error` event (a child that dies of SIGTERM by itself, with no cancel, keeps its own status, 143), stops the background gh login and removes its temporary files. A terminal Ctrl-C already reaches the whole foreground group, so that path is unchanged. Standard input is `/dev/null`, so nothing waits for a terminal; without `SUDO_ASKPASS`, bootstrap's own `sudo` is `sudo -n` and fails fast. **The admin password** (`TENON_SUDO_PASSWORD`) is moved out of the environment into an unexported shell variable as `main` starts, and handed, by a per-command assignment, only to the commands that need it: the `sudo -A` check, Homebrew's installer (which calls `sudo -A` itself) and pacman on Linux, plus `tenon apply` on the terminal path. Everything else (curl, git, gh, uv, brew, ansible-pull for the command render, which only reads sudo facts and never becomes root) starts without it, so installers fetched from the network and their children never inherit it.

With `SUDO_ASKPASS` set (the UI passes `scripts/askpass` and `TENON_SUDO_PASSWORD`), the password is checked once with `sudo -A` and Homebrew's installer, which sets `NONINTERACTIVE=1` (that alone forces `sudo -n`, but `install.sh` prefers `sudo -A` when `SUDO_ASKPASS` is set), uses `sudo -A` and installs the Command Line Tools itself. `gh auth login --web` runs without a terminal, does not wait for Enter and asks nothing; it prints a one-time code (`One-time code (XXXX-XXXX) copied to clipboard`, or `First copy your one-time code: XXXX-XXXX` in older gh) and `Open this URL to continue in your web browser: URL`. Complete lines only are parsed into the `needs-user` event, and bootstrap waits for gh to finish, at most 15 minutes (`TENON_GH_TIMEOUT` seconds), then kills it and fails the step. Without a terminal gh uploads no SSH key, so bootstrap generates an ed25519 key without a passphrase if none exists and uploads it with `gh ssh-key add`. Bootstrap never opens the browser: the UI does.

### Bootstrap internals

- **SSH stays the clone protocol.** When `gh` is logged in, bootstrap runs
  `gh auth setup-git --hostname github.com` (a failure only warns) so that pasted
  HTTPS URLs authenticate; tenon itself never clones over HTTPS.
- **One clone, one commit.** Bootstrap reads nothing from a URL but Homebrew's
  installer. After the GitHub step it clones the engine into the pull directory and
  runs the module, the layer helper, `runtime.yml` and `requirements.yml` from
  there, so every file bootstrap uses is from the commit `ansible-pull` will keep
  current, and a private fork works. It never uses the directory `bootstrap.sh`
  itself sits in: running `./bootstrap.sh` from a development checkout still
  works, but an uncommitted edit to another file is not used. To try a change,
  push it to a branch and run with `BOOTSTRAP_BRANCH`. Under `curl | bash` there
  is no script file to trust, which this makes irrelevant.
- **A re-bootstrap takes `run.lock`** before it touches the pull directory, the
  runtime, the layer cache or the rendered command, with the protocol of `tenon.j2`
  (the same snippet through the runtime Python on fd 9; `check.sh` asserts the two
  copies and the path agree), and releases it before `tenon setup`, which takes it
  itself. Another run holding it is exit 75. A first install has no runtime and no
  scheduled run, so nothing can be running and the lock is skipped. Every git call
  uses `ControlPath=none`, so no ssh master outlives bootstrap holding the lock.
- **Bootstrap owns no prompt but its own yes/no questions.** The layer prompts
  and everything after run in `scripts/tenon_machine.py` from the clone with the
  pinned runtime's Python; `--answers FILE` is passed through to both.
  `bootstrap.sh` stays one curl-able file, and it needs no `yq` for any of this.
- **The GitHub readiness probe is an SSH operation**, not `gh auth status`,
  which passes on a token-only login and then fails on clone with
  `Permission denied (publickey)`.

### Probes under `--check`

`command` and `shell` tasks are skipped under `--check`, so a register read by a
later condition is undefined and the check reports a converged machine. Read-only
probes therefore carry `check_mode: false`, and a `debug` task with
`changed_when: true` states the drift the skipped install would have fixed.
Probes that need a mutating step first (`brew outdated`) are the exception; see
`docs/findings.md`.

## Run state

Everything this system does is otherwise invisible unless you read Ansible's
console output. `callback_plugins/tenon_state.py` writes a
machine-readable summary of each run to `~/.local/state/tenon/last-run.json`
(mode `0600`), which `tenon status` renders and a UI could consume
directly.

It is an **aggregate** callback, so it runs alongside the normal stdout callback
and the human-readable log is unchanged. It is inert unless `TENON_STATE_FILE` is
exported, which the runner does for `apply`, `check` and both scheduled modes.

A callback rather than parsing `ansible-pull` output: it emits two plays with
interleaved `[WARNING]` lines, so a JSON stdout callback yields concatenated
JSON documents. When `ansible-pull` reaches the stats hook twice, the state and
manifest writes are last-write-wins (history replaces by `run_id`).

```json
{ "schema_version": 1, "mode": "check", "partial": false, "finished": "…",
  "duration_seconds": 57.8, "result": "ok",
  "totals": { "ok": 156, "changed": 2, "failed": 0, … },
  "changed": [ { "task": "…", "action": "…", "role": "…", "dest": "…" } ],
  "failed": [], "truncated": false }
```

`partial` marks a run narrowed by `--tags`/`--limit`, which describes only what
it looked at. Without it, `apply --tags repositories` would record "no drift"
and read as a verdict on the whole machine. `upgrade` is always partial.

### The state-file schemas, and when they become contracts

| Artifact | Version | Versioned |
|---|---|---|
| `last-run.json` | `STATE_SCHEMA_VERSION` | per file |
| `managed-paths.json` | `MANIFEST_SCHEMA_VERSION` | per file |
| `history.jsonl` | `HISTORY_SCHEMA_VERSION` | **per line** |
| `progress.jsonl` | `PROGRESS_SCHEMA_VERSION` | **per line** |

History and progress are versioned per line because a JSONL file has no header, and lines
written months apart genuinely can differ in shape — old ones are never
rewritten. A reader meeting a mixed file handles each line on its own terms,
which one file-level version could not express.

One number per file rather than one overall, because they answer different questions and will
change for different reasons: a field added to the inventory should not force
every reader of the run summary to re-check its version.

**They are contracts.** tenon-ui, in another repo, reads them and the `--json` outputs of the CLI. Each carries its own
version number (above): bump it on a breaking change and update the contract
tests in `check.sh` ("Run state contract", "Manifest contract"), exactly as
layers do. Readers tolerate added fields.

Every `--json` output of the CLI carries a top-level integer `schema` and never
`schema_version`; the state files carry `schema_version` and never `schema`
(per file, per line for JSONL). An output that wraps a state file (`manifest`)
renames the key; `status --json` embeds `last_run` and `progress --json` its
head and last lines as written, each with its own `schema_version`. A CLI
output's `schema` starts at 1 and is bumped on a breaking change; tenon-ui reads
`schema` from CLI outputs and the files directly for state. `tenon
version --json` reports the engine commit, the runtime against `runtime.yml`
(`runtime.behind`), the layer `schema_version` and the four state-file versions,
read from the pulled checkout, so a reader need not copy those numbers.

Two properties are load-bearing:

- **Metadata only.** Ansible's diffs carry full before/after file *contents* —
  your gitconfig identity, and whatever else a managed file holds. The plugin
  records a task name, its action and the destination path, and nothing else.
  `check.sh` plants a canary string in `tests/state.yml` and fails if it ever
  reaches the state file, so this cannot regress quietly.
- **A callback, not a parser.** `ansible-pull` runs its own checkout play before
  the real one and prints `[WARNING]` lines *between* the two, so every
  text-based approach — including the `changed=N` scrape this replaced — has to
  guess which recap belongs to which play. A callback runs inside the play and
  simply knows. The last play to finish wins, which is the real one.

Staleness is tracked separately in `last-success`, a plain ISO timestamp written
only by a scheduled run that reached the repo and finished cleanly. It is not a
field in the JSON because it has to survive a run that failed.
`last-success-upgrade` is the same stamp for the scheduled upgrade alone: the
check runs daily and succeeds, so the shared stamp cannot show an upgrade that
keeps skipping. `status` reports "BEHIND" once it is 3 days old. The scheduled
probe retries three times and logs the git error rather than discarding it.

### Run state module

`status`, `progress`, `history`, `version` and `log` are `scripts/tenon_runstate.py`,
a module of their own. Run state is a concern separate from `machine.yml` and the
layer merge (`tenon_machine.py`): the callback and the runner write the files, and
this only reads them. Each command renders its text and its `--json` from the same
typed values, so the two cannot disagree, and JSON comes from `json.dumps` rather
than `printf` and `yq`. The run path (lock, tee, `PIPESTATUS`, sudo, the launchd
entry) stays bash: it is process plumbing, and the module writes no state file.

The runner passes every path as a flag, so the module names no file. It uses only
the standard library and runs on the pinned runtime's Python, like `tenon_machine.py`:
`python3` is not guaranteed on every platform, and a second interpreter would double
the compatibility surface. Without the runtime the runner prints one error naming the
fix (`tenon apply` needs the runtime too, so the fix is `bootstrap.sh`). It reads the schema
constants from the callback plugin as text (the plugin imports ansible), and the
stalled and upgrade-behind thresholds are constants in it.
`tests/runstate.py` covers the rules that need a clock or a held lock; `runner.sh`
and the golden outputs cover the commands.

## The manifest: what this system owns

The same callback writes `managed-paths.json` — every filesystem path the run
managed, whether or not it changed. `tenon manifest` renders it.

```json
{ "schema_version": 1, "generated": "…", "mode": "check",
  "partial": false, "complete": true,
  "files":       [ { "path": "…", "action": "template", "role": "shell", "task": "…" } ],
  "directories": [ … ],
  "backups":     [ … ] }
```

**Drift is an event; an inventory is a state.** `last-run.json` lists what
changed, so on a converged machine it is empty — correct for drift, useless for
knowing what the tool owns. The manifest lists a file that is already correct,
which is why the two are separate artifacts with separate schema versions rather
than more fields on one.

Why derived from the callback rather than declared per role: a declared path and
a written path are the same fact in two places, and this repo has twice paid for
that — `mode` declared on capability configs, and `tenon_state_dir`
declared `0700` by one role and `0755` by another, drifting daily for a week. A
list maintained by hand drifts silently, and here the silent side holds the
delete button.

Three omissions are deliberate, and `check.sh` asserts each one:

- **A `state: absent` path is not managed.** Recording it would have a
  collection step re-delete what it just deleted, forever.
- **A skipped task contributes nothing.** A task skipped because its capability
  was deselected no longer manages its path, and that path dropping out of the
  manifest is precisely the signal collection needs.
- **`command`/`shell` side effects are invisible.** nvm, tfenv, editor
  extensions and `logins` remedies write through them and the path is not
  knowable from a callback. They are also not files anything would collect —
  they need `brew uninstall` or `--uninstall-extension`, a different verb.

A path is resolved from three sources in order, because no single one covers
both a converged run and a first one:

| Source | Available when |
|---|---|
| the module's result `dest` | the file exists |
| the diff's `before_header` | it exists and is changing |
| the rendered loop item | always, including creating a file under `--check` |

The third matters more than it looks. Under `--check` a file that does not exist
yet produces neither a result path nor a diff header, so for a LOOP the rendered
item is the only thing left that names it — and without it the first manifest a
new machine wrote was missing every loop-created file, eight shell snippets
among them. Found by running the whole playbook in check mode against a scratch
`$HOME`, which is now a gate.

One residual gap, on purpose: a loop under `--check` whose item is not itself
the path — the LaunchAgent plists keyed on `agent.label`, the git identity file
keyed on a hash — still cannot be resolved before the file exists. The first
real `apply` records them, because then the module returns the path. Reaching
further would mean re-rendering templates inside the callback with a variable
context it does not have.

`backups` is its own class: `backup: true` leaves `<dest>.<pid>.<date>@<time>~`
beside a file and **nothing has ever removed them**. Ansible names the file it
generated in its result, so these are captured rather than guessed at with a
glob.

### Only a complete run writes it

A run that was partial or failed **does not write the manifest at all**. It saw
a fraction of the machine — `--tags git` sees three files of twenty-seven — and
replacing a full inventory with a fraction gives a wrong answer to "what does
this own" until the next full run. The previous complete manifest is the better
answer, so it survives untouched.

That is stricter than marking the file incomplete and letting readers check,
which is what this did first. The stricter rule is what makes orphan detection
possible at all: the diff below needs a trustworthy *previous*, and a partial
run would have destroyed it.

`complete` stays in the payload even though it is now always true. A consumer
should be able to check the property rather than having to know the rule that
guarantees it.

The interlocks already existed — `partial` was added so nobody could read "no
drift in the one role I ran" as "machine converged", which is the same
precondition.

## Orphans: paths that stopped being managed

Each complete run diffs the previous manifest against its own and records what
fell out, in `orphans` (files) and `package_orphans` (brew and cask).
`tenon orphans` lists them with a `safe` verdict and `status` counts them.

**Removal only on request, and reversible.** Nothing is removed during `apply`,
`check` or a scheduled run: `tenon orphans remove ID...` acts only on ids the user
names. Files are moved to `~/.local/share/tenon/backups/trash/` keeping their
path (restore = move back); packages go through `brew uninstall`, which refuses
when something depends on them. A file is `safe` only when it still hashes to the
SHA-256 recorded right after tenon wrote it (checked at list and at remove time);
anything else needs `--force`. Packages are never `safe`, since tenon cannot know
they were not installed before it, and directories are never removed. The desired
package set is reported by the packages role as a task result and, like the file
list, recorded only by complete non-check runs; whether an orphaned package is
still installed is asked of `brew list` when listing, not on every run. A package
declared only by an unselected, un-adopted capability and installed is an orphan
too (found from the layer registry at list time, and recorded by complete runs as
`unselected_packages` so `status` counts it without `brew list`); forgotten
package ids persist in `forgotten`.

Three properties, each gated:

- **An orphan is carried forward, not recomputed.** A naive
  previous-minus-current diff reports a path exactly once — on the next run the
  previous manifest no longer lists it either, so it silently disappears while
  the file is still sitting there. An orphan stays on the list until it stops
  existing or comes back under management.
- **It must still exist on disk** (`lexists`, so a broken symlink counts). A
  report that only grows is one nobody reads.
- **Directories are not tracked.** A directory falling out almost always means
  its contents did too, and the blast radius is categorically larger —
  `~/Library/Logs` and `~/.local/bin` are both managed directories and neither
  is this system's to delete.

Attribution (`role`, `task`, `action`) is kept from when the path *was* managed,
plus a `since` timestamp preserved across runs. "Which role used to own this,
and how long has it been unmanaged" is what someone asks when deciding whether
to delete it.

Scheduled agents are the one thing that reaps itself rather than waiting for
this, because **an agent is not just a file**: removing the plist without
`launchctl bootout` leaves the job running until the next reboot, so removal has
an ordering requirement no path-based collector can honour.

## Run history

`history.jsonl` — one JSON line per run, oldest trimmed past 500. Each line
records the path to that run's own log, which is what lets a list of recent runs
be navigable rather than decorative.

One short record per run, so 500 runs is a few hundred KB and covers most of a year.
It is what makes "when did this machine last actually change anything"
answerable, and it survives the logs themselves being pruned.

JSON Lines, not a JSON array: appending to an array means rewriting the whole
file, and a run that dies mid-write leaves invalid JSON. A truncated last line
costs one record.

The row's `merge` field is the run's merge provenance, written by the same callback
from the `tenon_merge_summary` fact `engine-layers` produces; the field is additive,
so `schema_version` stays 1 and readers ignore keys they do not know.
One line per **invocation**, not per play. `ansible-pull` can reach the
callback's final hook more than once, and since this file is appended rather
than overwritten, each line is keyed on `TENON_RUN_ID` and a repeat of the same id
replaces the previous line instead of adding one.

## Run logs

One file per run, in `~/Library/Logs/tenon/`, named
`<YYYYmmdd-HHMMSS>-<mode>.log`.

Every run is kept, scheduled or interactive, so "open the log for that run" always
has an answer.

Foreground runs are not `exec`'d, so the runner can tee the output and act
afterwards. A run with a TTY streams to it *and* is kept; one without (launched
from the menu bar) writes only to its log.

**Retention keeps failures.** Successful runs are pruned past
`drift_correction_log_retention_days`; failed runs never are. Which runs failed
is read from `history.jsonl` rather than encoded in filenames, so there is one
source of truth and no rename to get wrong. Pruning happens only after a run
that itself succeeded — a machine that is failing should not be quietly tidying
away the evidence.

## Live progress

`progress.jsonl` — a header, one flushed line per task, and an end marker.
Rewritten from scratch by every run. `tenon progress` renders it, and
so does the menu bar.

Flushed per line, or a reader sees nothing until the run ends — the one moment
it does not need it. **Truncated rather than appended**, so a reader can never
see two runs interleaved.

The denominator is the interesting part. Ansible does not know its own task
count up front — tasks are generated as roles and includes resolve — so
`history.jsonl` records the count per run and the next run of the **same mode**
reads it: the largest count among the last 5 completed (`ok`, non-partial) runs
of that mode, `null` when there are none. Mode matters: `check` and `upgrade`
differ by more than a hundred tasks. It is counted by the callback rather than
derived from `totals`, because a looped task is one task and many results. An
included task file inside a loop (per layer, capability or config entry) starts
its tasks once per iteration, so the count grows with what is declared; it is
real task starts, not double counting.

Handlers are counted too: they run after the last ordinary task, so a bar sized
to the estimate would otherwise sit at 100% through them.

A `launching` marker is written by the runner **before** the layer sync, not by
the callback. Between invoking a run and its first task there are several
seconds of git, during which the file would otherwise still describe the
previous run — so a reader would show "not running" after being asked to run, or
show the last result as though it were this one. The `launching` and `start`
lines carry the run's `log` path; every line carries `schema_version`.

If the runner exits non-zero without the callback having written an `end` (git or
sync failed before the playbook), the runner appends a failed `end` itself, so the
failure is visible instead of reading as a running run.

**The lock decides "running", not the file.** `status --json`'s `current_run` is
non-null only while `run.lock` is held by a live pid; the progress file supplies
the details, and only if its run id starts with that pid (otherwise it is still
the previous run, and the fields are null). A held lock whose progress file has
not moved for `STALLED_AFTER_SECONDS` (`operations.md`) reports phase `stalled`: the process is alive, so it
is not reported as dead, but it is not advancing either. A progress file with no
`end` and no live lock is an interrupted run.

**Run lock.** `run.lock` is a file under the state dir, locked with `flock` (taken
through the runtime Python on fd 9, which bash opened, so the lock belongs to the
open file description and outlives the helper). The kernel releases it when the
last process holding that description dies, so a killed run frees it at once and
there is no age heuristic or stale-lock removal to race on. The holder's pid is
written into the file for the busy message and `current_run`. "Is it running" is a
non-blocking probe on a separate description; acquiring polls for about a second,
so a probe's instant hold is waited out. Children inherit fd 9 (ansible-pull,
mitogen workers, the module): they are the run. A child that outlives the run
would keep the lock, so tenon's `GIT_SSH_COMMAND` sets `ControlPath=none`: an ssh
`ControlPersist` master would otherwise inherit fd 9 and hold the lock after the
run. tenon starts no other long-lived children (no `brew services`; launchd-started
agents are not its children). Failing to take the lock for any reason but busy
(unopenable file, broken runtime Python) is a hard error with its message, exit 1,
never a skip. A pre-flock `run.lock/` directory is removed on first use when its
pid is dead or absent and it holds nothing else. A re-bootstrap takes the same
lock before touching the engine checkout (see "Bootstrap internals").

## Orchestrator primitives

`local.yml` delegates all layer handling to the `core` role. It is not a role in
the ordinary sense — it configures nothing. It is the engine: play initialisation
plus a library of primitives the real roles call via `tasks_from`.

| Primitive | Purpose |
|---|---|
| `tasks/main.yml` | Platform check, machine-declaration loading, layer var merge, capability registry + adoption probe, and the derived interface (packages, config deploys, reminders). |
| `tasks/deploy_layer_file.yml` | Resolve **and** deploy one layer file/template: creates the parent dir, copies or templates, no-ops when no layer provides the key. Leaves the destination's mode alone unless `tenon_deploy_executable` is set. The primitive behind every "a layer supplies this file" case — capability `config:` bundles, the prompt, editor settings, `~/.zshrc`. |
| `scripts/tenon-layers` | Sync layer repos into the cache. Validates layer names and `schema_version`, and force-syncs to `origin` (fetch + hard reset), so a diverged or hand-edited cache can never silently persist. Repo URLs are used as written — an explicit `https://` is not rewritten to SSH, since that is a deliberate choice where port 22 is blocked. |

### File vs template resolution

For a lookup key `<key>`, `scripts/tenon_machine.py` resolves one source and
`deploy_layer_file` deploys it (`tenon_file_sources`, written with the capability
registry). The highest-priority layer supplying the key wins; within that layer
`templates/<key>.j2` (rendered) beats `files/<key>` (copied verbatim).

A layer promotes a config file to a template by renaming it and moving it under
`templates/` — no capability, role, or engine change. This is
what lets one value reach several config files; verbatim `files/` cannot, and a
layer var cannot reference another layer var (see below), so duplication was
otherwise the only option. Templates render late, after the layer merge, so they
*can* read merged layer vars. A template in a lower layer does not beat a plain
file in a higher one.

A lookup key is always written **without** the `.j2` suffix — whether a layer
supplies the key as a template is the layer's business, not the caller's. This
is the only resolution rule; there is no per-caller override. `tenon explain
file:<key>` shows the sources.

Shell snippets (`files/shell/*.zsh[.j2]`) resolve the same way, keyed by filename
without `.j2`; a snippet deploys to `~/.zsh/<filename>`, so load order is the `NN`
prefix, then name. `tenon explain snippet:<filename>` shows the sources.

The remaining roles (`runtime`, `homebrew`, `git`, `shell`, `extensions`,
`capability_configs`, `macos`, `runtimes`, `docker`, `repositories`, `upgrade`,
`logins`, `drift_correction`, `scheduled_agents`) are ordinary consumers of that
interface. `runtime` is the engine's own pinned toolchain; `runtimes` is the
version managers. Before adding one,
apply the litmus test: if configuring a tool is just placing a file, it is
**data** — a capability `config:` entry — not a new role.

`scheduled_agents` is the one place that test needs a word of explanation. A
LaunchAgent *is* just a plist file, so by the rule above it should be data — and
its content is: agents are declared in the `scheduled_agents` list, and the
role names no tool. It exists as a role only because launchd needs
`bootout`/`bootstrap` to notice a rewritten or deleted plist, and
`capability_configs` has no handler to run them. The lifecycle is the role; the
schedule is data.

The engine's **own** two jobs (the daily drift check and the unattended
upgrade) are entries in that same list, `scheduled_agents_engine` — there is
one LaunchAgent implementation, not a private second copy inside
`drift_correction`. They are kept in a separate variable from `scheduled_agents`
so a layer cannot retask, reschedule, or delete them by redeclaring the list,
and they answer to their own kill switch (`drift_correction_enabled`) rather
than the layer-facing `scheduled_agents_enabled`. `drift_correction` itself now
only deploys the `tenon` command those jobs invoke.

## The engine names no tool

The engine hardcodes no tool, app, or editor. Every tool-specific decision is
layer data, reached through one of these interfaces:

| Decision | Layer interface |
|---|---|
| Which editor(s) to manage — binary, settings key, extension install command | `extension_managers`; a capability declares `extensions: {<manager>: ids}` |
| Whether a capability is offered at all | `requires: <capability-id>`, resolved against `adopt_if_present` (bootstrap-side; see the capability model above) |
| App-conditional macOS defaults (Rectangle, Raycast, …) | `macos_conditional_defaults[].app` |
| Which whole-file shell configs exist (`zshrc`, `p10k.zsh`, …) | `shell_config_files` |
| Which capability gates nvm / tfenv | `runtimes_*_capability` |
| Terraform version | layer var, empty by default |
| Which recurring jobs run, and when | `scheduled_agents`; the engine schedules them and knows nothing of what they do |

If you find yourself typing a tool's name into `roles/`, one of these interfaces
is the right place instead.

### Where this deliberately stops

The version managers keep bespoke task bodies. The obvious generalisation is a
data table carrying each manager's shell commands — rejected, because layer vars
would then be arbitrary shell executed as the user on every drift run, which is
precisely the remote-code-execution path the reserved-key guard exists to close.
Adding pyenv or mise is a small reviewable engine change; making it layer data
would trade a real security boundary for a cosmetic one.

The same reasoning is why `set:` payloads on questions are guarded: data that
becomes *variables* is checked against a reserved list; data that would become
*commands* is not accepted at all.

## Reserved keys

A layer's `vars.yml` may not define certain keys. The authoritative lists are
`RESERVED_KEYS` and `RESERVED_PREFIXES`
in [`scripts/tenon_machine.py`](../scripts/tenon_machine.py).
They are deliberately not re-listed here, because an enumeration in prose is a
copy that goes stale.

The split between them is an invariant, not a judgement call:

> **Reserved by prefix** — everything the engine owns: `tenon_`,
> `drift_correction_`, `ansible_`, and `_cs_` (the engine's short-lived internal
> facts, e.g. `_cs_deploy_src`).
>
> **Reserved by name** — only names that are *public interface* and therefore
> cannot be prefixed away: the machine-file keys (`layers`, `selected_capabilities`,
> `answers`), the machine tier (`git_user_name`, `git_user_email`), and the play
> vars layers legitimately template against (`home_dir`, `homebrew_prefix`,
> `repositories_base_dir`).

The consequence is what matters: **adding an engine variable never requires
editing the reserved list.** A new `tenon_*` or `drift_correction_*`
var is protected the moment it exists. Only the public-interface names are
enumerated, and that list should essentially never grow.

`ansible_` is a prefix for the same reason. It used to be five hand-picked names
(`ansible_connection`, `ansible_python_interpreter`, …), which left
`ansible_become_password` and `ansible_ssh_common_args` reachable by a layer —
an enumeration nobody had remembered to extend.
`tests/fixtures/negative/ansible-prefix/` asserts that hole is closed.

This is the security boundary. Layer vars land in play scope via `set_fact`,
which outranks both role defaults and play vars — so without it, a compromised
layer repo could redirect the unattended morning `ansible-pull` at its own
playbook. `tests/negative.yml` asserts these guards actually *reject*, rather
than silently degrading into no-ops.

The sync helper separately validates manifest entries before use: names must be
unique and path-safe, required fields present, priorities numeric, and
`layer.yml`'s `name` must match the manifest.

## A layer var cannot reference another layer var

Values in `vars.yml` may template against **play vars** (`home_dir`,
`repositories_base_dir`, `homebrew_prefix`, …) and other roles' `defaults/`, but
**not against keys defined in any layer's `vars.yml`**:

```yaml
# WON'T WORK
projects_root: "{{ home_dir }}/Work"
repositories:
  - folder: "{{ projects_root }}/analytics"   # 'projects_root' is undefined
```

The merge reads the whole incoming mapping in one expression, and reading a
container recursively templates every value inside it — during `pre_tasks`,
before any layer key has been published as a fact. This is why
`repositories_base_dir` is a play var in `local.yml` rather than layer content.
Use a play var, or repeat the literal.

## Logins: credentials a person has to obtain

Some things cannot be installed, only signed in to. `opencode auth login` and
`gcloud auth login` open a browser or prompt and have no token flag, so the
engine can detect them but not perform them unattended.

Declared by layers, alongside `scheduled_agents` and with the same
`requires_capability` gating:

```yaml
logins:
  - id: opencode-corp
    desc: "opencode → corporate tooling"
    requires_capability: opencode
    detect_file: "{{ home_dir }}/.local/share/opencode/auth.json"
    detect_key: "https://tooling.example.com"     # optional
    remedy: "opencode auth login https://tooling.example.com"
```

`detect_file` alone means *existence is the check*, which is all a single-purpose
store allows (gcloud keeps SQLite). `detect_key` additionally requires a
top-level key, because a store holding several providers proves nothing by
existing — a machine signed in to Copilot alone still has opencode's `auth.json`.

**This is what a reminder should have been.** `reminders:` prints on every run
whether or not the thing is done, so it is noise the day after you read it. A
login is *checked*: it reports as ordinary drift while the credential is missing
— by name, in `tenon status` — and goes quiet once it is not.

Two halves, split deliberately:

- **Detection always runs**, including under `--check` (`check_mode: false`),
  because a check that cannot see a missing credential is not a check. The probe
  is inline rather than a deployed script: a deployed one would have to exist
  before it could be used, so the first check on a machine would report
  everything missing, and deploying it during `--check` would mean a check that
  mutates.
- **The remedy runs only when `tenon_interactive`** is true. Both
  scheduled modes pass `false`, so a LaunchAgent with no TTY reports instead of
  hanging on a browser flow — the same split as casks in the upgrade role.

The probe prints nothing from the file. These are token stores, so the exit code
is the entire result and no credential reaches Ansible's memory, a `-v`
transcript, or the run-state file.

A login can only exist where the signed-in state is visible on disk. 1Password
stays an unconditional reminder because it is a GUI app with no readable marker
— an honest nag beats a check that cannot check.

## Where files live

Split by the XDG question — who owns it, and what does losing it cost:

| Path | Holds | Losing it |
|---|---|---|
| `~/.config/tenon/machine.yml` | the machine declaration | you re-answer every question |
| `~/.config/tenon/backup.yml` | which repo backs this machine up, under what name | you re-run `machine init` |
| `~/.local/share/tenon/runtime/` | the pinned python + ansible-core + mitogen | reinstalled from `runtime.yml`, but nothing runs until it is |
| `~/.local/share/tenon/layers/` | the layer cache | re-cloned on the next run |
| `~/.local/share/tenon/backups/` | clone of the backup repo | **possibly a commit** — see below |
| `~/.local/state/tenon/last-run.json` | what the last run did | nothing; the next run rewrites it |
| `~/.local/state/tenon/managed-paths.json` | every path this system owns | nothing — but collection loses its memory, so orphans survive. Fails safe |
| `~/.local/state/tenon/history.jsonl` | one line per run, ~500 runs | the run history, which no run can reconstruct |
| `~/.local/state/tenon/last-success` | when a scheduled run last succeeded | staleness reads as "never synced" until the next one |
| `~/.local/state/tenon/last-success-upgrade` | when the scheduled upgrade last succeeded | `status` shows no upgrade line until the next one |
| `~/.local/state/tenon/galaxy-core-version` | which ansible-core the collections were resolved against | a redundant re-resolve |
| `~/.local/state/tenon/progress.jsonl` | what the current run is doing | nothing; transient by design |
| `~/Library/Logs/tenon/` (macOS), `~/.local/state/tenon/logs/` (Linux) | one log per run | failed runs' output, which nothing else keeps |

Both `~/.config` entries are configuration because a HUMAN decided them and no
run can reconstruct them. `backup.yml` is config despite describing where state
goes, and is deliberately not a key in `machine.yml`: machine.yml is the thing
being backed up, so it cannot also be the record of where its backups live.

The backup clone is in `share` rather than `cache` for a concrete reason: a push
that fails leaves a **local commit** there (`machine push` warns and returns 0),
so deleting it can lose work. The layer cache has no such property and is
arguably cache by a strict reading — it stays in `share` because it is the
working set every apply reads, and `~/.cache` is somewhere cleaners feel
entitled to delete from underneath a running job.

`~/.local/state` means one thing here: a record of what this machine did. It is
never read to decide what to do.

`history.jsonl` is the one entry whose loss is not free — nothing regenerates a
run history. It stays in `state` rather than `share` because it is still only a
record, and because the alternative is pretending a log is data. If it ever
matters enough to survive a wipe, it belongs in the backup repo, not a different
directory.

### What this system puts in `$HOME`

Managed files go in a directory a tool already owns, not loose in `$HOME`.
Anything loose is there because the tool gives no choice:

| Path | Why there |
|---|---|
| `~/.zshrc` | zsh reads only this, unless `ZDOTDIR` is set in `~/.zshenv` — a bigger change than it looks |
| `~/.gitconfig` | git prefers it over the XDG path, and it is user-authored: the engine only **appends an include** |
| `~/.zsh/*.zsh` | snippets, auto-sourced by glob, garbage-collected via the manifest |
| `~/.zsh/configs/*` | whole-file configs, sourced by name, **not** garbage-collected |
| `~/.config/<tool>/` | anything that honours XDG: `git`, `zed`, `opencode`, `tenon` |
| `~/.config/git/ignore` | git's own XDG path for the global ignore list — `core.excludesFile` is still set explicitly, because git only falls back to this path when that key is **unset** |
| `~/.local/bin/` | the runner and its helpers |
| `~/.ansible/pull/tenon/` | `ansible-pull`'s checkout of this repo — ansible's own directory, but the name is **pinned** (see below) |
| `~/.dbt/`, `~/.docker/` | the tool insists |

The distinction inside `~/.zsh` is the one that catches people. A snippet is
sourced because it matched a glob and is deleted when it leaves the manifest; a
config is sourced because something names it and survives forever once written.
Putting a config where the glob can see it would source it at the wrong moment;
putting a snippet in `configs/` would silently stop it loading.

Two rules follow, and both have already been learned the hard way:

- **Tell the tool where you moved its file.** Relocating a config that a tool
  looks for by a fixed path only works if the tool has an override and you set
  it. p10k reads `POWERLEVEL9K_CONFIG_FILE`; without it `p10k configure` writes
  to `~/.p10k.zsh` and the prompt silently never changes.
- **Moving a managed file leaves the old one behind.** Config deploys are not
  garbage-collected, so the previous path stays on every machine that already
  had it — usually shadowing nothing, occasionally shadowing everything. Remove
  it deliberately, in the same change.
- **The pull checkout is pinned, and must never be edited.** `ansible-pull`
  defaults to `~/.ansible/pull/<hostname>`, and a Mac's hostname is not stable —
  joining a network that appends an mDNS `.home` suffix starts a second checkout
  which then sits stale until that network comes back. The hostname is in the
  default so hosts sharing an NFS home don't collide; a per-user macOS home has
  no such sharing. Both callers pass `-d` (`tenon_pull_dir` in
  `local.yml`, `PULL_DIR` in `bootstrap.sh`) and `check.sh` asserts they agree.
  Editing the checkout is separately fatal: `ansible-pull` clones with
  `force=no`, so a dirty checkout makes it **refuse to update**, and the
  scheduled agents then run stale code without complaining.
