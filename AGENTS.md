# AGENTS.md

Dotfiles repo for a vim-centric, macOS-oriented terminal environment: zsh, git, and harness-agnostic agent configuration. The root `CLAUDE.md` imports this file.

## Writing style

Write mostly in Simplified Technical English (ASD-STE100): short sentences, one idea per sentence, active voice, and present tense. The global agents doc (`agents/AGENTS.md`) carries the full rule; do not restate it elsewhere.

## Ground first

This is a router, not the full reference. Before changing agent config, harness wiring, registries, chezmoi, sync, or local-LLM plumbing, query `repo:dotfiles:wiki` with `ground`, `read_markdown`, or `list_tree`.

When work establishes a durable decision or gotcha, record its *why* with `add_markdown`; direct wiki edits require `hallouminate index`.

## Topic map

| Topic | Wiki page |
|---|---|
| Registries, MCPs, hooks, agents, skills, system prompt | [[architecture/agents-dir]] |
| Plugins across harnesses | [[architecture/cross-harness-plugins]] |
| MCP credential isolation | [[architecture/agent-secret-isolation-001]] |
| Config drift and settings repair | [[architecture/config-drift]] |
| Codex-authoritative chezmoi regime | [[architecture/chezmoi-authoritative-codex]] |
| Harness wiring | [[harnesses/index]] |
| Sync and chezmoi | [[operations/sync-and-chezmoi]] |
| Git tooling, prek, Claude plugins | [[operations/dev-environment]] |
| Remote access | [[operations/remote-access]] |
| TUI design suite, agent-tty, VHS | [[architecture/tui-suite]] |
| T3 Code launch args, permission mode, connectors | [[architecture/t3-code-launch]] |
| T3 server settings, favorites, memory protection | [[architecture/t3-server-settings]] |

## Source of truth

Never edit a rendered target. Edit the source, then deploy.

| Change | Edit | Deploy |
|---|---|---|
| Claude MCP, hook, agent, skill, permissions, env, or marketplace | `chezmoi/.chezmoidata/claude.yaml` (+ referenced source files) | `dots sync` |
| Sub-agent definition | `agents/registry.yaml` + `agents/agent_definitions/` + `claude.yaml` | `dots sync` |
| Claude built-in agent shadow (`Explore`, `Plan`, `general-purpose`) | `claude/agents/<name>.md` | `dots sync` |
| Local/external skill | `skills/` or `skills/_registry.yaml` + `claude.yaml` | `dots sync` |
| Cross-harness plugin | `agents/plugins/registry.yaml` | `dots sync` or `plugin-sync` |
| Claude-native plugin | `claude/plugins/registry.yaml` | `dots sync` |
| Codex MCP, config scalar, or agent selection | `chezmoi/.chezmoidata/codex.yaml` | `dots sync` |
| T3 Code Claude launch args or T3-only Claude settings | `chezmoi/.chezmoidata/t3.yaml` / `chezmoi/dot_t3/private_userdata/claude-settings.json.tmpl` | `dots sync`, then restart T3 |
| T3 workflow (move-my-cheese, age-fanout, …) | `chezmoi/dot_t3/workflows/dotfiles/*.mjs`; graphs in [[architecture/t3-workflow-diagrams]] | `dots sync` after `t3 workflow list` shows no open run |
| Package / OMP, Pi, OpenCode, or Agy config | `packages/packages.yaml` / `chezmoi/.chezmoidata/{omp,pi,opencode,agy}.yaml` | relevant `dots` command |
| Secret (API key, token) | the vault — never `.env`. Key names: `secrets/secrets.env.tmpl` | run `bin/vault-provision` as the operator |
| Repo-local skill (this repo only) | `.agents/skills/<name>/` + `.claude/skills/<name>` symlink | none — reads directly, no `dots sync` |

Implementation details (vault provisioning, codex merge semantics, credential isolation) live in the wiki — see [[operations/sync-and-chezmoi]] and [[architecture/chezmoi-authoritative-codex]].

## T3 Code model favorites

Keep each managed T3 Code favorite on the latest available model in its family. Check the live provider catalogs when a new model ships, and replace the old favorite in the T3 registry.

## Required gates

1. Run `dots sync` after registry, skill, agent, plugin, or docs-source changes, and before committing (repo-local `.agents/skills/` excepted).
2. Run only tests that exercise the changed code or configuration. For bug fixes, show the focused test failing before the fix and passing after it.
3. New shell logic belongs in a sourced library with Bats coverage; keep `.sync` scripts to parsing and dispatch.
4. For chezmoi: never commit plaintext secrets; never edit managed targets; run `chezmoi --source $DOTFILES/chezmoi diff` before template changes; use `prompt*` only in `.chezmoi.toml.tmpl`.
5. When auto mode requests Bash file operations, use the configured file tools. OMP uses native tools; Claude and Codex use Tilth.
6. Skip local checks for read-only analysis, unchanged handoffs, and prose-only changes. A prose-only change edits only Markdown prose, not frontmatter, code blocks, templates, or other files. Gate 1 still applies.
7. Leave the full test suite and repository-wide checks to CI. Do not run them locally (including `dots test`, `qjust check`, and `qjust lint-markdown`) unless the user explicitly requests them. Always run mandatory Git hooks. Let Milknado run its required `just check` gate at task completion. Do not run it separately.
8. Docs-only edits still run relevant lint, deploy checks, and repository-specific gates when they are not prose-only. Limit local checks to the changed files. Leave repository-wide checks to CI as in gate 7.

## Code Review Rules

`REVIEW.md` holds the review rules for this repository. Follow it in every review.

## Commands

`dots sync`, `dots test`, `dots doctor`, `dots claude diff`

`mcp-edit`, `hook-edit`, `agent-edit`, `skill-edit`, `plugin-edit`; `cc`, `ccc`, `ccr`; `ccw`; `wt`, `wt-git`, `wt-find`, `wt-sweep`, `wt-rm`, `wt-check` (former `ccw-*` names still work).

## Repo-specific gotchas

- `bin/` runs live from the clone; its edits need no chezmoi apply.
- New `zsh/` files need an ordered `zshrc` source entry.
- Reference docs belong in gitignored `reference/`.
- `harness-climb/gates/` holds frozen gate files; see [[architecture/harness-climb]].
- `git commit --no-verify` is only for rare temporary prek overrides.
