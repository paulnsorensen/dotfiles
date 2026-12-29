---
name: dots-doctor
description: >
  Diagnose and repair a machine that these dotfiles manage, then run dots sync
  and prove the result. Use when the user says "fix my dotfiles", "dots doctor
  shows issues", "mise warnings", "PATH order is wrong", "which cargo am I
  running", "duplicate installs", "shadowed binary", "clean up my binaries",
  "prune caches", or "are my tools up to date", when a tool reports an
  unexpected version, or when the user invokes /dots-doctor or the former name
  /bin-doctor. Do NOT use for project dependency conflicts, a harness config
  audit (/harness-doctor), or the Claude Code install (/doctor).
model: sonnet
effort: medium
argument-hint: "[check | clean | outdated] [tool]"
license: MIT
metadata:
  author: paulnsorensen
---

# dots-doctor

Find every health issue on this machine, repair it at its source, sync, and check again.

`dots doctor`, `bin-doctor`, and `mise doctor` detect. This skill decides the owner, the fix, and what needs approval.

## Inputs

The text after the skill name selects the mode. A tool name limits the run to that tool.

| Mode | Steps | Changes the machine |
|---|---|---|
| none | 1 to 6 | yes |
| `check` | 1, 2, and the report | no |
| `clean` | `bin-doctor clean --dry-run`, then `bin-doctor clean` | caches only |
| `outdated` | `bin-doctor outdated`, then list the open Renovate PRs | no |

## Flow

1. **Detect.** Run all four checks. Done when each one has a result or is marked `not run`.
   - `zsh -ic 'dots doctor'`. It exits 0 even with findings, so read the output.
   - `bin-doctor check` in a plain shell. Agents and timers use that PATH.
   - mise in a fresh shell, because an agent shell inherits a changed PATH:
     `env -i HOME="$HOME" USER="$USER" TERM="$TERM" PATH=/usr/bin:/bin:/usr/sbin:/sbin zsh -lic 'mise doctor; mise outdated'`
   - `git status -sb` in the main dotfiles checkout, after `git fetch`.
2. **Classify.** Give each finding an owner and one fix from the table below.
   Done when no finding lacks a fix or a reason to leave it.
3. **Ask once.** Show the plan table. Ask one question that covers every fix in § Needs approval.
   Include the merge of each repair PR. Skip the question when no fix needs it.
   "Fix everything" is not approval for those fixes.
4. **Repair.** Apply the fixes that need no approval and the approved ones.
   Make each repository edit in a worktree, with a test that fails first, and open a PR.
   Done when each fix is applied, declined, or waiting on a named PR.
5. **Sync.** Run `dots sync` from the main checkout. It deploys that checkout, so an unmerged fix does not reach the machine.
   First confirm that the checkout is on `main`, is clean, and holds the merged fixes.
   On uncommitted edits, stop and ask. They belong to the user.
   The sync also runs `prek install`.
   It removes unpinned mise versions, dangling Docker images, and dead home links to dropped repository entries.
   When the user declined one of these, do not sync. Report the sync as not run, with that reason.
   Done when the sync exits 0 and its output has no failed step.
6. **Prove.** Run step 1 again and compare. Done when every remaining finding is declined, expected, or waiting on a named PR.

| Finding | Fix |
|---|---|
| Duplicate, stray, stale, or unmanaged binary | Read `references/binaries.md`. |
| `mise tool paths are not first in PATH` | Find the line in `zshenv`, `zshrc`, or `zsh/` that prepends the named directory after `mise activate`. Append it instead. When the line is in `~/.zshrc.local` or an overlay, report it. |
| Missing mise tool | `dots sync`. |
| Newer version of a pinned tool | Leave it to its Renovate PR. |
| Broken symlink | `dots sync` restores a link to a repository entry, and removes a dead link to an entry that the repository dropped. Propose to delete any other link. |
| prek hooks not installed | Propose `prek install`. `dots sync` runs it too. |
| chezmoi doctor error | Repair the dependency that it names, then `dots sync`. |
| Broker with a missing script or a shared socket | Propose to stop the pid that the check names. |
| Unfolded harness setting | Run `/harness-doctor` for that key. |
| Slow shell startup | Profile with `DOTFILES_PROFILE=1 zsh` and report the slowest entry. |

## Needs approval

- An uninstall, a deletion, or an edit to cargo's metadata files
- An edit to a package manifest or to `packages/bin-doctor.allow`
- A process stop
- A hook install
- A PR merge

## Expected warnings

Report these as expected, not as findings:

- `~/.claude/rm-guard/...` ahead of mise. Claude Code adds it to its own shells, and it holds only an `rm` wrapper.
- chezmoi `cannot parse version from bws`. chezmoi does not know the `bws` 2.x version format.
- mergiraf `has no repo_owner`. The aqua registry cannot list its versions, so its pin is bumped by hand.

## Output

```markdown
## dots-doctor: <N> findings, <N> fixed, <N> open

| # | Finding | Owner | Fix | Status (fixed / declined / PR #n / expected) |
|---|---|---|---|---|

Not run: <check and reason, or none>
Sync: <exit code, failed steps, or not run and why>
```

## What this skill never does

- It never calls the machine healthy when a check did not run.
- It never gets past a denied check with its parts or with another tool. It reports the check as `not run`.
- It never edits a deployed file. The next sync would overwrite the edit.
- It never stashes, resets, or commits the user's edits.
- It never upgrades a pinned tool in place. That defeats the Renovate pin.

## References

- `references/binaries.md` — read when `bin-doctor` reports a finding, or before you propose an uninstall.
- `references/managers.md` — read when you need the exact inventory, uninstall, cleanup, or update command of one package manager.
