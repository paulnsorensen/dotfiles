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
The first 64 bytes of a slot still contain only the child's PID, process group and session. Older wrappers read exactly three numbers. The weight, start time and state follow that prefix. A partial write can leave only the prefix. New callers wait rather than count a heavy command as one slot. A complete legacy record ends with a newline before byte 64. If the clock moves back, admission still counts the weight. The monitor ignores future times when it decides which command to pause.
Later callers count the surviving command until it exits.
A kill between launch and recording the PID can still free the slot early.[^survivor]

## Learned cost

No build tool we checked learns a command's cost. Bazel, ninja and task-spooler use declared weights, and GNU parallel uses fixed thresholds. `qrun` measures instead, because agents run arbitrary commands that nobody annotates.[^research]

- A background thread sums the resident memory of the command, its descendants and its process group with `/bin/ps` every half second. `getrusage` reports only the largest child, so it misses parallel workers.[^cost]
- History keeps the last five peaks and run times under `~/.cache/codex-tmp/qrun/history/`. It stores a hash of the working directory and command line, not the arguments, which can contain credentials.
- A short hash prefix limits the number of files to 4,096. A different full hash means a cache miss. Writers take turns so a simultaneous light run cannot erase a heavy one. A finished command releases the terminal and its slot before waiting for the history lock. Otherwise a busy writer can make the next command time out.
- Invalid history gives the command one slot. A failed sample teaches nothing, so a missing `ps` cannot make every command look small. A command that exits before the first sample still counts as a short run, even if it exits during terminal handoff. A final process scan can finish after the command exits. If the process table is valid but the job is gone, earlier peaks still count.
- If the history contains at least two runs and all recorded runs stayed under 512 MiB and 15 seconds, the command starts at once without a slot.
- Any other known command counts one slot per 3 GiB of its largest recent peak. An unknown command counts one slot.
- A command can start alone even above the limit, or it would never start. A zero limit still blocks it.[^cost]

`QRUN_HISTORY=0` turns learning off. The queue tests use it, so a repeated probe still meets the queue.[^cost]

## Wait limit

A command gives up after `QRUN_MAX_WAIT` seconds, 600 by default, and exits 75 with its last waiting reason. `0` waits forever.
Invalid limits, including infinity, use the default. Retries share one wait limit. Ctrl-Z pauses the clock, but does not give the command a new budget. The sysctl and ps probes use at most the remaining wait as their timeout. A late resource check cannot start the command.
The command has not run, so a caller can report the reason or retry later. A hang in an agent tool call hides the reason.[^timeout]

## Pausing at critical memory pressure

With `QRUN_SUSPEND=1`, a job leader's wrapper pauses its command group with SIGSTOP when the limit falls to zero.
Like Buck2, it never pauses the oldest running command, so one command always finishes.
The oldest paused command resumes when it fits, or when no other command is running. This lets admitted jobs finish even at zero capacity. New jobs that need a slot still wait.
The wrapper ignores its own pressure stop, so the shell does not see a Ctrl-Z. An external SIGCONT can arrive before the wrapper sees that stop. When it observes a resume, the wrapper clears the pending stop so the next user stop reaches the shell. If the system combines both events before the wrapper can observe the resume, it cannot distinguish the two stops. On cancellation or shutdown, the wrapper releases only a group it paused. Otherwise a stopped command cannot act on a termination signal.
If SIGKILL ends the wrapper and leaves a stopped process group orphaned, Linux can send the group SIGHUP and SIGCONT. A command with the default SIGHUP action exits.
It is opt-in because timers in tests and agent tool calls keep running while a command is paused.[^suspend]

## Event log

Each `qrun` and `qjust` command appends one JSON line to `~/.cache/codex-tmp/qrun/events.jsonl` after it frees its slot and terminal.
The log shows where queue time goes, so each tuned constant can be checked against real runs. `QRUN_EVENTS=0` turns it off.[^events]

- Field names follow the OpenTelemetry `process.*` conventions where one exists: `process.creation.time`, `process.command`, `process.exit.code` and `process.cpu.time`. Other fields use a `qrun.` prefix, because no standard name exists for queue wait or peak memory.
- `qrun.wait.causes` splits the active wait by cause. A cause is the waiting reason without counts or scope, such as `another command is starting` or `memory headroom`. `admission checks` is the time that `qrun` spends probing, claiming and starting.
- `qrun.admit.limit`, `qrun.admit.active` and `qrun.admit.reason` record the limit, the running weight and the resource that set the limit when the command started.
- `process.cpu.time` comes from `wait4`. It counts the command and the children it waited for.
- `qrun.memory.peak`, `qrun.sample.count` and `qrun.sample.seconds` come from the `ps` sampling. When learning is off, the peak is null and the count and seconds are 0.
- `qrun.sample.seconds` is the elapsed time around each sample, not CPU time. One sample took about 31 ms of CPU with 880 processes on macOS, so the log records this cost too.
- `qrun.timed_out` marks a command that gave up after its wait limit. Such a command has no run time.
- `qrun.error` holds the errno name, such as `ENOENT`, of a command that could not start. Such a command has no exit code and no run time.
- The log keeps no arguments and no paths. It keeps the program name, the `just` recipe name and the history key, which is a hash of the directory and the command line.
- Each write is one `O_APPEND` line under 4 KiB, so concurrent wrappers do not mix lines. A failed write never changes the exit status and prints nothing, because callers read the command's own stderr.
- A full disk or a file-size limit can cut a line short. The next write then starts on a new line, so the cut line stays one bad line. The queries below set `ignore_errors = true`, so DuckDB reads that line as a row of nulls and does not stop.
- At 8 MiB the file becomes `events.1.jsonl`, and a new file starts. A lock and an inode check let only one of several wrappers rename the full file.

`qjust check` also appends the GNU parallel joblog row of each leg to `~/.cache/codex-tmp/check-legs.tsv`, after the start time of the run. The file is private, because its last column names changed paths. An empty `CHECK_LEG_LOG` turns this off. A failed write, or a target that is not a regular file, prints one `check:` warning and keeps the result.[^legs]

The first real events on macOS showed `qrun.admit.limit` 1 with the reason `macOS memory warning` at 29% free memory. The warning rule in [CPU allocation and memory](#cpu-allocation-and-memory) therefore stops all overlap on that machine while the warning lasts.

### Queries

DuckDB reads both files directly.

```sql
-- Wait and run time by command.
SELECT "process.command" AS command, "qrun.recipe" AS recipe, count(*) AS runs,
       round(sum("qrun.wait.seconds"), 1) AS wait_s,
       round(sum("qrun.run.seconds"), 1) AS run_s,
       count(*) FILTER ("qrun.timed_out") AS timeouts
FROM read_ndjson('~/.cache/codex-tmp/qrun/events*.jsonl', ignore_errors = true)
GROUP BY ALL ORDER BY wait_s DESC;

-- Wait by cause.
WITH causes AS (
  SELECT unnest("qrun.wait.causes")
  FROM read_ndjson('~/.cache/codex-tmp/qrun/events*.jsonl', ignore_errors = true))
SELECT cause, round(sum(seconds), 1) AS wait_s, count(*) AS runs
FROM (UNPIVOT causes ON COLUMNS(*) INTO NAME cause VALUE seconds)
GROUP BY cause ORDER BY wait_s DESC;

-- Predicted slots against measured need, sampling cost and cores used.
SELECT "qrun.weight" AS predicted,
       ceil("qrun.memory.peak" / 3221225472) AS needed, count(*) AS runs,
       round(100 * sum("qrun.sample.seconds") / sum("qrun.run.seconds"), 1) AS sampling_pct,
       round(sum("process.cpu.time".user + "process.cpu.time".system)
             / sum("qrun.run.seconds"), 2) AS cores
FROM read_ndjson('~/.cache/codex-tmp/qrun/events*.jsonl', ignore_errors = true)
WHERE "qrun.memory.peak" IS NOT NULL
GROUP BY ALL ORDER BY predicted;

-- Commands that skipped the queue but passed a small-command limit.
SELECT "process.command", "qrun.recipe", "qrun.memory.peak", "qrun.run.seconds"
FROM read_ndjson('~/.cache/codex-tmp/qrun/events*.jsonl', ignore_errors = true)
WHERE "qrun.weight" = 0
  AND ("qrun.memory.peak" >= 536870912 OR "qrun.run.seconds" >= 15);

-- Run time of each `qjust check` leg.
SELECT split_part(command, ' ', 2) AS leg, count(*) AS runs,
       round(median(runtime), 1) AS median_s, round(max(runtime), 1) AS max_s
FROM read_csv('~/.cache/codex-tmp/check-legs.tsv', delim = '\t', header = false,
  columns = {'run': 'BIGINT', 'seq': 'INT', 'host': 'VARCHAR', 'start': 'DOUBLE',
             'runtime': 'DOUBLE', 'send': 'INT', 'receive': 'INT',
             'exitval': 'INT', 'signal': 'INT', 'command': 'VARCHAR'})
GROUP BY leg ORDER BY median_s DESC;
```

Each query checks one tuned constant:

- A large `another command is starting` total questions the one-second start gap.
- A difference between predicted and needed slots questions the 3 GiB slot size.
- A row from the fourth query questions the 512 MiB and 15 s cut-off for skipping the queue.
- A low `cores` value on a long build shows a command that does not use the CPUs it was admitted for. A high `sampling_pct` shows that the memory sampling itself is expensive.

No telemetry SDK, daemon or dashboard is used. The wrapper runs `python3 -BIS` on every command, so it cannot import third-party packages, and an SDK import would add tens of milliseconds to each command.[^events]

[^entry]: `bin/qjust:2`, `bin/qrun:3`, `zshenv:72-84`, `chezmoi/dot_config/mise/config.toml:81`, `scripts/qrun_capacity.py:20`.
[^wait]: `scripts/qrun_slots.py:370`.
[^starts]: `scripts/qrun_slots.py:205`, `scripts/qrun_slots.py:238`, `tests/lib/test_qrun.py:2023`.
[^capacity]: `scripts/qrun_capacity.py:25`, `scripts/qrun_capacity.py:137`.
[^groups]: `scripts/qrun_capacity.py:114`, `scripts/qrun_capacity.py:173`.
[^mac]: `scripts/qrun_capacity.py:48`, `tests/lib/test_qrun.py:1593`, `tests/lib/test_qrun.py:1641`, `tests/lib/test_qrun.py:2219`.
[^slots]: `scripts/qrun_slots.py:238`, `scripts/qrun_slots.py:318`, `scripts/qrun_slots.py:370`, `tests/lib/test_qrun.py:1339`, `chezmoi/.chezmoidata/codex.yaml:41-55`, `tests/qrun.bats:17`.
[^nested]: `bin/qjust:2`, `scripts/qrun.py:234`.
[^launch]: `scripts/qrun.py:49`, `scripts/qrun.py:70`, `scripts/qrun.py:257`, `scripts/qrun_slots.py:77`, `tests/lib/test_qrun.py:2007`.
[^terminal]: `scripts/qrun.py:160`, `tests/lib/test_qrun.py:1889`, `tests/lib/test_qrun.py:929`, `tests/lib/test_qrun.py:2068`.
[^survivor]: `tests/lib/test_qrun.py:599`, `tests/lib/test_qrun.py:573`, `scripts/qrun_monitor.py:277`, `scripts/qrun_slots.py:39`, `tests/lib/test_qrun.py:1832`, `tests/lib/test_qrun.py:1813`.
[^research]: `~/.local/share/cheese/paulnsorensen-dotfiles/research/resource-aware-command-queue-prior-art/resource-aware-command-queue-prior-art.md`.
[^cost]: `tests/lib/test_qrun.py:1066`, `tests/lib/test_qrun.py:883`, `scripts/qrun_monitor.py:59`, `scripts/qrun_monitor.py:179`, `scripts/qrun_slots.py:238`, `scripts/qrun.py:257`, `tests/lib/test_qrun.py:1104`, `tests/lib/test_qrun.py:1150`.
[^timeout]: `tests/lib/test_qrun.py:681`, `scripts/qrun_slots.py:334`, `scripts/qrun_slots.py:370`, `scripts/qrun.py:248`, `tests/lib/test_qrun.py:617`, `tests/lib/test_qrun.py:651`.
[^suspend]: `scripts/qrun_monitor.py:326`, `tests/lib/test_qrun.py:1214`, `scripts/qrun_monitor.py:350`, `tests/lib/test_qrun.py:1210`, `scripts/qrun_monitor.py:370`, `scripts/qrun_monitor.py:409`, `scripts/qrun.py:96`, `tests/lib/test_qrun.py:1169`, `tests/lib/test_qrun.py:1264`.
[^events]: `scripts/qrun_events.py:29`, `scripts/qrun_events.py:81`, `scripts/qrun_slots.py:352`, `scripts/qrun.py:299`, `tests/lib/test_qrun.py:541`, `tests/lib/test_qrun.py:581`, `tests/lib/test_qrun.py:597`.
[^legs]: `tests/check-affected.sh:68`, `tests/check-affected.bats:108`.

_Source: qrun implementation, cross-repository process tests, the prior-art research of 2026-12-17 and the event-log work of 2026-12-20 · Updated: 2026-12-20 · Supersedes: one slot per command, unbounded waits, flat numbered slots, unconditional start spacing, manual stop delivery in scripts and the macOS warning stop_
