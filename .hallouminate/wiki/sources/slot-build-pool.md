# slot

beyond10x's project README and design document, last verified 2026-12-25 at commit `2d91e20`, describe a build queue with one shared pool of compiler jobs.
Canonical source: [slot](https://github.com/beyond10x/slot)

## What the slot build pool does

slot sends every build through one daemon that owns a GNU make jobserver. cargo, rustc and make then share one pool of parallel jobs.

- **Other commands:** a Go job holds a fixed share. Any other command holds one slot.
- **Memory:** free memory less a reservation must cover the expected peak of the job. Older runs supply that peak. slot skips this check if no other job runs, or if the reservation is set to zero.
- **Waiting order:** priority level first, then arrival. Within a level, a job that older runs predict at five seconds or less goes ahead of longer ones. A job that has waited for a set time can no longer be passed.
- **Failure:** if the server is unreachable, the command runs locally without the queue.
- **Platforms:** version 0.59.0 has only Linux binaries.

## Maturity of slot

The repository started on 2026-11-12. On 2026-12-25 it had no stars and one contributor.

## Project relevance

[[architecture/qrun-alternatives]] compares slot with qrun. The shared compiler pool is the one feature here that qrun cannot copy with admission alone. We did not run slot.

_Source: <https://github.com/beyond10x/slot>, `docs/design.md` · Updated: 2026-12-25 · Supersedes: none_
