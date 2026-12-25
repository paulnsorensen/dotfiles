# Build queue tools compared with qrun

Keep [[architecture/qrun]] while one queue must serve both macOS and Linux. None of the six tools below measures the memory of each command on both systems. If only Linux needs a queue, try buildlock first. If only macOS needs one, try turnstile first.

We read documentation and some source code. We did not run any of these tools.

## Comparison of the build queue tools

This table compares each tool with what qrun needs: measured admission, learned memory, arrival order and no daemon, on macOS and Linux.

| Tool | macOS | Linux | Learns memory | Waiting order | Daemon |
|---|---|---|---|---|---|
| qrun | yes | yes | yes | arrival; short commands can pass | no |
| [buildlock](../sources/buildlock.md) | no | yes | yes | arrival, with limited overtaking | no |
| [turnstile](../sources/turnstile.md) | 26 or later | no | yes | people before agents | yes |
| [Agent Slots](../sources/agent-slots.md) | yes | yes | no, run time only | set for each pool | no |
| [slot](../sources/slot-build-pool.md) | no binaries | yes | yes | priority, then arrival; short jobs pass for a limited time | yes |
| [loadmaster](../sources/loadmaster.md) | yes | yes | no, declared weights | arrival | not checked |
| [Pueue](../sources/pueue.md) | yes | yes | no | fixed count for each group | yes |

Every tool except Pueue started after August 2026 and has fewer than five stars. A switch would replace our own code with a dependency that one or two people maintain.

GNU `sem` and `systemd-run` slices are already installed on the Linux host, but they do not replace qrun either. `sem` counts jobs. `systemd-run` limits units on Linux only and is not a queue.

## What qrun took from these tools

Reading these tools improved qrun, even though none replaced it:

- The swap-growth rule for macOS memory warnings comes from turnstile.
- Arrival order, and one history for all worktrees of a repository, come from buildlock.

Two ideas are not in qrun. buildlock protects a heavy job after it waits one minute for memory, so light jobs then keep memory free for it, with one exception for short jobs. slot shares one compiler-job pool between builds, which limits the work inside a job and not only its start.

## When to check the alternatives again

Compare these tools again before you add a feature to qrun, or when one operating system no longer needs a queue. Check the number of users, the number of maintainers and macOS support first.

_Source: the project pages above and the replacement audit of 2026-12-22 · Updated: 2026-12-25 · Supersedes: "Why not use an existing tool" in `architecture/qrun.md` · 2026-12-22_
