# Claude Code

Anthropic's CLI and the primary harness. Docs: <https://code.claude.com/docs>.

Chezmoi deploys Claude assets to `~/.claude/`. See [[operations/claude-dotfiles-ownership]] for managed settings and runtime state.

## Capabilities, docs, and repo wiring

| Capability | Official doc | This repo |
|---|---|---|
| Hooks | <https://code.claude.com/docs/en/hooks> | `chezmoi/.chezmoidata/claude.yaml` selects the hooks that go into `settings.json`. |
| Sub-agents | [sub-agents](https://code.claude.com/docs/en/sub-agents) · [frontmatter fields](https://code.claude.com/docs/en/sub-agents#supported-frontmatter-fields) | `agents/registry.yaml` and `agents/agent_definitions/` supply user-scoped files in `~/.claude/agents/`. |
| MCP | [mcp](https://code.claude.com/docs/en/mcp) · per-tool globs: [settings](https://code.claude.com/docs/en/settings#available-settings) | `chezmoi/.chezmoidata/claude.yaml` selects the servers. The installer reconciles the entries it owns. See the Settings reference for per-tool `mcp__server__tool` permission globs. |
| System prompt | [CLI flags](https://code.claude.com/docs/en/cli-reference#system-prompt-flags) · [memory cascade](https://code.claude.com/docs/en/memory) | The tilth preamble plus `agents/preamble.md` (`tilth preamble --append`) injected via `--system-prompt-file` by `bin/dotsclaude`, which the `cc`/`ccc`/`ccr` wrappers (`zsh/claude.zsh`) run. `agents/AGENTS.md` → `~/.claude/CLAUDE.md` (user cascade: managed → user → project → local, loads on top). Two docs: the `--system-prompt[-file]` / `--append-system-prompt[-file]` flags live in the CLI reference; the CLAUDE.md/AGENTS.md load order lives in the memory page. |
| Settings / config | [settings](https://code.claude.com/docs/en/settings#available-settings) | Chezmoi's `modify_settings.json` composes `~/.claude/settings.json` from the authoritative settings and registry overlays. See [[operations/claude-dotfiles-ownership]]. |
| Skills | [skills](https://code.claude.com/docs/en/skills#frontmatter-reference) | `skills/` (local, copied) + `_registry.yaml` (external, `npx skills add`) → `~/.claude/skills/`. |

## System prompt replacement

Only a launch flag replaces Claude's system prompt. `--system-prompt-file` (set by `bin/dotsclaude`; the `cc` wrappers run it inside their tmux wrap) swaps the default text for the tilth preamble followed by `agents/preamble.md` (`tilth preamble --append`; see [[../architecture/t3-code-launch]]); `--append-system-prompt-file` adds after it. No `settings.json` key does either. A plain `claude` launch, such as a mise shim behind a launcher, therefore sends Anthropic's default prompt. Codex and OpenCode differ: their global config files carry the override (see [[../architecture/t3-code-launch]]).

**Why an output style is not a substitute:** a custom output style looks like a settings-level route, but it never enters the system prompt. Claude Code 2.1.302 delivers the style as an `output_style_instructions` attachment, rendered as a `<system-reminder>` that starts `# Output Style: <name>` inside the first user message. The system blocks stay byte-identical to the default, and `keep-coding-instructions: false` removed nothing from them. So a style only appends, from a lower-authority position.

Verified on 2026-10-18 with a sentinel style in `.claude/output-styles/`, selected by `--settings` and by project `settings.json`, in `-p` and in T3's stream-json mode. Read the result from the session transcript: `api-request-shape` holds the sent system blocks, and the `attachment` entries hold the reminder.

## Quirks

- Docs host is `code.claude.com/docs`, not `docs.claude.com` (that's the API/Agent-SDK surface).
- Agents render **shared-only** to `.claude/agents/<n>.md` (user-scoped, priority 4) — the renderer no longer writes a plugin-scoped (priority 5) copy. Writing both produced duplicate `global:<agent>` entries in Claude's roster (the plugin namespace) for zero benefit, since the user-scoped file already wins precedence and is the cross-harness surface. Body-less agents therefore emit no Claude file (the shared writer is body-guarded); every real registry agent has a `body_path`, so none are dropped.
- `worktree-guard.js` and other pre-tool hooks are Claude-specific (`claude/hooks/`), separate from the harness-agnostic `agents/hooks/` registry.
- Skills with `context: fork` run in the **background by default** (since `2.1.218`); `background: false` in frontmatter forces the invoking turn to wait. `test-sandbox` sets `background: false` because its result is the answer to the turn. The long Opus audits (`nih-audit`, `ghostbuster`) and the TUI skills keep the background default. The nested-subagent depth budget is 3 (since `2.1.219`) and the concurrent-subagent cap is 20 (`CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS`). Whether a backgrounded fork consumes one depth level before its own `Agent` calls is unconfirmed; run `nih-audit` or `ghostbuster` once to check before relying on depth-2 nesting inside them.
- **Linux sandbox uses apt `bwrap`, never brew (2026-10-22)**: Ubuntu sets `kernel.apparmor_restrict_unprivileged_userns = 1`. `/etc/apparmor.d/bwrap-userns-restrict` exempts only the path `/usr/bin/bwrap`. A brew `bwrap` comes earlier on PATH than `/usr/bin` and fails with `setting up uid map: Permission denied`. PR #1412 added brew `bubblewrap` to `packages/packages.yaml`, and a later change removed it. Keep `bwrap` from the apt `bubblewrap` package.
