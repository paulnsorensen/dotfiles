# Pueue

Nukesor's project README and client source, last verified 2026-12-25 at commit `0abe603`, describe the only mature queue in the qrun comparison.
Canonical source: [Pueue](https://github.com/Nukesor/pueue)

## What Pueue does

Pueue manages long-running shell tasks through a background daemon on Linux, macOS and Windows.

- **Groups:** each group runs a fixed number of tasks in parallel.
- **Foreground use:** `pueue add --follow` requires `--immediate`, which starts the task at once. A queued command that behaves like a foreground command needs a wrapper.
- **Admission:** the README describes no limit from measured load or memory.

## Maturity of Pueue

The repository started in 2015. On 2026-12-25 it had 6,528 stars. Its latest release was v4.0.5.

## Project relevance

[[architecture/qrun-alternatives]] compares Pueue with qrun. We did not run it.

_Source: <https://github.com/Nukesor/pueue>, `pueue/src/client/cli.rs` · Updated: 2026-12-25 · Supersedes: none_
