# turnstile

mcclowes's project README, last verified 2026-12-25 at commit `6d989ec`, describes the closest macOS tool to qrun.
Canonical source: [turnstile](https://github.com/mcclowes/turnstile)

## What turnstile does

turnstile is a Swift command-line tool that queues builds and tests on macOS 26 or later. It has no Linux version.

- **Interception:** wrappers named `swift`, `cargo`, `npm` and so on come first on PATH, so callers need no prefix.
- **Daemon:** a daemon starts with the first queued command and exits after 30 idle minutes. If the daemon fails, commands run without a queue.
- **Learned cost:** it learns the peak memory and run time of each command in each project.
- **Priority:** commands that a person types go before commands from agents.
- **Duplicates:** the same command on an unchanged tree joins the run in progress.
- **Pressure:** it lowers the parallelism of tools, then pauses the newest agent compile when memory is critical.

## Maturity of turnstile

The repository started on 2026-09-18. On 2026-12-25 it had four stars and two contributors. Its latest release was v0.10.0.

## Project relevance

[[architecture/qrun-alternatives]] compares turnstile with qrun. The swap-growth rule in [[architecture/qrun]] comes from the turnstile documentation. We did not run turnstile.

_Source: <https://github.com/mcclowes/turnstile> · Updated: 2026-12-25 · Supersedes: none_
