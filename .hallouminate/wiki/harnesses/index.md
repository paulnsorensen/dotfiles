# Supported Harnesses

The repo uses native configuration for six AI coding surfaces.

- [[claude]] — Claude Code.
  - [[claude-desktop-sessions]] defines how the Desktop Code tab starts sessions.
- [[codex]] — OpenAI Codex CLI.
  - [[codex-hooks-schema]] defines the managed hook shape.
  - [[../architecture/chezmoi-authoritative-codex]] defines config ownership.
- [[omp]] — oh-my-pi, managed through `omp.yaml` and `dot_omp/`.
  - [[omp-plugins]] defines native marketplace and npm plugin ownership.
- [[pi]] — upstream Pi, managed through `pi.yaml` and `dot_pi/`.
- [[opencode]] — OpenCode, managed through `opencode.yaml` and `dot_config/opencode/`.
- [[agy]] — Antigravity CLI, managed through `agy.yaml` and `dot_gemini/`.

Retired: [[wheypoint-stop-hook]] records the removal of the automatic wheypoint Stop gate from every harness (PR #1267). The `/wheypoint` skill remains. [[cursor]] records the removal of Cursor (2026-12-11).

The Copilot integration retired as a unit. Removing only the launch wrapper would have left MCP servers, hooks, and skills under separate installers. Dotfiles no longer manages those targets. Sync leaves personal files alone.[^retired]

[^retired]: `chezmoi/lib/skill_agents.txt:1-3`, `agents/plugins/registry.yaml:14-37`.

Sync does not remove the files that an earlier sync deployed under `~/.copilot/`. On a machine that had Copilot, these files stay:

- `hooks/git-guard.sh` and `hooks/git-guard.json`
- `hooks/sensitive-file-guard.sh` and `hooks/sensitive-file-guard.json`
- `hooks/lib/sensitive-file-guard.js`
- `mcp-config.json`

This is deliberate. A removal entry would take the two guards from a machine that still runs Copilot, and `mcp-config.json` can hold personal servers. The git guard loads `agents/lib/git-guard.js` from the checkout, so it follows the repository. The sensitive-file guard uses its deployed copy, which no longer updates. When Copilot is not in use, delete the files by hand.[^copilot-leftovers]

[^copilot-leftovers]: `chezmoi/.chezmoiremove:35-39`, `agents/lib/git-guard.js:285-295`, `tests/git-guard.bats:364-387`.

## Capability support matrix

| Capability | Claude | Codex | OMP | Pi | OpenCode | Agy |
|---|:---:|:---:|:---:|:---:|:---:|:---:|
| Hooks / extension events | ✅ | ✅ | ✅ | ✅ | ✅ post-idle plugin | ✗ |
| Sub-agents / agent defs | ✅ | ✅ | ✅ | ✅ package | ✅ shared + advisor | ✗ |
| MCP servers | ✅ | ✅ | ✅ | ✅ adapter | ✅ | ✅ |
| System prompt / instructions | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ `AGENTS.md` |
| Native settings | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Shared skills | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ `skills.json` |
| Isolated closed-world launch | ✗ | ✗ | ✅ | ✗ | ✗ | ✗ |

Pi, OpenCode, and Agy read the shared `~/.agents/skills` cache directly (Agy via `~/.gemini/config/skills.json`). They do not receive a copied skill tree.

## Repository mapping

| Surface | Source of truth | Destinations |
|---|---|---|
| MCP servers | shared and native registries | harness-native MCP files; Pi uses built-in MCP from `agent/mcp.json`; OpenCode uses `opencode.json` `mcp`; Agy uses `~/.gemini/config/mcp_config.json` + native plugins |
| Hooks | `agents/hooks/registry.yaml` plus native extensions | harness-native hooks, OMP/Pi TypeScript extensions, and OpenCode JavaScript plugins |
| Sub-agents | `agents/registry.yaml` plus native packages | rendered definitions and native agent packages |
| Skills | `skills/` plus `skills/_registry.yaml` | native trees and the shared `~/.agents/skills` cache |
| System prompt | the tilth preamble plus `agents/preamble.md` (`tilth preamble --append`), and native addenda | Claude/Codex prompt files, OpenCode `instructions`, and OMP/Pi addenda |
| Global instructions | `agents/AGENTS.md` | Claude, Codex, Pi, OpenCode, and Agy global context files |
| Modal input | native package registries and settings | OMP `tui.vimMode: true` (native; Insert start, Esc to Normal); Pi `pi-vim` package; Agy `editorMode: vim` |
