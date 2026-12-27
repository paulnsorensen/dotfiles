# Domain model — dotfiles

Cumulative ubiquitous language for this repo's agent-orchestration domain. Merge, don't overwrite; context-specific terms only.

**Curd** — one file-disjoint unit of a decomposed spec, implemented on its own `curd/<slug>` branch in its own worktree.
_Avoid_: task, unit, slice
_Code_: skills/mold/references/curd-count.md:40-54 (`candidate_curds`)

**Single-pass** — the non-fan-out mode of the retired cheese-factory workflow: one worktree running the full phase chain against the parent spec.
_Avoid_: linear mode
_Code_: none. PR #1830 deleted `claude/workflows/cheese-factory.js`; the mode is in that file at `22037740`.

**Taste-test** — the standalone post-cook reviewer gate (drift / readability / scope / simplify / production-path / wired-callers / locked-decision).
_Avoid_: quick review
_Code_: agents/agent_definitions/taste-tester.md:18-27 (`## Lenses`)

**Mini-spec** — per-curd spec written by the decomposer at `specs/<parent>--<curd>.md`, using mold's mini-spec schema.
_Avoid_: sub-spec
_Code_: skills/mold/SKILL.md § Agent-invoked mini-spec mode

**Plate barrier** — the single opus plate agent that runs once after all curd chains, plating clean branches into PRs whose topology the plate skill picks (never merges).
_Avoid_: publish step
_Code_: none. PR #1830 deleted `claude/workflows/cheese-factory.js`; the phase is in that file at `22037740`.

**No-chain-forward** — directive carried by every phase spawn overriding a skill's `--auto` chaining: write your handoff slug and stop.
_Code_: ~/.claude/skills/ultracook/SKILL.md:87-91

**Pinned surface** — any package whose installed version is exactly recorded in a manifest and moves only via merged bump PRs (never machine-side upgrade).
_Avoid_: managed package, locked dep
_Code_: NEW ENTITY (chezmoi/dot_config/mise/config.toml + packages.yaml `version:` fields + claude.yaml MCP args)

**Brew remainder** — the ~16 formulae + taps + casks left on unpinned brew after the mise migration; the only surface `dots up` still upgrades.
_Avoid_: legacy packages
_Code_: packages/packages.yaml (post-migration residue)

**Exempt channel** — own-authored package deliberately left floating (tilth/hallouminate nightlies, milknado@main); a trusted-author boundary, not an oversight.
_Avoid_: unpinned dep
_Code_: chezmoi/.chezmoiscripts/run_onchange_after_install-{tilth,hallouminate}.sh.tmpl

**Mise manifest** — the repo-authored, chezmoi-deployed mise config holding all aqua/backend tool pins.
_Avoid_: tool-versions file
_Code_: NEW ENTITY (chezmoi/dot_config/mise/config.toml → ~/.config/mise/config.toml)

**Harness** — a native AI coding agent binary (claude, codex, omp) managed by sync's native-harness loop.
_Avoid_: agent binary
_Code_: packages/sync.sh:680-708 (`sync_native_harnesses`)

**Renovate runner** — the self-hosted cron workflow executing Renovate against this repo's four pinned surfaces.
_Avoid_: update bot
_Code_: NEW ENTITY (.github/workflows/renovate.yml + renovate.json5)

**Vault provider** — the secret backend selected by `vault_resolve` for the privileged credential-provisioning path.
_Avoid_: vault CLI, detected executable
_Code_: `bin/lib/vault.sh` (`vault_resolve`, `_vault_resolve_unlocked`)

**Vault source locator** — the non-secret, provider-specific identity of the item or project from which the operator reads runtime credentials.
_Avoid_: vault profile, source URI
_Code_: `bin/lib/vault.sh` (`_vault_onepassword_item`, `_vault_project_id`)

**Vault resolution lock** — the persistent mode-0600 advisory-lock inode that serializes provider readiness probes through `flock` on Linux or pathname-and-command `lockf` on macOS.
_Avoid_: cache lock, PID lock, disposable lock file
_Code_: `bin/lib/vault.sh` (`_vault_with_resolution_lock`, `vault_resolve`)

**Daily user** — the interactive OS account that launches managed harnesses and may be controlled by an adversarial agent.
_Avoid_: agent identity, trusted user
_Code_: `zsh/core.zsh` (retired credential names are removed before harness launch)

**Broker service identity** — a dedicated system account that owns exactly one credentialed upstream MCP consumer.
_Avoid_: vault user, proxy user
_Code_: `bin/agent-secret-install`; `services/agent-secret/`

**Operator identity** — a separate authenticated OS account allowed to approve one exact pending mutation through the broker control socket.
_Avoid_: daily user, agent approver
_Code_: `bin/agent-secretctl`

**MCP firewall** — the broker enforcement point that filters the advertised and callable MCP tool surface and gates mutations without exposing credentials.
_Avoid_: credential proxy, secret API
_Code_: `scripts/agent-secret-broker.py`

**Ratchet gate** — a CI check that fails when a deterministic metric is worse than its recorded threshold; the threshold moves only toward the better value, and only a human edit loosens it.
_Avoid_: perf budget, benchmark check
_Code_: skills/hill-climb/scripts/ratchet.py (`check`, `tighten`)

**Hill-climb thread** — one narrow optimization loop over one journey and one deterministic metric, with state in `.hill-climb/<thread>/` and a `STOP` file that ends any loop driver.
_Avoid_: perf task, optimization ticket
_Code_: skills/hill-climb/SKILL.md; chezmoi/dot_t3/workflows/dotfiles/hill-climb-threads.mjs

**Field gate** — the post-merge evaluator of a harness-climb candidate: an unpaired Welch 2·SE test of the targeted metric, a fixed guard composite, and a token-cost rule over the windows before and after the first sync that deployed the merge.
_Avoid_: A/B test, canary
_Code_: skills/harness-climb/scripts/hc_field_gate.py (`field-gate`)

**Soak window** — the period after a harness-climb gate file merges during which `soak-check` holds Claude and Codex pin bumps, so the field gate compares one harness version.
_Avoid_: freeze, change freeze
_Code_: skills/harness-climb/scripts/soak_check.py; .github/workflows/test.yml (`soak-check`)

**qrun slot ceiling** — the most foreground commands the caller's CPU allocation permits under the [[architecture/qrun]] live-queue design. Pressure can lower the start limit without changing the CPU allocation.[^qrun-ceiling]
_Avoid_: memory budget, worker count
_Code_: `scripts/qrun_capacity.py#_limits`, `scripts/qrun_capacity.py#_host_limits`, `scripts/qrun_capacity.py#_group_limits`

[^qrun-ceiling]: See the design decision in [[architecture/qrun]] and the resource checks in `scripts/qrun_capacity.py#capacity`.
