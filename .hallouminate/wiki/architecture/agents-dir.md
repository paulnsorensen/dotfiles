# The `agents/` Registry System

`agents/` is the shared source for MCP servers, cross-cutting hooks, sub-agent definitions, system-prompt content, and the common name/quote bank. `ap` lowers compatible registries into three layouts (Claude, Codex, Copilot); the OMP assembler consumes selected shared assets through its native chezmoi tree.

The split that matters: **`agents/` declares shared content; each harness adapter owns its native shape.** `ap` is one adapter, not the owner of every live harness.

## Why registries instead of per-harness config

Harnesses want different native shapes: Claude uses a plugin tree, Codex uses `config.toml` plus agent TOML, Copilot uses its own MCP and hook schemas, and OMP uses a native package tree. One shared declaration with explicit adapters prevents those copies from drifting.

The registries are also the stable **edit surface**. `mcp-edit` opens the global Claude registry, not the profile registry.[^mcp-deploy] You never hand-edit a rendered artifact — you edit a registry and re-run the deploy.

## The four registries (one per concern)

| Concern | File | Edit alias | Shape |
|---|---|---|---|
| Profile MCP servers | `agents/mcp/registry.yaml` | edit the file directly | name-keyed mapping |
| Hooks | `agents/hooks/registry.yaml` | `hook-edit` | name-keyed mapping |
| Sub-agents | `agents/registry.yaml` | `agent-edit` | name-keyed mapping |
| Skills | `skills/_registry.yaml` (external) + `skills/` tree (local) | `skill-edit` | sources + dir tree |

These four are unioned by the `base` profile — the only profile that reads *all four* registries (see `profiles/base/profile.yaml`). Profiles that include `base` use that union. Claude's isolated profiles (`fe`, `review`, `spec`, `todo`, `plugin`, `tui`, `oss-docs`, `skills-doctor`) do *not* `include: [base]`; each uses its direct `registries.agents` input. The Codex-only isolated profiles (`codex-code`, `codex-plan`) define their own closed worlds. `mgmt` is not isolated.

### MCP registry — `agents/mcp/registry.yaml`

A mapping of `name → {command, args, env, scope, harnesses, gate_unless, optional, description}`. The non-obvious fields:

- **`harnesses`** — explicit membership list. The current shared default is the three `ap` targets; individual renderers can narrow their fallback, so read the renderer constant when absence semantics matter.
- **`gate_unless`** (Claude-only) — skips an MCP when the named environment flag is active, avoiding duplicate plugin-owned and user-scope servers. Non-Claude renderers ignore it.
- **`optional`** — drops an entry non-fatally when a referenced environment variable is absent. Managed entries now use the credential broker, so this mainly survives for profile-local MCPs.
- **`scope`** (Claude-only) — `user`, `project`, or `local`.

#### Per-harness `args`/`env` via Go templates

A handful of MCP values must differ per harness. The registry expresses this with Go-template syntax against `$h` (the active harness), e.g. `'{{ if eq $h "claude" }}claude-code{{ else }}{{ $h }}{{ end }}'`.

The mechanism is live but **currently unexercised** — its only real user was serena's `SERENA_MUX_HARNESS`, and serena is retired ([[serena-retirement]]). Expect to be the first to re-use it, and expect no existing entry to copy from.

`ap` renders this per-value: `agent_profile/templating.py:render_value` shells out to `chezmoi execute-template` only for strings containing `{{` (the common bare-string case incurs zero subprocess overhead), prepending `{{ $h := env "HARNESS" }}` so `$h` resolves. A missing `chezmoi` binary falls back to the unrendered string with a one-time stderr warning rather than crashing — `ap` doesn't hard-depend on chezmoi.

Note: the bash-style `${VAR}` env refs (resolved from `$DOTFILES_DIR/.env`) are a *separate* pass from the Go-template pass and are untouched by it.

#### Milknado fleet workflow retired (2026-09-29)

The `milknado-fleet` Workflow script, its worker TOML, and the three-server worker MCP file (`~/.config/milknado/worker-mcp.json`) are retired. The fleet added a worker-only launch path that shipped with the dotfiles; the milknado plugin, MCP servers, and `uv` package stay.

Cleanup runs through chezmoi. `~/.claude/workflows/` is an `exact_` tree, so the stale `milknado-fleet*` copies leave on the next apply. `.config/milknado/worker-mcp.json` is listed in `.chezmoiremove` because a deleted source file leaves its target orphaned. The directory `~/.config/milknado/` stays because milknado owns other state there.

History for the worker MCP file design (three servers instead of fifteen, rejected `ap` profile and `--setting-sources ""` alternatives) lives in `log.md` under `milknado-worker-mcp-20260929`.

### Hook registry — `agents/hooks/registry.yaml`

A mapping of `name → {event, script|command, shared_assets, harnesses, matcher, timeout, async, description}`. Key design points:

- **`script` vs `command` are mutually exclusive.** `script` deploys a repo file; `command` is literal. Claude validates the invariant; the other renderers consume script-backed entries.
- **`shared_assets`** — runtime files copied beside a hook under the target harness tree.
- **`harnesses`** defaults to Claude-only; every additional renderer requires explicit membership.
- **`matcher`** is event- and harness-specific: Claude emits tool matchers, while Codex accepts a session-source matcher.
- **`async`** is a Claude-only boolean.

#### The self-locating hook (why `shared_assets` works)

`agents/hooks/session-start-cheese-flair.sh` injects rotating cheese flair at session start. It must run identically under `~/.claude/` and `~/.codex/`, so it resolves its lib and bank *relative to its own deployed path* (`$SCRIPT_DIR/../lib`, `$SCRIPT_DIR/../reference`), not the source. It deliberately uses `BASH_SOURCE[0]` *without* canonicalizing symlinks: the lib/bank live canonically under `agents/lib/` + `agents/reference/` and are *copied* (not symlinked) into the harness layout, so resolving a symlink back to `$DOTFILES/claude/` would miss them. This is the critical reason `shared_assets` deploy paths drop the leading `agents/` segment (`base.shared_asset_relpath`): `agents/lib/cheese-flair.sh` → `~/.<harness>/lib/cheese-flair.sh`, exactly where the script looks.

### Agent registry — `agents/registry.yaml`

The cheese sub-agents. Metadata lives in the registry; instruction bodies live as frontmatter-free Markdown at `body_path` under `agents/agent_definitions/`. This split keeps all per-harness metadata in one YAML file while bodies stay editable prose.

- **`models` is per-harness**: each renderer reads its own key; `inherit` or absence means no override. The Copilot renderer emits `models.copilot` as one pinned `model:` line (Copilot CLI ≥ 1.0.83 honors it; before that it was stripped). No `model-policy` or fallback list is emitted — a list would need a registry schema change across every renderer, so it stays a follow-up. The phase agents leave `models.copilot` unset on purpose.
- **`autoCompactWindow` is Claude frontmatter**: the Claude file carries it, and Claude compacts the sub-agent at that token count. It replaced `maxTurns` on 2026-10-20, because Claude Code never enforced `maxTurns`. See [[subagent-turn-budgets]].[^auto-compact]
- **`tools` / `disallowedTools` are lists.** Claude renders CSV frontmatter; Codex derives sandbox/read-only intent. `shared.agent_is_read_only` also counts MCP write surfaces, not only `Edit`/`Write`.

Two tiers live here: narrow specialists (`ghostbuster`, `nih-scanner`, `roquefort-wrecker`, `duckdb-expert`, `whey-drainer`, `worktree-content-digest`) used as fork targets by dotfiles-local skills, and four general phase agents (`explorer`/`researcher`/`reviewer`/`coder`) modelling the explore→research→review→code loop. `judge` is a read-only agent for Workflow scripts, not a phase agent. Its prompt names `Judge mode: advise` (approve, revise, or stop an approach) or `Judge mode: verify` (re-run one acceptance check in a named worktree). It returns a verbatim `blocked: missing-contract` block when the line is missing, and it uses an allowlist (`Bash`, `ToolSearch`, tilth read and search) at `powerful` tier.[^judge] The former `/age` fork specialists (`fromage-age-arch`, `fromage-age-history`, `fromage-secaudit`, `fromage-fort`, `ricotta-reducer`) were removed 2026-07-31 — the reduced `/age` + `age-fanout` workflow dispatches only `explorer`/`reviewer` workers, leaving them dispatcher-less (see [[agent-vs-skill-tiering]]). Planning is intentionally *not* an agent: it owns the human-approval loop and a level-1 sub-agent can't fan out, so it stays an orchestrator concern.

The four phase agents hand results back through their **final message**, which the harness returns to the orchestrator as the tool result. Each agent body carries the same four-line handoff block (`status` / `next` / `artifact` / one-line orientation), and `tests/phase-agent-handoff.bats` locks the four copies byte-identically rather than treating the preamble as their schema owner.[^handoff] The block is the in-session twin of the `/wheypoint` slug. Agents do **not** call `/wheypoint` on clean completion; when context is exhausted, their role-owned handoff rules checkpoint durable state and tell the orchestrator which fresh phase agent should continue. The heavier fork specialists (`ghostbuster`, `nih-scanner`) use the same principle: finalize partial output and flag unscanned scope before their context limit.

#### Dispatch gates are mechanical, not prose (2026-09-10, dotfiles#952)

Sixty days of Claude session analytics (609 `Agent` dispatches) showed three agent-side gates never fired as prose: 72 of 148 reviewer dispatches had no `Review mode:` line and zero returned blocked; 0% of coder dispatches carried `Done means`, yet none refused; taste-tests ran up to six Opus rounds on one draft. The definitions now make each gate a verbatim block the worker copies rather than composes:

- `reviewer.md` scans for the literal `Review mode:` before any tool call and returns a fixed `blocked: missing-contract` handoff otherwise. Round ≥ 3 of a taste-test returns `blocked: taste-loop` so the parent asks the user. `taste-test` is declared sufficient at `default` power / `medium` effort (its fix-rate matched severity-report at the same prompt size, so the `powerful` tier added cost without signal — easy-cheese#659).
- `coder.md` returns `blocked: missing-contract` when **both** `Done means` and `Scope fence` are absent; one missing field still asks. The resume brief's Gates section records the worktree path and base SHA so a resumed coder reuses the worktree (26 cold installs in one session was the trigger).
- `preamble.md` carries five numbered **Dispatch gates** and two table changes: `coder` is "not under `/age`" (39 of 67 age-span coders were cure work that `/cure` owns) and `whey-drainer` gets a row (1 spawn in 60 days because coders ran gates themselves).

Agent definitions own model selection. Skills request capability tiers: `cheap | default | powerful`.
The September 28, 2026 policy replaces Terra with Sol and promotes the high tier to Astra.[^routing-tiers]

| Tier | Claude | Codex | OMP alias |
|---|---|---|---|
| `powerful` | `opus` | `gpt-6.3-astra` | `@strong` |
| `default` | `sonnet` | `gpt-6.2-sol` | `@balanced` |
| `cheap` | `haiku` | `gpt-6-luna` | `@fast` |

Coder, explorer, researcher, generalist, ghostbuster, and taste-tester use Sol on Codex.
Reviewer and judge use Astra. Mechanical specialists retain Luna.
Claude's existing role-specific model assignments stay unchanged.[^routing-tiers]

Registry `effort` now pins Claude and Codex reasoning.
Both Codex renderers previously omitted it, despite rendering the model.
OMP-native `thinkingLevel` remains independent.
See [[omp-agent-model-effort]] for the complete workload matrix and rationale.

[^routing-tiers]: `agents/registry.yaml`; `chezmoi/.chezmoidata/codex.yaml`; `chezmoi/.chezmoidata/omp.yaml`; `tests/agent-skill-model-effort.bats`

### Skills — `skills/` tree + `skills/_registry.yaml`

Two sources unioned at ingest (`ingest._expand_skills`):

- **Local**: `skills/<name>/SKILL.md` becomes a `path:` item for `ap`; OMP copies the selected local set into its exact chezmoi tree.
- **External**: `_registry.yaml` sources are fetched by `npx skills add` for CLI-supported harnesses and vendored by the chezmoi assembler for OMP, honoring each source's `harnesses:` filter.

Pure-prompt, user-invoked skills marked `disable-model-invocation: true` are the model-policy exception: they inherit the session model and omit `model` and `effort`. The tier→effort gate skips these inline skills but still enforces explicit matching fields for selected workflow skills.[^inline-skill-model]

[^inline-skill-model]: `skills/wat/SKILL.md:1-7`; `tests/agent-skill-model-effort.bats:80-106`

#### Executable skill templates

Executable skill templates belong in the owning skill's `assets/` directory.
The system diagram skill keeps its runnable template in `assets/widget-scaffold.html`.[^diagram-asset]
The reference explains layout, data, and geometry without duplicating executable code.[^diagram-asset]
This split permits direct browser checks and avoids reconstructing required DOM elements and styles.
Recursive skill deployment carries nested assets without another registry entry.[^skill-asset-copy]

The diagram skill uses progressive disclosure (2026-10-08).
These decisions hold:

- Three levels: L0 Overview (Exec), L1 Map (PM), L2 Detail (Eng). L0 reuses L1 geometry through semantic zoom, so no level relayouts. Reason: one geometry keeps the diagram stable when the reader changes level.[^diagram-asset]
- Hidden elements use `opacity: 0`, `pointer-events: none`, `tabindex=-1`, and `aria-hidden=true`, never `display: none`. Reason: the skill already bans `display: none` during streaming, and the attributes keep hidden items out of the tab order.[^diagram-asset]
- Group containers (`G`) are not nodes. A group edge (`of`) shows at L0 only, takes its members' worst state, and carries no source. Reason: a summary edge must never look better than its members.[^diagram-asset]
- An answer strip holds one sentence of at most 20 words per tab. This lifts the no-prose rule for that sentence and the walkthrough captions. Reason: a reader needs the conclusion before the detail.[^diagram-asset]
- `scripts/check-widget.mjs` enforces word, sentence, and contrast limits. The agent gets 2 fix rounds, then reports what remains. Reason: a bounded loop stops endless rewrites and still shows the open findings.[^diagram-asset]
- Every colour is a CSS custom property. Light values sit in `:root` and dark values sit under `prefers-color-scheme: dark`. Reason: one theme source lets the script check contrast in both schemes.[^diagram-asset]
- The check script is original code. It adopts ideas from answer-me-with-html, not its code. Reason: the script is written fresh, so no MIT code or licence notice enters the repo.[^diagram-asset]
- Proposal and level switches are plain button groups that use `aria-pressed`, not tab roles. The SVG uses `role="group"`, not `role="img"`. Reason: one shared SVG has no tabpanel, and `role="img"` makes the focusable nodes inside it presentational.[^diagram-asset]
- `check-widget.mjs` stubs only the element ids present in the markup, paints every tab, and requires a valid state for every tab on each non-group edge. Reason: a missing id or tab state otherwise passes the check and fails in the browser.[^diagram-asset]

[^diagram-asset]: `skills/interactive-system-diagram/assets/widget-scaffold.html`; `skills/interactive-system-diagram/references/widget-scaffold.md`; `skills/interactive-system-diagram/SKILL.md`; progressive-disclosure decisions from PR #1217, 2026-10-08; asset and reference split from PR #1209 artifact extraction.
[^skill-asset-copy]: `.sync-lib.sh:389-413,613`.

*Source: PR #1217 progressive disclosure, PR #1209 artifact extraction, and recursive skill deployment · Updated: 2026-10-08 · Supersedes: none*

#### User-only skills need a Codex sidecar (2026-09-12)

`disable-model-invocation: true` is a Claude Code field. OMP honors it (normalized to `disableModelInvocation`); Codex ignores it and will auto-invoke the skill from `~/.agents/skills` on a description match. A user-only skill therefore ships **both** the frontmatter flag and `skills/<name>/agents/openai.yaml` with `policy.allow_implicit_invocation: false`. `install-local.sh`, the chezmoi `exact_skills` assembler, and `npx skills add --copy` all carry the nested `agents/` directory, so nothing else is needed. `$ARGUMENTS` substitution is also Claude-only; user-only skills state their grammar in `argument-hint` and parse "the text after the skill name" in prose. First applied to `/skillz` and `/land`. The full matrix and sources live in `skills/skillz/references/harness-layout.md` in `paulnsorensen/skillz-that-grillz`, which `/skillz self-update` re-researches and rewrites (its `Checked:` date is the staleness signal). Research record: `.cheese/research/cross-harness-skill-layout.md`.

#### Shared land workflow

`/land` uses one workflow for Claude and Codex, with their existing user-only invocation controls.[^land-workflow]
The workflow identifies bot authors by API type instead of a reviewer-name list.
This prevents one bot's empty summary from hiding another bot's findings.
Queue entry or auto-merge acceptance is not completion.
The workflow diagnoses queue removal before repair and requeue.
It verifies the merge commit against current `main`, because squash and rebase can change the PR head SHA.[^land-workflow]

[^land-workflow]: `skills/land/SKILL.md`; `skills/land/references/gh-recipes.md`; `skills/land/agents/openai.yaml`; user decision, 2026-10-06.

#### Python scaffold assets (2026-10-08)

`/python-scaffold` is user-only and ships an `agents/openai.yaml` sidecar. Its assets render a uv repository with ruff, basedpyright, vulture, pytest, prek, CI, and agent files.[^python-scaffold]
These decisions hold:

- Instruction assets use `.template.md` names. Reason: a nested `AGENTS.md`, `CLAUDE.md`, or `SKILL.md` in the skill tree can load as live instructions or as a second skill.[^python-scaffold]
- No asset uses a `.tmpl` suffix. Reason: the skill tree is copied into the chezmoi source, and chezmoi renders `.tmpl` files; the CI asset holds `${{ }}` expressions.[^python-scaffold]
- Placeholders are `__PROJECT__`, `__PACKAGE__`, and `__PYTHON__`. Reason: they cannot clash with Go templates, just interpolation, or GitHub expressions.[^python-scaffold]
- vulture scans `src` at confidence 60, and basedpyright runs `recommended`. Reason: the local Python repos agree on both, and a higher vulture floor hides unused functions.[^python-scaffold]
- `tests/python-scaffold.bats` runs the networked render test only with `PYTHON_SCAFFOLD_E2E=1`. Reason: it downloads the dev tools for two fresh projects.[^python-scaffold]
- The scaffold writes `AGENTS.md` and no `CLAUDE.md`. Reason: Claude Code reads `AGENTS.md` when no `CLAUDE.md` exists, so one file serves every harness. An existing `CLAUDE.md` imports `@AGENTS.md`. User decision, PR #1222.[^python-scaffold]

[^python-scaffold]: `skills/python-scaffold/SKILL.md`; `skills/python-scaffold/references/decisions.md`; `tests/python-scaffold.bats`.

#### Doop design-system evaluation cases

The Doop design-system skill pairs two tasks that use the same facts but require different design decisions.[^doop-cases]
For example, a traveler needs the next usable departure. A dispatcher needs to compare platform changes.
Keep both tasks in one `skillz` family so their shared fixture cannot appear in both training and evaluation.
Check the assignments with `skillz-experiment.pyz plan --target skills/doop-design-system --edit prose` after adding a family.
A new split can reuse previously scored cases. It does not make them unseen.

[^doop-cases]: `skills/doop-design-system/SKILL.md:43`; `skills/doop-design-system/evals/evals.json:309`; `skills/doop-design-system/evals/files/hierarchy.txt:1`.

*Source: Doop skill case design and local skillz plan · Updated: 2026-12-12 · Supersedes: none*

#### Python BDD standard (2026-10-10)

`/python-bdd` complements `/python-scaffold` with behavioral integration tests and build verification.[^python-bdd]
New projects use uv and pytest-bdd. Existing projects retain their tools unless the user approves migration.
The skill separates scenario language from the real production boundary that the test exercises.
It keeps focused unit coverage instead of prescribing a unit-first loop for every behavior.
A reversible regression probe must fail for the intended reason before coverage claims become evidence.
An isolated installed-wheel smoke test checks packaging separately from editable-source tests.
These checks target false-green suites without equating integration coverage with browser-only testing.

The skill packages cited research and runner-neutral evaluation requirements.
The cases do not claim compatibility with skillz autoimprove or NVIDIA dataset schemas.
A live optimization run still needs the selected runner's approvals and budget.
User-only frontmatter and the Codex sidecar preserve explicit invocation across supported hosts.[^python-bdd]

[^python-bdd]: `skills/python-bdd/SKILL.md`; `skills/python-bdd/references/research.md`; `skills/python-bdd/evals/EVAL.md`; `skills/python-bdd/agents/openai.yaml`; user decision, 2026-10-10.

*Source: Python BDD skill design and user-approved tooling choice · Updated: 2026-10-10 · Supersedes: none*

`npx skills add` never prunes: renaming a local skill leaves the old copy under `~/.agents/skills/<old-name>` until it is deleted by hand (seen with `skill-improver` → `skillz`).

#### Vendored skills overwrite local skills of the same name (2026-09-22)

`sync_claude_chezmoi_sources` copies the local `claude.skills` selection first. `_cz_vendor_external_skills` then copies each external source into the same `exact_skills` tree. A vendored skill with a local name silently wins. To move a skill from an external repo into `skills/`, remove it from the source repo too, or give that source an explicit `skills:` allowlist.

`bash-shortening` moved from `skillz-that-grillz` into `skills/` this way. `chezmoi` moved too, but as a repo-local skill: `.agents/skills/chezmoi/` (read by Codex and other `.agents` hosts) plus a `.claude/skills/chezmoi` symlink for Claude Code. It is not in `claude.skills`, so it never deploys globally. `.gitignore` re-includes only these two paths under the ignored `.agents/` and `.claude/` trees. `tests/bash-shortening.bats` needs ast-grep on PATH (`ast-grep`, or the deprecated `sg` alias); CI installs `ast-grep-cli` through `uv tool`, which provides `ast-grep` and `sg`. See [[operations/ast-grep]] for the pins and the eval sandbox link.

#### Moving a local skill to an external source (2026-09-30)

`skillz` moved the other way: the local `skills/skillz/` is retired, and `paulnsorensen/skillz-that-grillz` (no pin, so it tracks `main`) now ships it to every harness. The source lost its `harnesses: [claude]` filter, so the npx leg reaches Codex, Cursor, and Copilot and the chezmoi leg reaches OMP (Cursor removed 2026-12-11). `session-analytics` stays local: grillz bundles a private copy of the engine under `skillz/engine/`, but it ships no `session-analytics` skill, and `prompt-analytics`, `tool-efficiency`, `work-recovery`, and `duckdb-expert` still depend on the local one.

Gotcha: `install-external.sh` installs external sources first, then the local tree, then `reconcile_local_skills`. Before this change, the reconcile deleted every manifest name that the local tree dropped, so it removed the grillz `skillz` copy that the same run had just installed. Later syncs hit the external cache and never restored it. The reconcile now keeps a retired local name when a registry source provides it. When it cannot resolve a source's names, it skips cleanup and keeps the manifest, so the next sync retries.

`build-optimize`, `ci-optimize`, and `coderabbit` moved to `paulnsorensen/git-gouda` on 2026-11-29. Gouda names the third skill `config-review-bot`. Before the move, each name had a local copy and a vendored copy. `_cz_copy_encoded` overwrites files and removes none, so the deployed skill mixed both copies: vendored files won, and local-only files survived. Remove the `claude.skills` entry together with the directory; assembly fails on a selected name that has no `skills/<name>`.

`gh-bootstrap` is no longer a skill. Its work is deterministic `gh api` calls, so it is now `bin/gh-bootstrap` plus `bin/lib/gh-bootstrap.sh`: merge defaults, a "main: PR + CI" ruleset upsert, and release-notes and release-workflow scaffolds. A skill added model cost and variance with no judgment to apply.

## The edit → render → deploy workflow

1. **Edit the appropriate source.** Use the profile registry for scoped MCP servers and each harness’s `.chezmoidata` registry for global Claude, Codex, or OMP settings.
2. **Render or assemble.** `ap` compiles explicit profiles for Claude, Codex, and Copilot. `.sync-lib.sh` assembles the exact Claude, Codex, and OMP payload trees.
3. **Deploy with `dots sync`.** Chezmoi applies native files, then harness-specific reconcilers converge CLI-managed MCPs and packages. `ap install global` is no longer the machine-convergence path.

The standalone `agents/mcp/sync.sh` installer was retired because it could write a second, conflicting set of global servers. `dots sync` reconciles Claude user servers from `chezmoi/.chezmoidata/claude.yaml` and replaces Codex’s server table from `chezmoi/.chezmoidata/codex.yaml`. Keep `agents/mcp/registry.yaml`: the `ap` base profile reads it, and `wt` uses it to generate worktree permissions. Claude plugin sync also still uses the shared shell helpers.[^mcp-deploy]

[^mcp-deploy]: `.sync:140`, `.sync-lib.sh:1429-1449`, `chezmoi/private_dot_codex/modify_private_config.toml:88-97`, `profiles/base/profile.yaml:12`, `bin/wt:94-98`, `claude/worktree-settings.sh:33-45`, `zsh/claude.zsh:209`, `claude/plugins/sync.sh:160-184`.

The old hook installer was removed because it wrote a second copy of settings that `dots sync` already owns. Keep the hook registry: Codex still renders it, while Claude takes its hook settings from its own registry.[^hook-deploy]

[^hook-deploy]: .sync-lib.sh:910; chezmoi/.chezmoidata/claude.yaml:59.

## The non-registry files in `agents/`

Shared agent *content* that chezmoi copies directly (not through `ap`):

- **`agents/AGENTS.md`** — global coding-agent preferences installed for Claude, Codex, and Pi.
- **`agents/preamble.md`** — the compact standing system-prompt addendum. `tilth preamble --append` puts it after the tilth preamble. `bin/dotsclaude` passes the joined file with `--system-prompt-file`; `install-prompts.sh` installs it as Codex's `model_instructions_file`. OMP and Pi use separate native `APPEND_SYSTEM.md` files because their prompt contracts differ.

See [[../harnesses/index]] for how each harness consumes these artifacts and the official docs for its native config surfaces.

[^auto-compact]: Claude Code sub-agent docs (`autoCompactWindow`, v2.1.296+, 100000 to 1000000); implemented in `agent-profile/agent_profile/shared.py` (`claude_agent_frontmatter`), `.sync-lib.sh` (`_cz_render_claude_agent`), and `agents/registry.yaml`.
[^handoff]: `agents/agent_definitions/{explorer,researcher,reviewer,coder}.md`, `tests/phase-agent-handoff.bats:18-42`
[^judge]: `agents/agent_definitions/judge.md`, `tests/phase-agent-handoff.bats`. Advise mode runs at the registry tier. Verify mode runs at the default tier per call, set by the caller.

*Source: preamble and coder prompt consolidation · Updated: 2026-07-28 · Supersedes: preamble-owned phase handoff schema*

*Source: MCP deploy paths cited above · Updated: 2026-12-12 · Supersedes: standalone MCP installer guidance.*
