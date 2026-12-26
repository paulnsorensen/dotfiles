# Agent Slots

staterijndael's project README, last verified 2026-12-25 at commit `1232e3a`, describes a queue without a daemon that runs on macOS and Linux.
Canonical source: [Agent Slots](https://github.com/staterijndael/agent-slots)

## What Agent Slots does

Agent Slots is a Python tool that shares simulators, compiles, browsers and GPUs between agent sessions. It uses only the standard library.

- **Pools:** the caller names a pool for each command, and a configuration file sets the size of each pool.
- **Admission:** limits on free memory, swap and load reduce a pool before each new start.
- **Order:** each pool uses `fifo`, `priority`, `fair` or `adaptive` order. All waiters compute the same plan from one state file.
- **Learned cost:** it learns only the run time of each kind of command. It does not learn memory.

## Maturity of Agent Slots

The repository started on 2026-11-03 and had its last push on 2026-11-06. On 2026-12-25 it had two stars, one contributor and no release.

## Project relevance

[[architecture/qrun-alternatives]] compares Agent Slots with qrun. We did not run it.

_Source: <https://github.com/staterijndael/agent-slots> · Updated: 2026-12-25 · Supersedes: none_
