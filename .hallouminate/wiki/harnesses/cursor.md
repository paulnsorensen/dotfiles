# Cursor (retired)

The repo no longer supports Cursor. The operator removed it on 2026-12-11. Homebrew now ships the app as "Grok Build", and the user no longer uses it.

## What was removed

- The `ap` Cursor render target (`agent_profile/renderers/cursor.py`).
- The `cheese-grok` plugin under `cursor/plugins/` and its chezmoi installer (`install-cursor-plugin.sh` and `run_onchange_after_install-cursor-plugins.sh.tmpl`).
- The Cursor backend of the MCP sync in `agents/mcp/{lib,sync}.sh`.
- The `cursor` and `cursor-cli` Homebrew casks.
- The `theme/cursor/` theme file.
- Cursor as a skill-install target.

## What stays

- `/cursor/` stays in `.gitignore` and in `SYNC_SKIP_LIST`. The main checkout can still hold old Cursor runtime data, and sync must not link it into `$HOME`.
- The session-analytics skills still read historical Cursor transcripts. An external package provides that support.
- The Claude skill `skills/grok-codebase/` stays. It was never Cursor-only.

## History

The old design (IDE plugin tree, custom-modes deploy, CLI permission notes) is in Git history before the removal. Read it there before you bring Cursor back.

_Source: Cursor removal PR · Updated: 2026-12-11_
