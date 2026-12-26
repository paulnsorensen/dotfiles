# loadmaster

ktanaka101's project README, last verified 2026-12-25 at commit `1432ca2`, describes a machine-wide line for declared checks on macOS and Linux.
Canonical source: [loadmaster](https://github.com/ktanaka101/loadmaster)

## What loadmaster does

loadmaster runs the checks of all agents on one machine in one line.

- **Declared tasks:** each repository lists its tasks in `.loadmaster.toml`. Each task has a fixed weight in CPU cores.
- **Order:** no check is delayed by one that came later.
- **Arbitrary commands:** it runs declared tasks, but agents pass arbitrary commands to qrun.

## Maturity of loadmaster

The repository started on 2026-10-10. On 2026-12-25 it had one star and one contributor. Its latest release was v0.18.0.

## Project relevance

[[architecture/qrun-alternatives]] compares loadmaster with qrun. We did not run it.

_Source: <https://github.com/ktanaka101/loadmaster> · Updated: 2026-12-25 · Supersedes: none_
