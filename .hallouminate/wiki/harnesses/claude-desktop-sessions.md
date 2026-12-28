# Claude Desktop session starts

The Code tab of the Claude desktop app starts sessions through its own `ccd_session` MCP server. Terminal launchers (`ccw`, `claude --worktree`) do not apply there. The `/wt` skill (formerly `worktree-session`) routes Desktop through `skills/wt/references/claude-desktop.md`. Researched on 2026-11-21.

## Decision

- Route order in `/wt`: T3 tools first, then Desktop `ccd_session` tools, then native and CLI launchers.
- Desktop sessions never fall back to a terminal launcher. The Desktop sidebar and cross-session tools do not see terminal, T3, or cloud sessions, so a substitute session becomes invisible to Desktop.
- The skill reads the live `start_session` schema before each call. The live schema wins over the skill text.
- **New work starts a child session (2026-12-28).** `EnterWorktree` moves the current session, so it is only for a requested move or resumption. Before this rule, 5 of 10 new-work runs in the app moved the current session instead of starting a child. All 5 came from a plain checkout.
- **The child normally starts fresh (2026-12-28).** The operator prefers an updated wheypoint to a true fork. A fork remains for a task that leans on the conversation, when no useful handoff exists and the parent is in a worktree.
- **The child corrects its own base (2026-12-28).** The app selects the starting commit. The child resets its new, clean worktree to the requested base instead of reporting blocked.

## Gotchas

- **`spawn_task` is gone.** Since about 2026-10-15, `start_session` replaces `spawn_task` when side sessions are on ([#102449](https://github.com/anthropics/claude-code/issues/102449), [#104205](https://github.com/anthropics/claude-code/issues/104205)).
- **Initiation values.** `user_asked` starts a session at once. `own_initiative` and `offer` post a proposal card that the user must click. `/wt` uses `user_asked`, because a `/wt` request or the standing `/wt` rule is the user's request.
- **Only a fresh start takes a place.** `use_worktree`, `cwd`, `source_branch`, and `branch_name` work with `context:"fresh"` only. The app refuses a fork that has a place field such as `branch_name`; three past forks failed this way.
- **A fork isolates only from a worktree session.** There it gets a new worktree at the parent's branch tip. From a plain checkout, a fork shares the project folder.
- **Unattended sessions cannot start sessions.** Scheduled and remotely dispatched sessions get a refusal for every initiation value. Remote Control can also refuse `user_asked`. The refusal follows the session origin, not user presence ([#102449](https://github.com/anthropics/claude-code/issues/102449), [#108687](https://github.com/anthropics/claude-code/issues/108687)).
- **No model or effort on cards.** `spawn_task` had no model or effort field. The user sets these under the card's **Options** ([#107160](https://github.com/anthropics/claude-code/issues/107160)).
- **Worktree location.** Desktop stores worktrees under `<project-root>/.claude/worktrees/` unless **Settings > Code** sets another location.
- **Desktop is macOS and Windows only.** It does not run on Linux, so these routes do not apply to the Linux T3 host.

## Related

- [[harnesses/claude]]
- [[architecture/t3-code-launch]]
