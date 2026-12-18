# qrun foreground queue

`qrun` and `qjust` share a per-user limit across sessions and repositories.
Noninteractive zsh finds both wrappers in the dotfiles `bin/` directory. The wrappers use the Python 3 standard library.
A short probe can start while a build runs if both fit.
The goal is to avoid thrashing, not to keep CPUs idle.
The queue delays new commands and never changes a job's worker count. It stops a running job only when `QRUN_SUSPEND=1` and memory is critical.[^entry]

## When a command waits

`qrun: waiting:` means the command has not started.
The message names the limiting resource, a surviving command or a busy admission lock.
The wrapper checks again every half second and reports a change of reason.
It stays quiet during a brief start delay, but reports repeated delays.
A command can start when conditions improve, even if no job has exited.
There is no first-in, first-out guarantee. After the wait limit, the command gives up instead of starting.[^wait]

The one-second gap applies only to **overlapping starts**.
It gives the next caller time to observe the new command's resource use.
A command that has finished no longer consumes a slot.
An empty queue does not make sequential commands wait for a timer.[^starts]

A delay before launch is not proof that a script has stopped.
If a script has held a slot for a second without recording a command, `qrun` checks the wrapper's state with `/bin/ps`.
Unless it can confirm the wrapper has stopped, it waits for the command record. Otherwise two delayed starts could land together.[^starts]

## CPU allocation and memory

`qrun` uses the lowest limit it finds.
A one-minute load equal to the logical CPU count still permits overlap.
Excess load reduces the limit but never blocks the first command by itself.
Linux also checks CPU affinity, cgroup quotas and sustained CPU stalls.
Missing readings allow at most one job. They never override a known reason to block starts.[^capacity]

Linux checks host memory and each cgroup v2 ancestor, including the user slice.
A leaf can be unlimited while its parent is nearly full.
Compare each group's usage with its own `memory.high` and `memory.max`.
Credit half of the inactive file cache, not active pages.[^groups]

- Reserve one eighth of memory, up to 4 GiB. Pause at or below this reserve.
- Above the reserve, allow one job plus one more for every 3 GiB of headroom. Current usage already includes running jobs.
- Pause when memory stalls reach 5% over ten seconds. Check pressure even at a namespace root with no visible limits.[^groups]

macOS applies the same reserve and 3 GiB budget to the kernel's free-memory percentage, `kern.memorystatus_level`.
That percentage counts free and reclaimable pages, as `memory_pressure` reports it.
A pressure warning allows one job but no overlap. macOS can hold a warning for long periods while a third of memory is free. A full stop on a warning blocked even `echo`.
A critical pressure level pauses starts, even if the other lookups fail.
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
The wrapper preserves ignored signals and avoids sending a second Ctrl-C to the foreground group.
With no foreground terminal, it also forwards an interrupt sent only to the wrapper.
Ctrl-Z during admission never leaves the shared admission lock held by a stopped job.
If a job leader's command stops, the wrapper returns the terminal and resumes the command on `fg`.[^terminal]

## How a stopped script resumes

A stopped script keeps one `qrun` slot. It does not block another job that fits.
If you press Ctrl-Z before launch, `fg` makes `qrun` recheck capacity and wait for the one-second start gap.
A different job can start while the script is stopped, so the old check is no longer enough.[^launch]

For a script, launch starts when `qrun` asks the operating system to start the command.
From then on, `fg` resumes the existing job. It does not start a second copy.
The terminal sends Ctrl-Z to the whole foreground group. Sending a second stop from `qrun` can leave the script stuck after `fg`.[^terminal]

## If the wrapper exits first

Killing only the wrapper can leave its command running.
The wrapper records the child's PID, process group and session in the slot.
Later callers count the surviving command until it exits.
A kill between launch and recording the PID can still free the slot early.[^survivor]

## Learned cost

No build tool we checked learns a command's cost. Bazel, ninja and task-spooler use declared weights, and GNU parallel uses fixed thresholds. `qrun` measures instead, because agents run arbitrary commands that nobody annotates.[^research]

- A background thread sums the resident memory of the command, its descendants and its process group with `/bin/ps` every half second. `getrusage` reports only the largest child, so it misses parallel workers.[^cost]
- History keeps the peak and run time of the last five runs per working directory and command line, under `~/.cache/codex-tmp/qrun/history/`. A run with a failed sample is not recorded, so a missing `ps` cannot make every command look small.
- A command that stayed under 512 MiB and 15 seconds in at least two runs starts at once and takes no slot.
- Any other known command counts one slot per 3 GiB of its largest recent peak. An unknown command counts one slot.
- A command can start alone even above the limit, or it would never start. A zero limit still blocks it.[^cost]

`QRUN_HISTORY=0` turns learning off. The queue tests use it, so a repeated probe still meets the queue.[^cost]

## Wait limit

A command gives up after `QRUN_MAX_WAIT` seconds, 600 by default, and exits 75 with its last waiting reason. `0` waits forever.
Time spent stopped with Ctrl-Z does not count.
The command has not run, so a caller can report the reason or retry later. A hang in an agent tool call hides the reason.[^timeout]

## Pausing at critical memory pressure

With `QRUN_SUSPEND=1`, a job leader's wrapper pauses its command group with SIGSTOP when the limit falls to zero.
Like Buck2, it never pauses the oldest running command, so one command always finishes.
The oldest paused command resumes first, once it fits under the limit again.
The wrapper ignores the stop that it caused, so the shell does not see a Ctrl-Z.
It is opt-in because timers in tests and agent tool calls keep running while a command is paused.[^suspend]

[^entry]: `bin/qjust:2`, `bin/qrun:3`, `zshenv:72-84`, `chezmoi/dot_config/mise/config.toml:81`, `scripts/qrun_capacity.py:20`.
[^wait]: `scripts/qrun_slots.py:279`.
[^starts]: `scripts/qrun_slots.py:144-186`, `tests/lib/test_qrun.py:593`, `tests/lib/test_qrun.py:1105`.
[^capacity]: `scripts/qrun_capacity.py:25`, `scripts/qrun_capacity.py:134`.
[^groups]: `scripts/qrun_capacity.py:111`, `scripts/qrun_capacity.py:170`.
[^mac]: `scripts/qrun_capacity.py:48`, `tests/lib/test_qrun.py:773-839`, `tests/lib/test_qrun.py:1372`.
[^slots]: `scripts/qrun_slots.py:188`, `scripts/qrun_slots.py:263`, `scripts/qrun_slots.py:279`, `tests/lib/test_qrun.py:529`, `chezmoi/.chezmoidata/codex.yaml:41-55`, `tests/qrun.bats:17`.
[^nested]: `bin/qjust:2`, `scripts/qrun.py:185`.
[^launch]: `scripts/qrun.py:41-56`, `scripts/qrun.py:103-135`, `scripts/qrun.py:258-281`, `scripts/qrun_slots.py:68-77`, `tests/lib/test_qrun.py:1080-1193`.
[^terminal]: `scripts/qrun.py:143-168`, `tests/lib/test_qrun.py:1030-1078`, `tests/lib/test_qrun.py:1221-1249`.
[^survivor]: `scripts/qrun.py:140`, `scripts/qrun_monitor.py:157`, `scripts/qrun_slots.py:20`, `tests/lib/test_qrun.py:690`.
[^research]: `~/.local/share/cheese/paulnsorensen-dotfiles/research/resource-aware-command-queue-prior-art/resource-aware-command-queue-prior-art.md`.
[^cost]: `scripts/qrun_monitor.py:28-104`, `scripts/qrun_slots.py:188-242`, `scripts/qrun.py:233-257`, `tests/lib/test_qrun.py:405-462`.
[^timeout]: `scripts/qrun_slots.py:279-317`, `scripts/qrun.py:261-270`, `tests/lib/test_qrun.py:394`.
[^suspend]: `scripts/qrun_monitor.py:175-199`, `scripts/qrun.py:154-160`, `tests/lib/test_qrun.py:464`.

_Source: qrun implementation, cross-repository process tests and the prior-art research of 2026-12-17 · Updated: 2026-12-17 · Supersedes: one slot per command, unbounded waits, flat numbered slots, unconditional start spacing, manual stop delivery in scripts and the macOS warning stop_
