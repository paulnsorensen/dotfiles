---
applyTo: "{claude,skills}/**"
---

## Claude Code Configuration

This directory contains Claude Code configuration: agents, hooks, MCP servers, plugins, and settings. Skill sources live in `skills/` at the repo root.

### File Types

- `skills/*/SKILL.md` — Skill definitions with YAML frontmatter (name, allowed-tools, model, description)
- `agents/agent_definitions/*.md` — Agent bodies (instruction-only Markdown; metadata lives in `agents/registry.yaml`)
- `claude/hooks/*.js` — Pre-tool hooks (JavaScript, `module.exports` pattern)
- `claude/hooks/*.sh` — Lifecycle hooks (shell, runs at session events)
- `agents/mcp/registry.yaml` — MCP servers for the `ap` base profile
- `claude/plugins/registry.yaml` — Plugin registry
- `claude/settings.json` — Permissions, environment, hooks, enabled plugins

### Code Intelligence Tool Division

Two complementary tools — changes must respect their boundaries:

| Tool | Domain | Skill |
|---|---|---|
| ast-grep (`ast-grep`; `sg` is a deprecated alias) | Structural pattern matching (code shapes) | trace |
| LSP plugins | Type inference, diagnostics, symbol lookup, cross-refs | lsp |

Do not attribute one tool's capabilities to another in descriptions or docs.

### Conventions

- Skills define their own `allowed-tools` — do not add tool permissions to `settings.json` for skill-gated tools
- Agent `skills:` arrays reference skill names, not tool names
- Hook filenames match their purpose: `block-*.js` for pre-tool enforcement, `post-*.sh`/`pre-*.sh` for lifecycle
- Edit global Claude MCP servers in `chezmoi/.chezmoidata/claude.yaml` and run `dots sync`. Do not edit the live JSON.
- All config syncs to `~/.claude/` via `dots sync` — the pre-commit hook verifies this
