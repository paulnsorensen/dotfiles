# Codex is chezmoi-authoritative

`~/.codex` converges on `dots sync` from `chezmoi/.chezmoidata/codex.yaml` plus
`chezmoi/private_dot_codex/`, the same regime Claude got in #367. Additions *and*
removals propagate. This closes the freeze that AGENTS.md recorded as "other
harnesses remain frozen pending migration".

## Why the freeze happened

PR #367 (`414e5c8`, 2026-07-02) made chezmoi authoritative for global Claude config
and deleted `run_onchange_after_install-base-profile.sh.tmpl` — the only leg that
rendered Codex — stating the intent as "retire the ap/agent-profile tool from all
live installs". Claude got a chezmoi replacement; Codex got none. The last render
was 2026-07-01 07:20:14, and `hooks.json`, `hooks/*.sh`, and 17 `agents/*.toml`
sat frozen at that instant while 12 commits landed against `agents/registry.yaml`.

Three fossils accumulated, each from a different era:

- **Duplicate hooks.** Era-1's inline `[[hooks.*]]` blocks in `config.toml` (from
  the retired `agents/hooks/sync.sh`) coexisted with Era-2's `hooks.json`. Codex
  merges both sources, so `git-guard`, `sensitive-file-guard`, and
  `session-start-cheese-flair` each fired twice per session.
- **Orphan `Stop` hook** pointing at `jmux-attention.sh`, removed from the repo by
  #398 but pinned by the frozen render.
- **Undead `[mcp_servers.serena]`**, which #512 removed from the repo but
  `install-codex.sh` could never evict — it only ever backfilled *missing* keys.
  It kept littering repos with `.serena/` dirs.

## The split that makes this work

`~/.codex/config.toml` cannot be a plain managed file: the CLI writes its own
runtime state into the same file the repo wants to own.

| Half | Keys | Mechanism |
|---|---|---|
| Repo-authored | `mcp_servers`, root scalars, `sandbox_workspace_write`, `tui.vim_mode_default`, agent concurrency and depth | `modify_private_config.toml` merge; remove obsolete `agents.max_threads` and `tui.input_mode` during migration |
| Codex-CLI runtime state | `projects.*` trust, `hooks.state.*` approval hashes, `marketplaces`, `plugins`, `tui.model_availability_nux` | preserved untouched |

So the merge is **preserve-by-default** — the inverse of
`dot_claude/modify_settings.json`, which wipes unmanaged keys and halts on unknown
ones. Clobbering Codex's state would re-prompt every hook approval and forget every
trusted project. `tui` is deep-merged so `model_availability_nux` survives beside
the declared `vim_mode_default`. Codex 0.177.3 rejects the old `tui.input_mode` in strict mode. Set `tui.vim_mode_default = true` both here and in isolated `ap` profiles to start the composer in Vim normal mode.[^vim-startup]

[^vim-startup]: [Codex configuration reference](https://developers.openai.com/codex/config-reference), `codex app-server --strict-config --print-startup-config` (verified 2026-12-11).
    Isolated render: `agent-profile/agent_profile/overlay.py:419` and `agent-profile/tests/test_overlay.py:1116-1120`.

`mcp_servers` is the single exception: **replaced wholesale**, so deleting a server
from the registry evicts it from the live file. That is the serena fix.

GitHub connector tools can remain available without a `[mcp_servers.github]`
entry. Codex controls connectors through `apps.<id>.enabled`, separately from
standalone MCP servers.[^github-app] Disable only GitHub in `codex.config.apps`
to preserve other connectors. The recursive merge deploys that setting without
changing MCP membership or plugin state.[^github-source]

[^github-app]: [Official OpenAI configuration reference](https://learn.chatgpt.com/docs/config-file/config-reference) (`apps.<id>.enabled`)
[^github-source]: chezmoi/.chezmoidata/codex.yaml; chezmoi/private_dot_codex/modify_private_config.toml:69-97

The merge also removes only legacy `[[hooks.<event>]]` entries whose first command
points to a Codex-harnessed hook basename in `agents/hooks/registry.yaml`; it keeps
`hooks.state` trust hashes and user-authored hook blocks.[^1]

Everything else (`exact_agents`, `exact_hooks`, `exact_lib`, `exact_reference`) is
an `exact_` tree, so apply deletes what the registry no longer selects — verified
by the stale `lib/tool-reroute.js` and `lib/reroute/` disappearing on first sync.

## Gotchas worth remembering

- **Milknado startup.** Global Codex runs Milknado from Git with `uvx --python 3.13`.[^milknado]
  Without the pin, `uvx` can select CPython 3.15. OR-Tools 9.15.6755 has no matching wheel, so startup stops before MCP initialization.[^ortools]
- **chezmoi attribute order**: `modify_private_config.toml`, *not*
  `private_modify_config.toml`. With the attributes reversed chezmoi silently stops
  recognising the file as a modify script — `chezmoi managed` drops
  `.codex/config.toml` entirely and nothing warns you.
- **`private_` is required** on both the dir and the script, or apply relaxes
  `~/.codex` from `700` to `775` and `config.toml` from `600` to `664`. That file
  sits beside `auth.json`.
- **Absolute hook commands.** Codex runs hook commands from the session cwd, so
  `hooks.json` bakes absolute paths. Keeping the per-event ordering stable
  (`git-guard` at index 0, `sensitive-file-guard` at 1) preserves the existing
  `hooks.state` trust hashes, so a migration causes no re-approval storm.
- **No `env` blocks in `codex.yaml`.** Codex is terminal-launched and its MCP
  children inherit the exported shell env, so neither a secret nor a `${VAR}`
  placeholder is written to disk — see [[mcp-secret-handling]].
- **`yq` writes TOML** (v4.53.3) and round-trips quoted keys containing dots,
  colons, and slashes; it also hoists root scalars above table headers, so JSON key
  order cannot produce invalid TOML. It does not preserve comments.
- **`tool-reroute` covers Codex.** It was Claude-only from `5f78a0f` until the
  Tilth-only file-tool change. Codex now receives it, and it denies `apply_patch`
  and shell file reads in favor of Tilth. See [[cross-harness-guards]].

## `agent_is_read_only` was inverted for tilth writers

`agent_profile/shared.py` used to classify an agent as read-only if it denied any built-in writer, even when it kept `mcp__tilth__tilth_write`. That would give writers such as `coder` conflicting instructions.

The classifier checks whether the registry excludes every entry in `_WRITE_TOOLS`. Both renderers give these roles, including `ghostbuster` and `nih-scanner`, an explicit no-edit instruction. They retain `sandbox_mode = "read-only"` as a compatibility hint.[^2] This is not an enforcement boundary. [Codex inherits the parent sandbox](https://learn.chatgpt.com/docs/agent-configuration/subagents), so use a restricted parent to enforce a read-only review.

## Scope

The legacy `~/.codex/skills` mirror is now evicted wholesale on every `dots
sync`. The current `skills` CLI installs the codex agent into the shared
`~/.agents/skills`, so that root only held frozen copies that Codex still read —
mixing old and new skill instructions (age v0.5.3 / ten dimensions, cook with
`cheez-write`, retired ultracook). `chezmoi/lib/install-external.sh`
(`evict_legacy_codex_skills`) removes the whole tree; `tests/skills-external.bats`
covers it. This supersedes the earlier decision to leave it frozen.

Still deliberately excluded: `rules/` (generated by `ap` from permission data).
Copilot global settings remain disconnected from automatic writes.

*Source: Codex 0.177.3, the two Codex renderers and merge tests · Updated: 2026-12-11 · Supersedes: the per-agent sandbox enforcement assumption*

See also [[codex-first-class-review]], [[../harnesses/codex-hooks-schema]],
[[../operations/sync-and-chezmoi]], [[config-drift]].

[^1]: chezmoi/private_dot_codex/modify_private_config.toml; agents/hooks/registry.yaml
[^2]: `agents/registry.yaml`; `agent-profile/agent_profile/shared.py:63-108`.
    Isolated render: `agent-profile/agent_profile/renderers/codex.py:154-161` and `agent-profile/tests/test_renderer_agents.py:257-265,287-297`.
    Global render: `.sync-lib.sh:835-843` and `tests/sync-codex-sources.bats:362-373`.
[^milknado]: `chezmoi/.chezmoidata/codex.yaml:83-85`.
[^ortools]: [OR-Tools 9.15.6755 release files](https://pypi.org/project/ortools/9.15.6755/#files).
