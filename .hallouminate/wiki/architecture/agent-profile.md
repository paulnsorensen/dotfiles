# Agent profile retirement

Dotfiles no longer ships Agent Profile (`ap`), its profile library, or its launch shortcuts. Isolated sessions were the last use case, and they were not in use. Maintaining a second set of permissions, MCP declarations, prompts, and tests would duplicate the native configuration. No replacement package or Cheese Flow import is required.

## What to use

- Launch Claude with `cc`, `ccc`, or `ccr`. The ordinary launchers do not select a profile.[^1]
- Edit Claude and Codex defaults in their respective chezmoi data files. Use [[operations/sync-and-chezmoi|the normal sync path]] to deploy them.[^2]
- The old `dots profile` and `dots p` commands are not aliases for sync. In particular, the former global-install shortcut must not apply changes to a machine.[^3]

## Existing machines

Do not remove personal configuration, manifests, or plugin caches as part of this retirement. Old checkouts may contain a private manifest, so the ignore and sync exclusions stay in place.[^4] Claude's native marketplace integration still reads cached Git checkouts from `~/.cache/ap/plugins`. That directory name is not a dependency on a Python package. Neither reader fetches a missing checkout. Clone it by hand; [[cross-harness-plugins]] gives the command.[^5]

[^1]: `zsh/claude.zsh:27`, `bin/dotsclaude:1`.
[^2]: `AGENTS.md:37`, `skills/harness-doctor/SKILL.md:44-46`.
[^3]: `bin/dots:561-566`.
[^4]: `.gitignore:102-105`, `.sync-lib.sh:218-219`.
[^5]: `chezmoi/dot_claude/modify_settings.json:196`, `chezmoi/.chezmoiscripts/run_onchange_after_sync-claude-plugins.sh.tmpl:78`.
