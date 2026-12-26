# Auto Mode Allow Rules

Claude auto mode drops broad allow rules that can run arbitrary code. Narrow subcommand rules stay in effect and skip the classifier call. Codex keeps its broad prefix rules, so it does not need the narrow set.

_Source: session-analytics mining, 2026-10-14 · Docs: code.claude.com/docs/en/permission-modes ("How the classifier evaluates actions") and code.claude.com/docs/en/permissions._

## Why narrow rules exist next to broad ones

- The docs say that auto mode drops blanket `Bash(*)`, wildcard interpreters such as `Bash(python*)`, package-manager run commands, and `Agent` rules.
- Session logs show that the classifier reviewed `gh stack --help`, `gh pr merge`, `git rebase`, `node tests/...`, and `just check | grep`. The broad `gh:*`, `git:*`, `node:*`, and `just:*` rules match each of these commands. Thus auto mode does not apply those broad rules.
- Each classifier review is one inference call. `chezmoi/.chezmoidata/claude.yaml` therefore adds narrow rules for frequent routine calls: `gh pr|issue|run|repo` reads and edits, `gh stack` (not `merge`), `git add|commit|fetch|switch|worktree add`, `just <recipe>`, `node --test`, and `uv run pytest|ruff|basedpyright|mypy`.
- Merge, push, `gh api`, and inline interpreters stay with the classifier on purpose.
- Read-only builtins (`ls`, `cat`, `grep`, `head`, `git diff`, `git status`, `git log`) never reach the classifier. They need no rules.

## Why `rm -rf` is not denied

- A deny rule matches each part of a compound command. Thus `Bash(rm -rf:*)` blocked every `rm -rf /tmp/x && mkdir ... && git init ...` scratch setup. That was 207 denials in 45 days, which is almost all of the prompt denials.
- Precedence is deny, then ask, then allow. An `ask` for `rm -rf:*` would also override a narrower allow. So the coarse rule is gone, not moved to `ask`.
- Claude: `Bash(rm -rf /tmp/*)` is allowed. Exact `deny` rules block `rm -rf /`, `rm -rf / ...`, `rm -rf ~`, and `rm -rf ~/`. A wildcard deny such as `/*` would also match `/tmp`. The `ask` rules catch `..` traversal and the `/home/*`, `/Users/*`, and `~*` targets. The classifier reviews all other targets. It runs `git status` before `rm -rf`, and the built-in critical-path protection still applies.
- Codex uses the native `workspace-write` sandbox and approval settings. See [[chezmoi-authoritative-codex]].
- `Bash(sudo:*)` stays denied in every harness.

## An allow rule skips the auto mode classifier

Anthropic's post "Rethinking Claude Code best practices" says that Claude Code resolves a narrow allow rule before the auto mode classifier runs. The classifier never reviews a matching command. The post's example is `Bash(git push *)`, which also matches `git push --force`. The source page is [[sources/rethinking-claude-code-best-practices]].

- Each narrow rule in `chezmoi/.chezmoidata/claude.yaml` needs one check: can an argument make the command impossible to undo, or turn off a check?
- Audit on 2026-12-19: `Bash(git commit:*)` also matches `git commit --no-verify`, which skips the prek hooks without review. An `ask` rule wins over an allow rule. Thus `claude.yaml` has the `ask` rules `Bash(git commit *--no-verify*)` and `Bash(git push *--no-verify*)`, and the user decides each hook bypass. The short form `-n` is not matched.
- The `cat`, `head`, and `tail` rules let a read of any file run without review. A `Read` deny rule also covers these commands when they name the file. Thus each credential file needs a `Read` deny rule. `claude.yaml` has them for the token stores in the home directory; see [[cross-harness-guards]].
- `autoMode.classifyAllShell: true` in the user's own settings sends every shell command to the classifier and suspends the Bash allow rules. This repo does not set it, because the narrow rules exist to save classifier calls.
- The classifier asks the user after three blocks in a row or twenty blocks in total.

## The autoMode block is machine-local

The `autoMode` block in `~/.claude/settings.json` tells the auto mode classifier what to trust. It has four lists in plain words: `environment`, `allow`, `soft_deny`, and `hard_deny`.

- Each list keeps the entry `"$defaults"`. Without it, the list replaces Anthropic's built-in rules.
- Claude Code does not read the block from a repo, and the block does not go to a cloud session.
- `chezmoi/lib/claude-settings-ignore.txt` lists `autoMode`. Thus `chezmoi apply` keeps the live block, and the repo does not own it. The repo is public, and the trusted-environment list names private infrastructure. Do not move the block into the repo.
- `/auto-mode-setup` drafts the block. `claude auto-mode defaults` prints the built-in rules, `claude auto-mode config` prints the effective rules, and `claude auto-mode critique` names ambiguous or redundant rules. `/permissions` lists recent blocks.

_Source: [[sources/rethinking-claude-code-best-practices]] · Updated: 2026-12-19 · Supersedes: none_

## Gotchas

- `chezmoi/.chezmoidata/claude.yaml` expands `${HOME}` at render time. A rule cannot match a literal `$HOME` in a command.
- A Codex `prefix_rule` matches the argv prefix only. A path glob such as `/tmp/*` is not possible.
- Codex escalations with a leading env assignment (`UV_CACHE_DIR=... uv ...`) do not match any prefix rule.

See also [[architecture/harness-permissions]] · [[architecture/cross-harness-guards]]
