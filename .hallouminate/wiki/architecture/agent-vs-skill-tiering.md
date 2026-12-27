# Agent vs Skill: when a behaviour earns its own context

The cheese ecosystem expresses the same review/quality behaviours twice — as a **sub-agent** (in this repo's `agents/registry.yaml`) and often as a paired **skill** (e.g. `/nih-audit`, `/wreck`). This looks like duplication. Mostly it isn't — the two sit on orthogonal axes by design. This page records the decision criteria and the cross-repo constraint that govern any cleanup of the cheese agents, the deferred backlog from the 2026-05 registry review, the 2026-07-31 specialist removal that resolved most of it, the 2026-12-22 and 2026-12-23 removals of unused skills and the `ghostbuster` agent, and the 2026-12-27 removal of three more skills.

See [[agents-dir]] for the registry and deployment paths.

## The two axes

A behaviour is *not* redundant across an agent and a skill when it differs on either axis:

**Axis 1 — agent-tier vs skill-tier (isolation).** A sub-agent earns its own context window for exactly three reasons:

1. **Parallel fork** — N specialists run at once (per-dimension `reviewer` lens workers in `/age` fan-out; per-curd workers in the `/cook` fan pathway).
2. **Bulky-evidence isolation** — it consumes a flood of tool output (ast-grep, full test logs, git history) and hands back a small (~2 KB) digest, keeping the noise out of the orchestrator. (`nih-scanner` ~30 calls, `whey-drainer` test output, `duckdb-expert` query dumps, `explorer`.)
3. **Read-only / write-isolated fork target** — the orchestrator can't inline it safely (`nih-scanner`'s no-write boundary; `roquefort-wrecker` writes in isolation).

If none of those hold — the behaviour is a linear procedure the orchestrator runs in its own context — it belongs in a **skill**. "Migrate an agent to a skill" = "this never actually needed isolation." The clearest case found: a skill that does a single spawn, with no fan-out and no isolation beyond a `$TMPDIR` digest (the `/ghostbuster` skill → `ghostbuster` agent relationship; the skill was removed on 2026-12-22 and the agent on 2026-12-23).

**Axis 2 — detect-only vs detect-and-fix.** Review agents and `/age` dimensions *find*; skills like `/nih-audit` or `/cure` *fix*. `reviewer` (detect, no source edits) vs `/cure`-routed fixes is complementary, not redundant — the boundary is part of the role, not incidental.

A pair is genuine duplication only when it collapses to a *single point on both axes*: single-shot, no isolation, same detect-or-fix mode.

## Agent bodies are not skill-preload shims (2026-07-31 audit)

A dispatch-side audit of the six surviving specialists asked: "if the skill spawned a generic read-only agent with the same prompt, what would be lost?" Verdict for all six: **body-is-essential** — each body carries procedure its dispatching skill never restates (ghostbuster's DEAD/ZOMBIE/GHOST/DORMANT protocol, nih-scanner's ast-grep pattern library, whey-drainer's framework-detection + output caps, duckdb-expert's DuckDB gotchas, roquefort-wrecker's attack phases, worktree-content-digest's default-branch algorithm). Only `duckdb-expert` uses a frontmatter `skills:` preload at all; the others carry zero preloads, so none is "just dumping a skill into context". The registry additionally contributes what a prompt cannot: enforced read-only tool grants (Codex `sandbox_mode = "read-only"` derivation), model tiering (haiku for whey-drainer/duckdb-expert/worktree-content-digest), and per-agent `autoCompactWindow` compaction (which replaced the `maxTurns` caps on 2026-10-20). Several bodies (ghostbuster, nih-scanner, whey-drainer, worktree-content-digest) *could* migrate their static rubrics into skill reference files, but the tool-restriction and tier properties would need the registry regardless.

## The cross-repo ownership constraint (critical)

This is the constraint that governs what is even *doable* in dotfiles:

- **dotfiles owns**: the agent *bodies* (`agents/agent_definitions/` + `agents/registry.yaml`), the **local** skills (`/nih-audit`, `/wt`, … the `skills/` tree), and the T3 workflows in `chezmoi/dot_t3/workflows/dotfiles/` (`age-fanout`, `move-my-cheese`, …).
- **The external easy-cheese plugin owns** the pipeline skills — `/age`, `/cook`, `/press`, `/cure`, `/affinage`, `/mold`, `/cheese`, etc. These install to `~/.claude/skills/` via `npx skills add` (registry `paulnsorensen/easy-cheese`).

Consequence: editing an **agent body** (scoring vocab, a bugfix, a rename) is dotfiles-local. But changing an agent's *output contract* can break a consumer **across the repo boundary** — so every "modernize" needs to confirm whether the easy-cheese consumer parses the field. And "merge agent into skill" is only doable here when the *skill* is dotfiles-local (e.g. `/nih-audit`); merging into `/age` or `/affinage` is a cross-repo (easy-cheese) change.

## Scoring vocab: self-filter vs wire-protocol (historical)

Several agents predated the current severity-tier model and emitted 0-100 confidence scores (flagged in `skills/session-analytics/references/calibration.md`). Whether modernizing to severity tiers (blocker/high/medium/low + `<certain>`/`<speculative>`) was safe depended on whether the *consumer parses the number*: self-filter-only scores (an internal "surface ≥50" gate, consumer reads prose) were safe to modernize (done in PR #253); wire-protocol scores (`fromage-age-history`'s arithmetic ±modifiers, `fromage-secaudit`'s printed ≥50 threshold) were coupled to the old `/age` orchestrator and could not be casually changed. The wire-protocol agents were removed with the old `/age` (see below); the principle stands for any future agent whose output another skill parses. When modernizing a body, leave legitimate *code-measurement* thresholds alone (they measure code, not confidence).

## 2026-07-31 specialist removal

The reduced `/age` (easy-cheese) plus the `age-fanout` workflow dispatch **only phase agents**: an `explorer` packet assembler, per-lens `reviewer` workers, and a cheap `verifier` role resolved through `agent-resolution.md` — no named specialists. That left five registry agents with zero dispatchers (verified across `~/.claude/skills/`, `skills/`, `claude/workflows/`, `bin/`), and they were removed:

- **`fromage-age-arch`, `fromage-secaudit`** — their dimensions (complexity, security) are now `reviewer` lenses reading `references/dimensions.md`. Secaudit's one non-duplicated part, the per-ecosystem audit-tool list (`npm audit`/`uv pip audit`/`cargo audit`/`govulncheck`) plus the unused/overweight/stdlib-replaceable dep checks, was folded into `/nih-audit` as Phase 0.4 rather than kept as a skill: it needs the `depManifest` that skill already builds, and dependency findings skip its library-research phases.
- **`fromage-age-history`** — `/age` SKILL.md states the reduced workflow "intentionally omits the git-history/precedent dimension"; its arithmetic-modifier wire-protocol had no consumer left. Its engine `bin/git-file-risk` and its interpretation tables were extracted into the dotfiles-local `/git-risk` skill (haiku/low), which reports **high/elevated/low bands** instead of ±modifiers — the arithmetic only ever meant something to the old `/age` orchestrator that consumed it. `/git-risk` is deliberately standalone: `age-fanout.js` was left untouched so history risk stays a human-invoked lens, not a hidden severity multiplier. (`/git-risk` and `bin/git-file-risk` were removed on 2026-12-22; see below.)
- **`fromage-fort`** — superseded by `/affinage`, which resolves a fresh read-only `reviewer` through the shared resolver. The old `move-my-cheese`/`cheese-convoy` *commands* that spawned it are archived (`archive/claude-commands/`); the current `move-my-cheese` workflow uses `coder`/`reviewer`.
- **`ricotta-reducer`** — deslop is a `reviewer` lens (per-language `deslop-*.md` refs in the age skill) plus `/de-slop` for fixes (`/de-slop` was removed on 2026-12-27; `/cure` applies the fixes).

This resolved the 2026-05 backlog items for `fromage-age-history` (collapse obviated) and `fromage-fort` (caller audit came back empty). Removal sites: `agents/registry.yaml`, `agents/agent_definitions/`, the `agents:` selections in `chezmoi/.chezmoidata/{claude,codex}.yaml`, `tests/{sync-codex-sources,phase-agent-handoff}.bats`, `claude/README.md`.

## 2026-12-22 removal of unused skills

Eight local skills left `skills/` because the session logs showed almost no use. The logs cover 2026-05-07 to 2026-12-22 and 3,707 sessions: 2,222 Claude, 1,181 Codex, and 304 OMP and Pi. The counts are sessions outside a dotfiles checkout that loaded the skill file. No Claude session called any of the eight through the Skill tool or a slash command.

| Skill | Sessions | Last use | What covers it now |
|---|---|---|---|
| `/claude-local` | 0 | none | Nothing. Its text named sections that `agents/AGENTS.md` no longer has. |
| `/git-risk` | 0 | none | `git log`. `bin/git-file-risk` had no other caller and went too. |
| `/ghostbuster` | 1 | 2026-07-27 | The `ghostbuster` agent, until its removal on 2026-12-23. |
| `/rennet` | 1 | 2026-07-14 | The `triage-sweep` workflow, which reports but does not label or close issues. |
| `/version-doctor` | 1 | 2026-09-24 | The version-compatibility rule in `agents/AGENTS.md`. |
| `/xray` | 1 | 2026-07-27 | `/age` for review, `/mold` for design. |
| `/grok-codebase` | 2 | 2026-07-31 | The `explorer` agent. The quiz has no replacement. |
| `/steel-thread` | 3 | 2026-09-24 | The `explorer` agent and tilth caller queries. |

Low use did not remove a skill that was less than three months old, that a live tool or gate depends on, or that belongs to a suite in use. `/harness-doctor` also had no recorded use, but it stays because it is the only skill that audits config drift across the harnesses.

To restore one, run `git checkout d4a40370 -- skills/<name>`, add its name to `chezmoi/.chezmoidata/claude.yaml`, and run `dots sync`.

## 2026-12-23 removal of `test-sandbox` and the `ghostbuster` agent

The same session logs, read again on 2026-12-23, gave the evidence:

- **`/test-sandbox`** had no load outside a dotfiles checkout since it was added on 2026-05-13. Nothing dispatched it. Write the throwaway test to a temporary file and run `uv run pytest <file>` instead.
- **`ghostbuster` agent** had no recorded spawn, and its only dispatching skill left on 2026-12-22. Use `explorer` for a dead-code search, or `/age` for a review.

Three deployed copies need an explicit removal:

- **OMP agent file:** the OMP agents directory is not an `exact_` directory, so `chezmoi/.chezmoiremove` deletes it.
- **OMP compaction threshold:** the OMP modifier keeps unknown live keys, so its `retired_paths` list drops this one.
- **OpenCode entry:** the OpenCode modifier keeps unknown live agents, so `chezmoi/lib/opencode-config-retired.txt` deletes it.

To restore either one, revert the pull request that removed it and run `dots sync`.

## 2026-12-27 removal of `de-slop`, `git-hygiene`, and the `gh-bootstrap` skill

- **`/de-slop`** showed no quality gain in a same-day replay. The replay ran 32 fresh headless Claude sessions on two small Python tasks, with code scoring. One arm had no Skill tool. The other arm got the prompt "Use the de-slop skill".

  | Model | Arm | Mutants killed | Slop items removed | Cost (USD) |
  |---|---|---|---|---|
  | Opus 5.6 | plain | 76 of 76 | 48 of 48 | 0.39 |
  | Opus 5.6 | with skill | 76 of 76 | 48 of 48 | 0.50 |
  | Sonnet 5.6 | plain | 74 of 76 | 47 of 48 | 0.19 |
  | Sonnet 5.6 | with skill | 70 of 76 | 48 of 48 | 0.25 |

  Limits: Opus is at the ceiling, so a small benefit on harder work stays possible. GPT models were not tested. Codex read the skill in about 230 sessions over 90 days, 24 of them in December. `/age` keeps its own `deslop-<language>.md` references, and `age-fanout` now names them.
- **`/git-hygiene`** said that a companion hook was the real enforcement. No hook blocks `git show <ref>:<path>` or `git cat-file`: an audit ran copies of the three guard hooks, and all of them allowed both commands. No Claude use was recorded in 90 days.
- **`gh-bootstrap`** (external, from `paulnsorensen/git-gouda`) was already replaced by `bin/gh-bootstrap`. See [[agents-dir]]. The registry still listed it, so it still installed.

To restore a local skill, revert the pull request that removed it and run `dots sync`. That restores the `claude.yaml` and `omp.yaml` entries too.

## Remaining backlog

KEEP (isolation genuinely load-bearing): `explorer`/`researcher`/`reviewer`/`coder` (phase backbone), `nih-scanner`, `roquefort-wrecker`, `whey-drainer`, `duckdb-expert`, `worktree-content-digest`. `/wreck` (adversarial, standalone) and `/press` (corrective, diff-scoped, pipeline-gated) are distinct phases — not redundant.

## Shipped

- **2026-07-31** — the five-specialist removal above.
- **PR #253** — `fromage-age-arch` bugfixes (namespace + `Write` disallow), `fromage-pasteurize` → `fromage-secaudit` rename, and the safe scoring modernization above (all agents since removed).
- **PR #252** (sibling, skill-tier) — Claude skills render shared-only (the agent-tier analogue of the agent shared-only change in #248).
