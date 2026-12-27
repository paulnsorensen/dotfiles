# Build queue tools compared with qrun

Keep [[architecture/qrun]] while the queue must run foreground commands on both macOS and Linux and check live pressure before each start. A fixed pool cannot see the caller's remaining memory under a T3 parent limit. If only Linux needs a queue, assess buildlock first. If only macOS needs one, assess turnstile first.

We read documentation and some source code. We did not run any of these tools.

## Comparison of the build queue tools

The queue needs arrival order and live pressure checks without a daemon. Learned memory is a comparison point, not a requirement.

| Tool | macOS | Linux | Learns memory | Waiting order | Daemon |
|---|---|---|---|---|---|
| qrun | yes | yes | no | arrival among eligible callers | no |
| [buildlock](../sources/buildlock.md) | no | yes | yes | arrival, with limited overtaking | no |
| [turnstile](../sources/turnstile.md) | 26 or later | no | yes | people before agents | yes |
| [Agent Slots](../sources/agent-slots.md) | yes | yes | no, run time only | set for each pool | no |
| [slot](../sources/slot-build-pool.md) | no binaries | yes | yes | priority, then arrival; short jobs pass for a limited time | yes |
| [loadmaster](../sources/loadmaster.md) | yes | yes | no, declared weights | arrival | not checked |
| [Pueue](../sources/pueue.md) | yes | yes | no | fixed count for each group | yes |

Every tool except Pueue started after August 2026 and has fewer than five stars. A switch would replace our own code with a dependency that one or two people maintain.

GNU `sem` and systemd can both limit concurrent jobs on this Linux host. Neither limit tells a caller how much memory remains in its parent control groups. That matters because `scripts/qrun_capacity.py#_cgroup_limits` checks each ancestor before a start.[^1]

GNU `sem --fg` preserves the command’s exit status. A negative semaphore timeout gives up without starting a job. A positive timeout takes a slot even when all slots are busy. The timeout covers the slot wait, not a later wait for free memory.[^2]

Since systemd 258, a slice can queue unit starts with `ConcurrencySoftMax=`. `ConcurrencyHardMax=` rejects excess starts instead. The queue does not guarantee arrival order, and nested slices also consume slots. `MemoryHigh=` throttles processes after launch. It does not reserve memory for a waiting build.[^3]

## What qrun took from these tools

Reading these tools improved qrun, even though none replaced it:

- The swap-growth rule for macOS memory warnings comes from turnstile.
- Arrival order comes from buildlock. qrun no longer uses earlier runs to predict the cost of a command.

Two ideas are not in qrun. buildlock protects a heavy job after it waits one minute for memory, so light jobs then keep memory free for it, with one exception for short jobs. slot shares one compiler-job pool between builds, which limits the work inside a job and not only its start.

## When to check the alternatives again

Compare these tools again before you add a feature to qrun, or when one operating system no longer needs a queue. Check the number of users, the number of maintainers and macOS support first.

_Source: the project pages above and the replacement audit of 2026-12-22 · Updated: 2026-12-27 · Supersedes: "Why not use an existing tool" in `architecture/qrun.md` · 2026-12-22_

[^1]: `scripts/qrun_capacity.py#_cgroup_limits`. On 2026-12-26 a private `sem --memfree 20G` probe started with less than 13 GiB left below the T3 slice’s high threshold. The command only printed a marker.
[^2]: [GNU Parallel 20261122 source and manuals](https://ftp.gnu.org/gnu/parallel/parallel-20261122.tar.bz2), `src/parallel` lines 16912-16931 and 17630-17638. A private probe with a negative one-second semaphore timeout and an unmet memory threshold was still waiting after five seconds.
[^3]: [Slice limits](https://www.freedesktop.org/software/systemd/man/258/systemd.slice.html), [memory controls](https://www.freedesktop.org/software/systemd/man/258/systemd.resource-control.html), and the [systemd 259.5 concurrency test](https://github.com/systemd/systemd/blob/b3d8fc43e9cb531d958c17ef2cd93b374bc14e8a/test/units/TEST-07-PID1.concurrency.sh).
