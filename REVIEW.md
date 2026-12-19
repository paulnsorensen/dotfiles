# Review rules

These rules are for an agent or a person who reviews a pull request in this repository.
Claude Code reads this file from the default branch. Codex reads it through the `## Code Review Rules` section of `AGENTS.md`.

## What failure means here

Report a finding when the change does one of these:

- It edits a rendered target in place of its source. `AGENTS.md` lists the source for each target.
- It adds a secret in plain text, or copies one into a log, a test fixture, or a commit message.
- It weakens a guard, and the pull request does not state that the owner approved it. A guard is a hook under `agents/hooks/` or `claude/hooks/`, a deny or ask rule, an instruction budget, a frozen gate file, or a required CI check.
- It weakens or removes a test or an assertion so that a check passes.
- It breaks `dots sync` on macOS or on Linux. Both platforms deploy from the same sources.
- It adds shell logic outside a sourced library, or without Bats coverage.
- It adds a file under `zsh/` without a source entry in `zshrc`.
- It changes behavior that a page under `.hallouminate/wiki/` describes, and it does not update the page.

## Evidence

Give a file and a line for each finding. State the input or the state that fails, and the wrong result.
Do not report a finding that you cannot tie to a line in the diff.

## What to skip

CI runs the lint, the test shards, the smoke test, and the security scanners.
Do not report what they check: formatting, shell lint, Markdown lint, and unpinned actions.

## Nits

Report at most five nits for one pull request. The agent that fixes the pull request acts on every nit.
