# buildlock

Ice-Hazymoon's project README, last verified 2026-12-25 at commit `14a536c`, supports the arrival order and the shared worktree history that qrun adopted.
Canonical source: [buildlock](https://github.com/Ice-Hazymoon/buildlock)

## What buildlock does

buildlock is a Bash script that queues heavy commands for one user on Linux or WSL 2. It has no daemon. It does not run on macOS, because it reads `/proc` and needs `flock` and `setsid`.

- **Admission:** it checks slots, load, CPU, I/O and memory pressure, free memory, and what recently started jobs can still use.
- **Learned cost:** it records peak memory and run time for each repository and command. All worktrees of one repository share the history. It uses the history from the third run.
- **Order:** jobs wait in arrival order in two lanes, heavy and light.
- **Overtaking:** a heavy command that is known to finish within two minutes can pass one that waits for memory. After one minute, the waiting job is protected, and light jobs also keep memory free for it. A light job that is known to finish within two minutes can still start while the heavy job would not fit even without any light jobs.
- **Ctrl-Z:** a waiter that stops lets the jobs behind it go first.
- **Nesting:** a nested call runs straight through. qrun rejects it.

## Maturity of buildlock

The repository started on 2026-11-03. On 2026-12-25 it had no stars and one contributor. Its latest release was v0.3.1.

## Project relevance

[[architecture/qrun-alternatives]] compares buildlock with qrun. We read the README and searched the script for its worktree handling. We did not run it.

_Source: <https://github.com/Ice-Hazymoon/buildlock> · Updated: 2026-12-25 · Supersedes: none_
