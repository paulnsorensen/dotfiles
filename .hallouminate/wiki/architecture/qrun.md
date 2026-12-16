# qrun foreground queue

`qrun` and `qjust` share a per-user limit across sessions and repositories.
Noninteractive zsh finds both wrappers in the dotfiles `bin/` directory. The wrappers use the Python 3 standard library.
A short probe can start while a build runs if both fit.
The goal is to avoid thrashing, not to keep CPUs idle.
The queue delays new commands. It never stops a running job or changes its worker count.[^entry]

## When a command waits

`qrun: waiting:` means the command has not started.
The message names the limiting resource, a surviving command or a busy admission lock.
The wrapper checks again every half second and reports a change of reason.
It stays quiet during a brief start delay, but reports repeated delays.
A command can start when conditions improve, even if no job has exited.
There is no first-in, first-out guarantee.[^wait]

The one-second gap applies only to **overlapping starts**.
It gives the next caller time to observe the new command's resource use.
A command that has finished no longer consumes a slot.
An empty queue does not make sequential commands wait for a timer.[^starts]

## CPU allocation and memory

`qrun` uses the lowest limit it finds.
A one-minute load equal to the logical CPU count still permits overlap.
Excess load reduces the limit but never blocks the first command by itself.
Linux also checks CPU affinity, cgroup quotas and sustained CPU stalls.
Missing readings allow at most one job. A known memory warning still blocks new starts.[^capacity]

Linux checks host memory and each cgroup v2 ancestor, including the user slice.
A leaf can be unlimited while its parent is nearly full.
Compare each group's usage with its own `memory.high` and `memory.max`.
Credit half of the inactive file cache, not active pages.[^groups]

- Reserve one eighth of memory, up to 4 GiB. Pause at or below this reserve.
- Above the reserve, allow one job plus one more for every 3 GiB of headroom. Current usage already includes running jobs.
- Pause when memory stalls reach 5% over ten seconds. Check pressure even at a namespace root with no visible limits.[^groups]

macOS budgets one slot per 4 GiB of physical memory, at least one.
A warning or critical pressure pauses starts even if the size lookup fails.
These estimates cannot guarantee that an arbitrary command will fit.[^mac]

## Slot ownership

`qrun.admit.lock` protects the count, resource check and slot claim, not the command.
All callers use `~/.cache/codex-tmp` even when their temporary directories differ.
Only the wrapper holds the slot lock. Commands can close extra file descriptors or leave persistent children without changing slot ownership.[^slots]

The first slot is `qrun.lock`. Additional slots live in the private `qrun/` directory so retries need not scan unrelated temporary files.
Close each probe except the chosen slot so past peak concurrency cannot exhaust file descriptors.
Count older flat numbered slots too. Under the admission lock, check for a changed directory timestamp or the first missing number on every retry.
An older checkout can create that slot before the timestamp changes. Older wrappers cannot see new private slots.[^slots]

## Foreground commands and cancellation

`qjust` runs `qrun just`. Recipes can run in parallel using plain `just`.
A live wrapper PID in `QRUN_ACTIVE` rejects nesting instead of waiting for itself.
A persistent process such as a tmux server can queue again after that wrapper exits.[^nested]

A job leader gives the command its own process group and the terminal.
Inside a script loop the command stays in the caller's group, so Ctrl-C stops the caller too.
The wrapper preserves ignored signals and forwards cancellation without duplicating terminal signals.
With no foreground terminal, it also forwards an interrupt sent only to the wrapper.
Ctrl-Z during admission releases the locks. On `fg`, the wrapper checks capacity again.
If the command itself stops, the wrapper returns the terminal and resumes the command on `fg`.[^terminal]

Killing only the wrapper can leave its command running.
The wrapper records the child's PID, process group and session in the slot.
Later callers count the surviving command until it exits.
A kill between launch and recording the PID can still free the slot early.[^survivor]

[^entry]: `bin/qjust:2`, `bin/qrun:3`, `zshenv:72-84`, `chezmoi/dot_config/mise/config.toml:81`, `scripts/qrun_capacity.py:20`.
[^wait]: `scripts/qrun_slots.py:202`.
[^starts]: `scripts/qrun_slots.py:135`, `tests/lib/test_qrun.py:403`.
[^capacity]: `scripts/qrun_capacity.py:25`, `scripts/qrun_capacity.py:117`.
[^groups]: `scripts/qrun_capacity.py:94`, `scripts/qrun_capacity.py:153`.
[^mac]: `scripts/qrun_capacity.py:48`, `tests/lib/test_qrun.py:974`.
[^slots]: `scripts/qrun_slots.py:127`, `scripts/qrun_slots.py:190`, `scripts/qrun_slots.py:202`, `tests/lib/test_qrun.py:339`, `chezmoi/.chezmoidata/codex.yaml:41-55`, `tests/qrun.bats:17`.
[^nested]: `bin/qjust:2`, `scripts/qrun.py:130`.
[^terminal]: `scripts/qrun.py:49`, `tests/lib/test_qrun.py:818`.
[^survivor]: `scripts/qrun.py:94`, `scripts/qrun_slots.py:19`, `tests/lib/test_qrun.py:500`.

_Source: qrun implementation and cross-repository process tests · Updated: 2026-12-16 · Supersedes: flat numbered slots and unconditional start-spacing wording of 2026-12-16_
