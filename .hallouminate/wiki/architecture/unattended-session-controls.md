# Unattended session controls

This page maps each control that replaces the human in a long, unattended agent session to what this repo has. The control list comes from Anthropic's post "Rethinking Claude Code best practices", recorded in [[sources/rethinking-claude-code-best-practices]]. The repo state is an audit from 2026-12-19.

Approval and deny rules have their own pages: [[architecture/auto-mode-allow-rules]], [[architecture/harness-permissions]], and [[architecture/cross-harness-guards]]. Instruction files are in [[architecture/global-agents-doc]].

## Claude Code sandbox settings

The Claude Code Bash sandbox limits which files a shell command can read, which folders it can write, and which hosts it can reach. The operating system enforces the limits for every program that the command starts. The post recommends `sandbox.enabled: true`, `autoAllowBashIfSandboxed: false`, `allowUnsandboxedCommands: false`, `failIfUnavailable: true`, and one `credentials.envVars` deny entry for each token in the shell.

Three parts of a Claude session run outside the sandbox: Claude's own file tools, MCP servers, and hooks. Commands in `sandbox.excludedCommands` also run outside it. The post calls the sandbox a control for mistakes, not a security boundary.

State in this repo:

- `chezmoi/lib/claude-settings-authoritative.json` sets `sandbox.enabled: false`. The value dates from the first repo-authoritative settings file, and no page records a decision for it.
- The same file already carries a host allow-list, a write allow-list, and `excludedCommands: ["gh *"]`. These apply only when the sandbox is on.
- The sandbox works on the Linux devbox. A session on 2026-12-19 ran every Bash command in the sandbox with this repo's write list. Neither the user settings nor the managed settings turn the sandbox on, so the session launcher did. Commits, the Bats suites, and the wiki tools worked in that session.
- Strict mode (`allowUnsandboxedCommands: false`) is not set, and it must stay unset for this workflow. The sandbox makes `.git/worktrees` read-only, so `git worktree add` needs a retry outside the sandbox. `dots sync` writes to many paths under the home directory and needs the same retry.
- With the sandbox on, the operating system enforces the `Read(**/secrets.*)` deny rule. It hides two tracked files from sandboxed commands: `secrets/secrets.env.tmpl` and `.agents/skills/chezmoi/references/secrets.md`. Git then reports them as changed, the prek commit hook cannot save them, and `git commit` fails inside the sandbox. A retry outside the sandbox works.
- The agent shell exports no token today, because `zsh/core.zsh` and `bin/cc-env-exec` remove the token names. Thus the settings need no `credentials.envVars` entry.
- `sandbox.failIfUnavailable` is not set. It applies only when the sandbox is on.
- Codex runs with `sandbox_mode: workspace-write` and network access on. See [[architecture/chezmoi-authoritative-codex]].

The sandbox stays off for terminal sessions until the operator decides. Turning it on in the repo changes every session on every machine, on macOS and on Linux.

## Claude Code cloud session environment

A Claude Code cloud session runs on Anthropic's machine with a fresh clone of one branch. Local `.env` files, SSH keys, and `~/.claude/settings.json` are not there. The cloud environment has four settings: network access, a setup script, environment variables, and network secrets.

What carries over to a cloud session from the repo: the root `CLAUDE.md`, repo skills, and the repo's own `.claude/settings.json` deny rules and hooks when the session has one repo. What does not carry over from user settings: the `autoMode` trust lists, user-level deny rules, and user-level hooks.

State in this repo:

- `.gitignore` ignores `.claude/*` except the `chezmoi` skill. The repo tracks no project `.claude/settings.json`. Thus a cloud session on this repo loads `AGENTS.md` and no deny rule or hook. The guards in [[architecture/cross-harness-guards]] deploy to the user's home, so they are also absent.
- The controls that remain for a cloud session are the GitHub ruleset and CI.
- No page records cloud sessions on this repo. The checks need a machine with the full toolchain and a home directory to deploy to.

## Acceptance tests and a verify skill before code changes

A long session needs checks that pass or fail, because several different results can all look reasonable. The post says to write acceptance tests before any code change, to stop Claude from editing them with an `Edit` deny rule on the test folder, and to describe how to really run the project in a `verify` skill.

State in this repo:

- `agents/AGENTS.md` requires an acceptance check that rejects the current broken behavior before an edit, and a run against the final artifact before a completion claim.
- The root `AGENTS.md` lists the required gates, with the exact commands. This is the content that a `verify` skill would hold, so the repo has no such skill.
- No deny rule protects the tests. `tests/` holds the Bats suites, and an agent can edit them. On 2026-12-19 no `REVIEW.md` rule named a weakened test as a failure, because the repo had no `REVIEW.md`.

## Stop hook exit codes

A Claude Code Stop hook is the deterministic check at the end of a turn. Exit code 0 lets Claude stop. Exit code 2 makes Claude read the hook's stderr and continue. Any other exit code means that the hook is broken, and Claude stops. Empty stdout together with "No such file" on stderr reads as a missing script, so exit code 2 does not block in that case. The post's example hook runs the repo check only when `CLAUDE_CODE_REMOTE` is `true`, and gives up after three tries.

State in this repo:

- `agents/hooks/registry.yaml` registers two Stop hooks for Claude: a notification hook and `commit-hallouminate-reminder`. Neither runs the checks.
- The repo has no check-running Stop hook. A local hook would run `just check` outside the sandbox at every stop, and the repo records no cloud sessions.
- Codex has the same Stop event. Its hook continues the agent with exit code 2, or with exit code 0 and `{"decision":"block","reason":"..."}` on stdout. The script must read `stop_hook_active` to avoid a loop.

## CI and CODEOWNERS protect checks from agent edits

CI is the one check that every session meets, however the session was set up. The post says to list every file that decides what passes in `CODEOWNERS`, and to require a pull request, the CI job by name, resolved conversations, and an up-to-date branch. A skipped required job counts as passed on GitHub, so the required job has no condition.

State in this repo:

- The ruleset "Default" requires a pull request, squash merges, and seven named checks. It requires zero approvals. It does not require resolved conversations, an up-to-date branch, or a code-owner review.
- `.github/workflows/test.yml` runs `just lint`, the sharded `just test`, and `just smoke` on every pull request that targets `main`. The aggregate `test` job uses `if: always()`, so a skipped shard does not pass it.
- `.github/CODEOWNERS` lists the files that decide what passes: CI and bot configuration, the check runners and tests, the guards and permission sources, and the secret templates. The repo owner is the one owner. The file was added on 2026-12-19.
- `CODEOWNERS` only requests a review. The ruleset does not require a code-owner review, and a solo maintainer cannot approve their own pull request, so the file does not block a merge.
- Auto-merge is on for Dependabot and Renovate updates.
- Ruleset changes are GitHub settings. The operator makes them.

## REVIEW.md for Claude code review, and why it caps nits

`REVIEW.md` caps nits at five because the agent that fixes a pull request acts on every nit, and an uncapped review can run for many rounds. A different session reviews every pull request before the author's session fixes it. The post says a short `REVIEW.md` tells the reviewer what failure means in the repo, asks for a file and a line as evidence, and skips what CI checks. Claude Code Review and `/code-review` read `REVIEW.md` from the default branch.

State in this repo:

- CodeRabbit and Devin Review comment on pull requests from people. Neither is a required check. `.coderabbit.yaml` configures CodeRabbit.
- `REVIEW.md` at the repo root holds the review rules since 2026-12-19: what failure means in this repo, the evidence rule, what CI already checks, and the cap of five nits. `/code-review` reads it from the default branch.
- No Claude reviewer runs on GitHub. The operator installs one.
- Codex reads review rules from a `## Code Review Rules` section in the nearest `AGENTS.md`. The root `AGENTS.md` has that section, and it points to `REVIEW.md` so that the rules have one source.

## Claude Code Projects coordinator and cloud threads

A Claude Code Project has a coordinator session that starts one thread for each task, in the cloud by default. A Project cloud thread loads the root `CLAUDE.md` and usually the repo skills. It does not load the repo's deny rules or hooks. Thus Project instructions state what done means and what is off limits, and CI catches the rest.

State in this repo: no page records a Project for this repo. The local equivalents are the saved workflows in [[architecture/saved-workflows]] and the fan-out rules in [[architecture/fanout-fanin-discipline]].

_Source: [[sources/rethinking-claude-code-best-practices]] · Updated: 2026-12-19 · Supersedes: none_
