---
name: climb
description: >
  Use when the user wants a bounded loop with executable goals, such as
  "fix until green", "loop until all checks pass", "iterate to a threshold",
  "climb this checklist", "monitor until ready", or /climb.
  Do NOT use for a single check, open-ended performance ratchets (/hill-climb),
  scheduled jobs, or T3 pull request watches.
model: inherit
license: MIT
metadata:
  author: paulnsorensen
---

# Climb

Stop at the first round where every goal passes together.

## Inputs

Read the text after the skill name for the goals, edit scope, and budget.
Use the current Claude or Codex session, inside or outside T3.
Resolve `scripts/climb.py` from this skill's directory.
Substitute its absolute path for `$CLIMB` in each command.
Use Python 3.9+ on macOS or Linux.

## Discipline

**Iron law:** Only a fresh `passed` result proves completion.
Earlier greens can hide regressions.

Stop on these red flags:

- A goal lacks an observable check or a numeric target. Ask for the missing criterion.
- A fix changes the benchmark, weakens a check, or exceeds scope.
- The next action requires approval, more attempts, or more live calls.

## Flow

1. Name each goal and its trusted command. Confirm that the check distinguishes success from failure.
   Prefer deterministic counts over noisy timings.
   Use the project's normal command wrappers.
   The runner splits quoted arguments without a shell. Pipes, redirects, and shell functions do not work.
   Keep secrets out of arguments.
2. Choose the mode. Default to three fixes for an authorized repair.
   For monitoring, obtain a probe count and interval in seconds.
   Set `--timeout` for each command if the default of 120 seconds is unsuitable.
3. Run the baseline or monitor below. Read the JSON result.
4. Follow the status table. Finish with the evidence under Output.

| Goal | Success |
| --- | --- |
| `--check NAME 'command'` | Exit 0 passes. Exit 1 means unmet. Other exits block the run. |
| `--max NAME N 'command'` | Exit 0 and one finite number on stdout, at most N. |
| `--min NAME N 'command'` | Exit 0 and one finite number on stdout, at least N. |

### Repair or reach a target

Example: reduce database queries to 12 or fewer while keeping the checkout tests green.

```sh
python3 "$CLIMB" --rounds 3 --max queries 12 './bench queries' --check checkout 'pytest -q tests/checkout'
```

Round zero measures the baseline without spending a fix.
For each `needs-fix` result:

1. Pick one unmet goal. Inspect the failure and state one hypothesis.
   The runner discards command logs. Run the failing command separately for diagnostics only within budget.
2. Make one scoped change in this session.
3. Repeat the original command with `--next ID`. Replace ID with the JSON `next` value.
   Keep the working directory, temporary directory, goals, and budget unchanged.
4. Compare all items with the previous round. Record the change and measurements.
   Address regressions first. Stop if you have no new hypothesis.
   Follow the new status.

### Monitor without edits

```sh
python3 "$CLIMB" --monitor 3 --interval 1 --check ready 'test -f READY'
```

Use only read-only probes. The runner does not sandbox commands.
It probes immediately, then waits between attempts in one foreground process.
It returns the last result. No model turns occur between probes.
For T3 pull requests, use the host's watch tool instead.

### Status

| JSON status | Exit | Action |
| --- | --- | --- |
| `passed` | 0 | Stop. Every item passed together. |
| `needs-fix` | 1 | Perform one repair iteration above. |
| `limit` | 1 | Stop. Report unmet goals. |
| `blocked` | 2 | Stop. Report the check error. |

Treat missing JSON, interruption, or a rejected run ID as blocked.
Never restart to reset the budget.

## Output

Lead with the status and rounds used.
List each command, target, baseline, latest result, and remaining gap.
For monitoring, give the probe count and final observations instead.
Name changes, blockers, and any unverified boundaries.

## What this skill never does

- Accept a model's completion claim as evidence.
- Launch another agent, schedule a wake-up, or promise work after session exit.
- Continue past the target to set a performance ratchet. Use /hill-climb for that.
