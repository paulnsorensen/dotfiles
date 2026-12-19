# Codex equivalents of Claude Code controls

Codex has a documented equivalent for most of the controls in Anthropic's post "Rethinking Claude Code best practices", and a gap for three of them. This page maps each Claude Code control to its Codex equivalent and records what this repo applies. The source page for the post is [[sources/rethinking-claude-code-best-practices]]. The research ran on 2026-12-19 against codex-cli 0.179.0. No row was exercised in a live Codex session, so treat each row as a documentation claim.

## Where the two tools differ

Two differences between Codex and Claude Code change how a rule must be written.

- A Codex `allow` rule runs the command outside the sandbox. An allow rule is thus a larger grant in Codex than in Claude Code.[^rules]
- Codex keeps variables that hold tokens in the environment of child commands, unless `shell_environment_policy` removes them.[^config]

Codex has no documented equivalent for three Claude Code controls: a stable file-read deny rule, a list of trusted repositories and domains for the approval reviewer, and a setting that refuses to start when the sandbox is not available.

## Control map

Each row gives the Claude Code control from the post, the Codex equivalent, and the state of this repo.

| Claude Code control | Codex equivalent | This repo |
|---|---|---|
| Auto mode classifier | `approvals_reviewer = "auto_review"` with `approval_policy = "on-request"`. A reviewer agent decides approval requests.[^auto-review] | Set in `chezmoi/.chezmoidata/codex.yaml`. |
| `autoMode` trust lists | `[auto_review] policy` replaces the whole reviewer policy text. There is no list of trusted repositories or domains.[^auto-review] | Not set. |
| Allow, ask, and deny rules | `prefix_rule(pattern, decision)` in a `rules/*.rules` file, with `allow`, `prompt`, or `forbidden`. The strictest decision wins.[^rules] | `forbidden` rules for `sudo`, `bws`, and `security`. See [[harness-permissions]]. |
| Audit of old allow rules | `codex execpolicy check --rules <file> -- <command>`. There is no list command.[^rules] | No `~/.codex/rules/default.rules` existed on the checked machine. |
| `Read` deny rules for secrets | Beta permission profiles only: `[permissions.<name>.filesystem]` with a `deny` entry. A profile cannot be combined with `sandbox_mode`.[^permissions] | Not used. The cross-harness sensitive-file guard covers Codex. See [[cross-harness-guards]]. |
| Sandbox | `sandbox_mode`, on by default, plus `[sandbox_workspace_write]`.[^approvals] | `workspace-write` with network access on. |
| `sandbox.failIfUnavailable` | No equivalent found in the config reference or the sandbox pages. | Not available. |
| `sandbox.credentials.envVars` | `shell_environment_policy.ignore_default_excludes = false` removes names that contain `KEY`, `SECRET`, or `TOKEN`.[^config] | Not set. The operator decides. See [[harness-permissions]]. |
| Stop hook | A `Stop` hook. Exit code 2 with a message on stderr makes the agent continue. The input has `stop_hook_active`.[^hooks] | No check-running Stop hook in either harness. |
| `REVIEW.md` | A `## Code Review Rules` section in the nearest `AGENTS.md`.[^github] | The root `AGENTS.md` section points to `REVIEW.md`. |
| Fresh reviewer | `/review`, `codex review`, and automatic review on GitHub.[^github] | The operator turns on automatic review in the Codex settings. |
| Cloud session environment | A Codex Cloud environment, set in the web UI: setup script, internet access with a domain allow-list, and secrets.[^cloud] | Not configured. The repo cannot set it. |
| Effort in place of "think hard" | `model_reasoning_effort`.[^config] | Set to `high`. Agent files set their own value. |
| `/doctor prompt-audit` | No equivalent found. | Not available. |

## Open questions

Three questions about Codex behavior stayed open after the research.

- Does a `prompt` rule decision go to the automatic reviewer or to the user when `approvals_reviewer = "auto_review"`? This repo adds no `prompt` rule until a live session answers it.
- Should this setup move from `sandbox_mode` to a beta permission profile to get file-read deny rules?
- Does a Codex Cloud container load `.codex/` rules and hooks from the repository, or only `AGENTS.md`?

[^rules]: <https://developers.openai.com/codex/rules> (fetched 2026-12-19).
[^config]: <https://developers.openai.com/codex/config-reference> (fetched 2026-12-19).
[^auto-review]: <https://developers.openai.com/codex/sandboxing/auto-review> (fetched 2026-12-19).
[^permissions]: <https://developers.openai.com/codex/permissions> (fetched 2026-12-19).
[^approvals]: <https://developers.openai.com/codex/agent-approvals-security> (fetched 2026-12-19).
[^hooks]: <https://developers.openai.com/codex/hooks> (fetched 2026-12-19).
[^github]: <https://developers.openai.com/codex/integrations/github> (fetched 2026-12-19).
[^cloud]: <https://developers.openai.com/codex/cloud/environments> (fetched 2026-12-19).

*Source: OpenAI Codex documentation, fetched 2026-12-19 · Updated: 2026-12-19 · Supersedes: none*
