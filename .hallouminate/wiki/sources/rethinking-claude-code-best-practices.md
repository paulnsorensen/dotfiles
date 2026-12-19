# Rethinking Claude Code best practices

Anthropic's Claude Code playbook post by Lydia Hallie, published 2026-12-16 and fetched 2026-12-19, supports one claim: the jobs a human did in the loop (steering, approving, saying no, checking, starting sessions) now belong to the model, the harness, and the environment.
Canonical source: [Rethinking Claude Code best practices](https://claude.dev/blog/rethinking-claude-code-best-practices/)

## Thesis: each human-in-the-loop job has a new owner

The post says that long unattended Claude Code sessions need a replacement for each job the human did.

| Job | New owner |
|---|---|
| Steering | The model |
| Approving | Auto mode |
| Saying no | Deny rules and the environment |
| Checking | Tests, hooks, CI, and a fresh reviewer |
| Starting sessions | The human, or a main session |

A control that depends on a model is not a guarantee. Deny rules, the sandbox, hooks, and CI are the deterministic controls.

## Steering: remove instructions the model no longer needs

The post says that instruction files written for older models can now work against the model. Its example is `IMPORTANT: always use the auth helper`, which makes a newer model use the helper where nobody wanted it.

Remove these from `CLAUDE.md`:

- Descriptions of the code, such as a folder tour. Claude reads the code, and the description goes out of date.
- "Think hard" or "be thorough". The effort level sets that.
- `IMPORTANT` and `MUST` in all caps. Keep the rule as a normal sentence.
- Step-by-step instructions. A real procedure, such as a release, belongs in a skill.
- Fixes for a mistake from months ago. That was probably a different model.
- Anything a tool can check, such as formatting. Use a linter or a hook.

Keep only what Claude cannot see in the code, such as a service that still uses a legacy source, or the exact test command.
A kept rule states its reason: "use the auth helper in API routes, because it refreshes expired tokens" also says where the helper is not needed.

A "never" or "always" in `CLAUDE.md` is still up to the model. A rule that cannot be broken becomes a deny rule, a hook, or a CI check. Keep one plain sentence in `CLAUDE.md` too, because auto mode and Project threads read it.

`/doctor prompt-audit` checks `CLAUDE.md` and skills against the running model and changes nothing until told. Run it again after each model change. `/context` shows how much space the instruction files take.

## Approving: auto mode and its limits

The post says auto mode has been the default permission mode since August 2026. A classifier, which is a second model, reviews almost every action that is not a read or an edit of project files.

- It allows commands such as tests and installs of dependencies already in the lock file. It blocks a force push or `git reset --hard` that nobody asked for.
- After three blocks in a row, or twenty in total, it asks the user.
- In Anthropic's study, 1,053 paid testers each met one planted dangerous command. About 14% of people caught it. Auto mode blocked 89%. The numbers compare catch rates. They do not show how often such a command occurs.
- Auto mode lowers risk and does not remove it. It reviews what Claude wants to do, so it does not make an untrusted repo or package safer.

Old allow rules skip the classifier. Auto mode ignores the broad ones, such as `Bash(*)` and `Bash(python*)`. Specific rules still count: `Bash(git push *)` also matches `git push --force`, which then runs without review.
`autoMode.classifyAllShell: true` in the user's own file sends every shell command to the classifier anyway.

The `autoMode` block in `~/.claude/settings.json` tells the classifier what to trust, in plain words:

- `environment`: trusted repos, buckets, and domains. By default auto mode trusts only the launch folder and the remotes of that repo.
- `allow`: actions that are fine.
- `soft_deny`: actions to block unless the user asks for them.
- `hard_deny`: actions to block even when the user asks.

Each list keeps the entry `"$defaults"`, or the list replaces Anthropic's rules. The block is not read from the repo and does not go to a cloud session.
`/auto-mode-setup` drafts the block. `claude auto-mode defaults` prints the built-in rules. `claude auto-mode critique` names ambiguous or redundant rules. `/permissions` lists recent blocks.

`Bash(git push *)` in `permissions.ask` keeps pushes with the human. It belongs in the user's own file, because a cloud session would wait on it. `claude -p` needs `--permission-mode auto`.

## Saying no: deny rules for what cannot be undone

The post says Claude Code checks a deny rule before the classifier, and the classifier never sees a matching call.

The test for a rule is one question: if Claude gets this wrong once, can it be taken back? Wrong code can be reverted, so the model owns it. Discarded uncommitted changes, or a key read into the transcript, cannot.

The example project list denies `Read(/.env)`, `Read(/.env.local)`, `Bash(git * --hard*)`, `Bash(git checkout -- *)`, `Bash(git stash drop *)`, `Bash(git clean *)`, `Bash(git restore *)`, `Bash(gh pr merge *)`, and `Bash(gh api *merge*)`. User settings add `Read(~/.ssh/**)` and `Read(~/.aws/**)`.

Limits that the post states:

- A Bash rule matches only the command text. `Bash(git checkout -- *)` does not block `git checkout .` or `sh -c 'git checkout -- .'`.
- A Read rule also covers `cat`, `head`, and `sed`, but only when they name the file. `grep -r`, a script, `cat .env*`, and `source .env` get past it.
- `Read(/.env)` covers the repo root only. `Read(.env)` covers every folder. `.env.production` needs its own line.
- Claude Code reads project settings only from the folder where it starts.
- A spoken boundary such as "don't push until I've seen it" is honored by the classifier, but compaction can drop it.
- A mod can approve calls, and in some setups it wins over a deny rule.

`git ls-files --others --ignored --exclude-standard --directory` lists the ignored files where secrets usually live.

## Saying no: the sandbox limits what a command can reach

The post says a deny rule sees the command and not what the command does. `npm test` can run a dependency that reads `.env` and posts it to an unknown server.

The Claude Code sandbox (`/sandbox`) sets which files a command can read, which folders it can write, and which hosts it can reach. The operating system enforces this for everything the command starts. With the sandbox on, Read deny rules are also enforced at that level.

| A dependency tries to | Without the sandbox | With the sandbox |
|---|---|---|
| Open `.env` | Works | Blocked by the deny rule |
| Write outside the project | Works | Blocked, except a temp folder |
| Send data to a server | Works | Blocked unless the host is allowed |
| Read SSH keys | Works | Blocked by default |
| Read tokens exported in the shell | Works | Works until a rule names them |

Recommended user settings: `sandbox.enabled: true`, `autoAllowBashIfSandboxed: false` (commands still pass the rules and the classifier), `allowUnsandboxedCommands: false` (Claude cannot retry outside the sandbox), `failIfUnavailable: true` (Claude Code does not start without it), and one `credentials.envVars` entry with `"mode": "deny"` per shell token.

Limits that the post states:

- The sandbox catches mistakes. It is not a security boundary.
- It covers shell commands and their children only. Claude's file tools, MCP servers, and hooks run outside it.
- A repo's own `.claude/settings.json` can loosen it or turn it off.
- Git over SSH stops working, because SSH keys are blocked.
- Linux and WSL2 need `bubblewrap` and `socat`. Native Windows has no sandbox.
- `sandbox.excludedCommands` run without the sandbox. Never list the test runner or a broad entry such as `docker *`.
- `sandbox.network.allowedDomains` adds hosts. `sandbox.network.strictAllowlist: true` stops the classifier from allowing others.

## Environment: cloud sessions

The post says a cloud session runs Claude on its own machine with a fresh clone, so `.env` files and SSH keys are not there. The GitHub token is added after a request leaves the machine.

A cloud environment has four settings: network access (None, Limited, or Full, plus allowed domains), a setup script that is cached when it takes less than about five minutes, environment variables that Claude can read, and network secrets that are attached after the request leaves the machine.

- `claude --cloud "<prompt>"` clones the current branch from GitHub, so push first. `/remote-env` picks the environment.
- `~/.claude/settings.json` stays on the laptop. The session does not know the `autoMode` trust lists.
- Repo deny rules and hooks load only when the session has one repo. They do not cover the built-in GitHub tools, so branch rules are what stop a merge.
- GitHub sees the user pushing, so protect the default branch first. Give each key the smallest scope.
- Services such as Postgres are not running when the session starts.

## Checking: acceptance tests, a verify skill, and a Stop hook

The post says a long session needs checks that pass or fail, because several different results can all look reasonable.

- Write acceptance tests before any code change, and review them. End-to-end, property, and differential tests are harder to fool than unit tests.
- An `Edit(/tests/acceptance/**)` deny rule stops Claude from editing the tests to pass.
- A skill at `.claude/skills/verify/SKILL.md` says how to really run the project. Claude Code reminds Claude to follow it before a commit. It is still an instruction.
- `/goal` sets a condition that a model checks after every turn.

A Stop hook is the deterministic form. Its exit code decides what happens:

| Exit code | Result |
|---|---|
| 0 | The check passed. Claude stops. |
| 2 | The check failed. Claude reads stderr and continues. |
| Any other | Claude Code treats the hook as broken. Claude stops. |

The post's `on-stop.sh` runs `scripts/check.sh` only when `CLAUDE_CODE_REMOTE` is `true`, because hooks run outside the sandbox. It gives up after three tries. It keeps a final `echo`, because empty stdout plus "no such file" on stderr reads as a missing script. Claude Code cancels a hook after ten minutes unless a `timeout` in seconds is set.
Edit deny rules protect the hook folder, the settings files, `scripts/check.sh`, and the acceptance tests.

## Checking: the same CI on every PR, and a fresh reviewer

The post says CI is the one check that every session meets, however the session was set up.

- `CODEOWNERS` lists every file that decides what passes. It blocks a merge only when branch rules require the review.
- Branch rules: require a PR, the CI job by name and pinned to GitHub Actions, resolved conversations, and an up-to-date branch, also for admins. Anyone with write access can set a status. A skipped job counts as passed, so the job has no condition.
- A solo maintainer cannot approve their own PR and can skip the review rule, if a merge does not deploy.
- Deploy keys go in a GitHub environment that only the default branch can use.

A different Claude session reviews every PR first. A short `REVIEW.md` says what failure means in the repo, asks for a file and a line as evidence, skips what CI checks, and caps nits at five. The cap matters because the fixing agent acts on every nit; one Anthropic PR went through more than fifty review rounds overnight.
Code Review and `/code-review` read `REVIEW.md` from the default branch. The GitHub Action does not.

A PR is three jobs. A fresh agent finds the problems. The agent that wrote the code fixes them. Rules written before the PR decide the merge.

## Orchestrating: one session starts the others

The post says a Claude Code Project has a coordinator session that starts one thread per task, in the cloud by default.

| | Own machine | Cloud session, one repo | Project cloud thread |
|---|---|---|---|
| Root `CLAUDE.md` | Yes | Yes | Yes |
| Repo deny rules and hooks | Yes | Yes | No |
| Repo skills | Yes | Yes | Usually |
| CI on the PR | Yes | Yes | Yes |

Project instructions therefore say what done means and what is off limits, and CI has to catch the rest. A scheduled task (`/schedule`) or Claude Tag can start a session without a first message. The number of threads has no setting.

## Project relevance

This repo compares each control with its own setup in these pages: [[architecture/auto-mode-allow-rules]], [[architecture/harness-permissions]], [[architecture/cross-harness-guards]], [[architecture/global-agents-doc]], and [[harnesses/claude]].

## Limitations

- This is a vendor post. The study numbers come from Anthropic's own test environment.
- Projects, PR Steward, and Claude Approvals are in beta. Scheduled tasks are a research preview.
- The post tells the reader to check each setting against the installed version and the Claude Code docs, and to follow the docs when they disagree.

_Source: <https://claude.dev/blog/rethinking-claude-code-best-practices/> · Updated: 2026-12-19 · Supersedes: none_
