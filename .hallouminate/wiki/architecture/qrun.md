# qrun foreground queue

`qrun` and `qjust` share a per-user limit across sessions and repositories.
Noninteractive zsh finds both wrappers in the dotfiles `bin/` directory. The wrappers use the Python 3 standard library.
Each command takes one slot, even if it finished quickly last time.
The goal is to avoid thrashing, not to keep CPUs idle.
The queue delays new commands. It never changes a job's worker count and never stops a running job. `qrun --help` lists the settings.[^entry]

## Why not use an existing tool

The queue must run foreground commands on macOS and Linux, preserve terminal behavior and check live pressure before each start. [[architecture/qrun-alternatives]] compares six tools. A fixed worker count alone misses a nearly full parent control group on Linux.[^research]

## ADR qrun-live-queue-001: use live limits instead of estimates

**Decision, 2026-12-27.**

- **Context:** On a one-CPU run of revision `21ed6581`, a third `echo` started while `sleep` held the only slot. The first two runs taught the queue to count the next one as zero. The event recorded no admission check. A command can change cost between runs.[^live-queue]
- **Decision:** Give each command one slot. Use the CPU count available to the caller, including affinity and parent quotas, as a ceiling. Start eligible commands in arrival order. Space overlapping starts by one second and check live machine and T3 pressure each time. Keep measured usage for telemetry only.
- **Alternatives:** A fixed cap of one or two leaves larger machines idle. Learned weights, priority exceptions and a fixed memory cost per slot all depend on guesses.
- **Consequences:** At CPU saturation, admit at most one total. A memory stop blocks even the first start. These checks can slow a burst, but cannot contain a command that expands after admission. Leave running commands alone.

[^live-queue]: At `21ed6581`, see `scripts/qrun_monitor.py:176-211`, `scripts/qrun.py:314-365`, `scripts/qrun_capacity.py:209-215` and `scripts/qrun_slots.py:298-335`. Reproduce in a private home on one allowed CPU: run `qrun /bin/echo second` twice, start `qrun /bin/sleep 7`, then repeat the echo with `QRUN_MAX_WAIT=2` while the slot is held.

## In what order waiting commands start

Each waiter registers its arrival under the admission lock. The oldest eligible registration goes first. The PID breaks ties. A later waiter sees `an earlier command is waiting`. Neither command history nor time spent waiting changes the order.[^order]

- A waiter refreshes its record when a completed check under the admission lock denies it a slot. A retry while the lock is busy does not refresh the record. After three seconds without a refresh, a registration expires. Cancellation removes the record. A stopped waiter can recover its original place on `fg`.
- If a Linux control group cannot start even one command, an older waiter there need not block unrelated callers. For example, a stop in `/a/jobs` blocks that group and its descendants, but not `/b/jobs`. A stop at `/a` also covers sibling groups under `/a`.[^scope]
- The exception lasts only until the older waiter's next locked check or registration expiry. The wrapper checks live readings again before it renews the exception. A host stop, unknown group or old record with only a group name gives no permission to pass.

## When a command waits

`qrun: waiting:` means the command has not started.
The message names the limiting resource, a surviving command, an earlier command or a busy admission lock.
The wrapper checks resources every half second. If the admission lock is busy, it retries after a random 50 to 100 ms instead. This keeps competing waiters from waking together and losing a full poll to a short lock collision.
It stays quiet during a brief start delay, but reports repeated delays.
A command can start when conditions improve, even if no job has exited.
After the wait limit, the command gives up instead of starting.[^wait]

The one-second gap applies only to **overlapping starts**.
It gives the next caller time to observe the new command's resource use.
A command that has finished no longer consumes a slot.
An empty queue does not make sequential commands wait for a timer.[^starts]

A delay before launch is not proof that a script has stopped.
If a script has held a slot for a second without recording a command, `qrun` checks the wrapper's state with `/bin/ps`.
Unless it can confirm the wrapper has stopped, it waits for the command record. Otherwise two delayed starts could land together.[^starts]

## CPU allocation and memory

`qrun` starts with the host's logical CPU count. On Linux, it takes the minimum of that count, the CPUs in the caller's affinity mask and each finite cgroup CPU quota up to the root. Round each quota down, but keep at least one slot. On a 24-CPU host with eight CPUs in the mask and a parent quota of 4.5 CPUs, the ceiling is four.[^capacity]

Two CPU signals lower the limit to one job **in total**:

- One-minute host load reaches the **host** CPU count, and tasks wait now. On Linux, that means CPU or disk stalls of 20% or more over ten seconds. Without a readable stall figure, as on macOS, the load decides alone.[^stall]
- Linux CPU stalls reach 50% over ten seconds.

Missing required readings also allow at most one job. If four jobs already run, they continue. The queue adds no more until pressure falls or the queue empties. A known memory stop always takes precedence.

The load rule needs the stall check because the load average falls slowly. After a burst to a load of 90, it needs about 80 seconds to drop below 24, even if all work stops. In the 29 hours from 2026-12-27 02:10 UTC, load caused 83 of 93 minutes of waiting on a 24-CPU host. For 26 of those minutes, 30% or more of the CPU was idle. The 20% limit comes from 2,680 high-load samples of 30 seconds between 2026-12-14 and 2026-12-27:

- Under 20% CPU stall, 508 of 730 samples had 30% or more idle CPU in the next sample, and 32 had a full CPU (under 5% idle).
- A limit of 25% would release 187 more samples. Only 48 of them had that much idle CPU next, and 56 had a full CPU.
- In 47 samples, disk stalls were 20% or more while CPU stalls were under 20%. Tasks that wait for a disk raised the load there, so a CPU check alone would start jobs during a disk stall.

Linux checks host memory and each cgroup v2 ancestor, including the user slice.
A leaf can be unlimited while its parent is nearly full.
Compare each group's usage with its own `memory.high` and `memory.max`. This includes the T3 slice when the caller runs under T3.
Credit half of the inactive file cache, not active pages.[^groups]

- Reserve one eighth of memory, up to 4 GiB. Block new starts at or below this reserve.
- Above the reserve, do not divide memory into slots. The next command has no predicted cost.
- Block new starts when memory stalls reach 5% over ten seconds. Check pressure even at a namespace root with no visible limits.[^groups]

macOS applies the same reserve to the kernel's free-memory percentage, `kern.memorystatus_level`.
That percentage counts free and reclaimable pages, as `memory_pressure` reports it.
macOS can hold a pressure warning all day while a third of memory is free, so a warning alone does not limit the queue.
The free percentage can also mislead, because the kernel keeps it up by writing pages to swap. During a warning `qrun` therefore checks whether swap grows.
The amount of swap in use is not a signal, because idle pages stay there. On 2026-12-22 this Mac held 33 GB of swap that did not grow.

- Until a waiting command has watched swap for two seconds, a warning allows one job. An unreadable swap figure has the same effect.
- If the first reading of a watch is more than six seconds old at the next reading, the watch starts again. Ctrl-Z can stop the wait, for example, and an average over that gap would hide new growth.
- When a warning ends, `qrun` drops the watch. A new warning allows one job until its own watch is complete.
- If swap grows faster than 256 MB in 20 seconds, only one job can run.
- Otherwise the normal memory limit applies.

A critical pressure level blocks starts, even if the other lookups fail.
A command that starts can still consume the remaining memory.[^mac]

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

A signal that arrives before the command starts ends the wait. `qrun` removes its place in the order, adds a line to the event log and then ends by the same signal, so a shell loop stops too. A second signal ends it at once, without the log line. `SIGKILL` leaves no log line.[^cancelled]

While the command runs, the wrapper waits on a pipe that gets a byte for each signal, not in a blocking `wait4`. Python runs a signal handler only between bytecodes. A signal that arrived just before a blocking `wait4` stayed unhandled until the command ended, so a cancelled command could keep its slot. This happened about once in 1,200 cancellations on one busy CPU.[^wake]

## How a stopped script resumes

A stopped script keeps one `qrun` slot. It does not block another job that fits.
If you press Ctrl-Z before launch, `fg` makes `qrun` recheck capacity and wait for the one-second start gap.
A different job can start while the script is stopped, so the old check is no longer enough.[^launch]

For a script, launch starts when `qrun` asks the operating system to start the command.
From then on, `fg` resumes the existing job. It does not start a second copy.
The terminal sends Ctrl-Z to the whole foreground group. Sending a second stop from `qrun` can leave the script stuck after `fg`.[^terminal]

## If the wrapper exits first

Killing only the wrapper can leave its command running.
The first 64 bytes of a slot hold the child's PID, process group and session. Keep the trailing fields for older wrappers. Count each occupied slot once, regardless of old weights or a reduction in the current limit.
Later callers count the surviving command until it exits.
A kill between launch and recording the PID can still free the slot early.[^survivor]

## Measured usage

A background thread samples the resident memory of the command, its descendants and its process group with `/bin/ps` every half second. A single child's peak can miss parallel workers. Sampling can miss a brief spike. Neither the peak nor the run time changes the queue.[^cost]

`QRUN_HISTORY=0` disables sampling and the event key, not admission. The wrapper does not read, write or delete old prediction files under `qrun/history/`. With sampling enabled, the event key identifies the project and command without logging arguments. In Git, it uses the shared Git directory and the relative path within the checkout, so worktrees can share a key.[^project]

## Wait limit

A command gives up after `QRUN_MAX_WAIT` seconds, 600 by default, and exits 75 with its last waiting reason. A command can also exit 75, so look for `qrun: gave up` on stderr. `0` waits forever.
Invalid limits, including infinity, use the default. Retries share one wait limit. Ctrl-Z pauses the clock, but does not give the command a new budget. The sysctl and ps probes use at most the remaining wait as their timeout. A late resource check cannot start the command.
The command has not run, so a caller can report the reason or retry later. A hang in an agent tool call hides the reason.[^timeout]

## Why running commands are never paused

`qrun` had an opt-in `QRUN_SUSPEND=1` that paused newer commands at critical memory pressure. It was removed on 2026-12-22. The event log showed no use of it, timers in tests and agent tool calls keep running during a pause, and the stop and resume races needed about 150 lines. Critical pressure still blocks new commands.

## Event log

Each `qrun` and `qjust` command appends one JSON line to `~/.cache/codex-tmp/qrun/events.jsonl` after it frees its slot and terminal.
The log shows where queue time goes, so each tuned constant can be checked against real runs. `QRUN_EVENTS=0` turns it off.[^events]

- Field names follow the OpenTelemetry `process.*` conventions where one exists: `process.creation.time`, `process.command`, `process.exit.code` and `process.cpu.time`. Other fields use a `qrun.` prefix, because no standard name exists for queue wait or peak memory.
- `qrun.wait.causes` splits active waiting time by cause, such as `another command is starting`. `admission checks` covers probes, claims and startup.
- `qrun.admit.limit`, `qrun.admit.active` and `qrun.admit.reason` record the limit, the number of occupied slots before the grant and the reason for the limit.
- Older readers still get `qrun.weight` (1), `qrun.short` (false) and `qrun.admit.overlap_bytes` (null).
- `process.cpu.time` comes from `wait4`. It counts the command and the children it waited for.
- `qrun.memory.peak`, `qrun.sample.count` and `qrun.sample.seconds` come from the `ps` sampling. With sampling off, the peak is null and the count and seconds are 0.
- `qrun.sample.seconds` is the elapsed time around each sample, not CPU time. One sample took about 31 ms of CPU with 880 processes on macOS, so the log records this cost too.
- `qrun.timed_out` marks a command that gave up after its wait limit. Such a command has no run time.
- `qrun.cancelled` marks a command whose wait a signal ended. `qrun.signal` names the signal, and `qrun.wait.seconds` leaves out the time that the job was stopped. Such a command has no run time. If a signal ends a command that already runs, `qrun.signal` is set and `qrun.cancelled` is false.
- `qrun.error` holds the errno name, such as `ENOENT`, of a command that could not start. Such a command has no exit code and no run time.
- The log keeps no arguments or paths. It keeps the program name, the `just` recipe name and, when available, the event key.
- Each write is one `O_APPEND` line under 4 KiB, so concurrent wrappers do not mix lines. A failed write never changes the exit status and prints nothing, because callers read the command's own stderr.
- A full disk or a file-size limit can cut a line short. The next write then starts on a new line, so the cut line stays one bad line. The queries below set `ignore_errors = true`, so DuckDB reads that line as a row of nulls and does not stop.
- At 8 MiB the file becomes `events.1.jsonl`, and a new file starts. A lock and an inode check let only one of several wrappers rename the full file.

`qjust check` also appends the GNU parallel joblog row of each leg to `~/.cache/codex-tmp/check-legs.tsv`, after the start time of the run. The file is private, because its last column names changed paths. An empty `CHECK_LEG_LOG` turns this off. A failed write, or a target that is not a regular file, prints one `check:` warning and keeps the result.[^legs]

The first 286 events, from 2026-12-21 and 2026-12-22 on one Mac with 24 GB, showed why the swap check matters. Three commands that ran for 8 to 17 seconds made up about 22 of the 30 minutes of waiting. The old macOS warning limit of one job and high load caused those waits.

### Queries

DuckDB reads both files directly.

```sql
-- Wait and run time by command.
SELECT "process.command" AS command, "qrun.recipe" AS recipe, count(*) AS runs,
       round(sum("qrun.wait.seconds"), 1) AS wait_s,
       round(sum("qrun.run.seconds"), 1) AS run_s,
       count(*) FILTER ("qrun.timed_out") AS timeouts,
       count(*) FILTER ("qrun.cancelled") AS cancelled
FROM read_ndjson('~/.cache/codex-tmp/qrun/events*.jsonl', ignore_errors = true)
GROUP BY ALL ORDER BY wait_s DESC;

-- Wait by cause.
WITH causes AS (
  SELECT unnest("qrun.wait.causes")
  FROM read_ndjson('~/.cache/codex-tmp/qrun/events*.jsonl', ignore_errors = true))
SELECT cause, round(sum(seconds), 1) AS wait_s, count(*) AS runs
FROM (UNPIVOT causes ON COLUMNS(*) INTO NAME cause VALUE seconds)
GROUP BY cause ORDER BY wait_s DESC;

-- Observed memory, sampling time and CPU use by admission limit.
SELECT "qrun.admit.limit" AS slots, count(*) AS runs,
       max("qrun.memory.peak") AS max_peak_bytes,
       round(100 * sum("qrun.sample.seconds") / sum("qrun.run.seconds"), 1) AS sampling_pct,
       round(sum("process.cpu.time".user + "process.cpu.time".system)
             / sum("qrun.run.seconds"), 2) AS cores
FROM read_ndjson('~/.cache/codex-tmp/qrun/events*.jsonl', ignore_errors = true)
WHERE "qrun.memory.peak" IS NOT NULL
GROUP BY ALL ORDER BY slots;

-- Run time of each `qjust check` leg.
SELECT split_part(command, ' ', 2) AS leg, count(*) AS runs,
       round(median(runtime), 1) AS median_s, round(max(runtime), 1) AS max_s
FROM read_csv('~/.cache/codex-tmp/check-legs.tsv', delim = '\t', header = false,
  columns = {'run': 'BIGINT', 'seq': 'INT', 'host': 'VARCHAR', 'start': 'DOUBLE',
             'runtime': 'DOUBLE', 'send': 'INT', 'receive': 'INT',
             'exitval': 'INT', 'signal': 'INT', 'command': 'VARCHAR'})
GROUP BY leg ORDER BY median_s DESC;
```

Use these queries to check where queue time goes:

- A large `another command is starting` total shows the cost of the one-second start gap.
- Compare `cores` and `max_peak_bytes` across admission limits. A high `sampling_pct` means the wrapper spent a large fraction of run time in sampling calls.
- A large `an earlier command is waiting` total shows how much waiting the arrival order adds.

No telemetry SDK, daemon or dashboard is used. The wrapper runs `python3 -BIS` on every command, so it cannot import third-party packages, and an SDK import would add tens of milliseconds to each command.[^events]

[^entry]: `bin/qjust:2`, `bin/qrun:3`, `zshenv`, `scripts/qrun.py#main`, `scripts/qrun_capacity.py#capacity`.
[^wait]: `scripts/qrun_slots.py#reserve`.
[^order]: `scripts/qrun_order.py#Place`, `scripts/qrun_slots.py#_try_reserve`. Arrival order comes from [buildlock](../sources/buildlock.md).
[^project]: `scripts/qrun_events.py#_project`, `scripts/qrun_events.py#command_key`.
[^starts]: `scripts/qrun_slots.py#_probe_slot`, `scripts/qrun_slots.py#_try_reserve`.
[^capacity]: `scripts/qrun_capacity.py#_limits`, `scripts/qrun_capacity.py#_linux_limits`.
[^stall]: `scripts/qrun_capacity.py#_tasks_wait`, `tests/lib/test_qrun.py#test_high_load_limits_overlap_only_while_tasks_stall`. The samples come from the `CPU`, `CPL` and `PSI` records of `atop -P` on the Linux host. The waits come from the event log.
[^groups]: `scripts/qrun_capacity.py#_memory`, `scripts/qrun_capacity.py#_group_limits`.
[^mac]: `scripts/qrun_capacity.py#_mac_memory`, `scripts/qrun_capacity.py#SwapGrowth`, `tests/lib/test_qrun.py#test_mac_memory_warning_permits_overlap_while_swap_is_steady`, `tests/lib/test_qrun.py#test_mac_memory_warning_blocks_overlap_while_swap_grows`. The swap rule comes from [turnstile](https://turnstile.marginalutility.dev/pressure) (fetched 2026-12-22).
[^slots]: `scripts/qrun_slots.py#_try_reserve`, `scripts/qrun_slots.py#_refresh_legacy`, `chezmoi/.chezmoidata/codex.yaml` (`writable_roots`), `tests/qrun.bats:17`.
[^nested]: `bin/qjust:2`, `scripts/qrun.py#nested`.
[^launch]: `scripts/qrun.py#ScriptResume`, `scripts/qrun.py#run`, `scripts/qrun_slots.py#AdmissionStop`.
[^terminal]: `scripts/qrun.py#run`, `tests/lib/test_qrun.py#test_ctrl_z_stops_the_job_and_fg_resumes_it`.
[^survivor]: `scripts/qrun_monitor.py#_publish`, `scripts/qrun_slots.py#live_pid`, `tests/lib/test_qrun.py#test_slot_stays_locked_when_a_sigkill_ends_the_wrapper`.
[^research]: `~/.local/share/cheese/paulnsorensen-dotfiles/research/resource-aware-command-queue-prior-art/resource-aware-command-queue-prior-art.md`.
[^cost]: `scripts/qrun_monitor.py#tree_memory`, `scripts/qrun_monitor.py#Monitor`.
[^cancelled]: `scripts/qrun.py#Cancelled`, `scripts/qrun_events.py#_unstarted`, `tests/lib/test_qrun.py#test_events_record_a_cancelled_wait`, `tests/lib/test_qrun.py#test_a_cancelled_wait_excludes_the_stopped_time`.
[^wake]: `scripts/qrun.py#signal_pipe`, `tests/lib/test_qrun.py#test_a_signal_just_before_the_wrapper_blocks_reaches_the_command`.
[^timeout]: `scripts/qrun_slots.py#WaitBudget`, `scripts/qrun.py#seconds`, `tests/lib/test_qrun.py#test_max_wait_gives_up_with_the_last_reason`.
[^scope]: `scripts/qrun_order.py#Place`, `scripts/qrun_capacity.py#own_group`, `scripts/qrun_slots.py#_try_reserve`.
[^events]: `scripts/qrun_events.py#record`, `scripts/qrun_events.py#describe`, `scripts/qrun_slots.py#WaitBudget`.
[^legs]: `tests/check-affected.sh:68`, `tests/check-affected.bats:108`.

_Source: qrun implementation, process tests, prior-art research, event logs and atop history · Updated: 2026-12-28 · Supersedes: learned weights, zero-slot starts, short-command priority, backfill after ten seconds, a fixed memory cost per slot and a load limit without a stall check_
