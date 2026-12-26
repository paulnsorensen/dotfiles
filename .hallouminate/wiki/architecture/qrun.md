# qrun foreground queue

`qrun` and `qjust` share a per-user limit across sessions and repositories.
Noninteractive zsh finds both wrappers in the dotfiles `bin/` directory. The wrappers use the Python 3 standard library.
A short probe can start while a build runs if both fit.
The goal is to avoid thrashing, not to keep CPUs idle.
The queue delays new commands. It never changes a job's worker count and never stops a running job. `qrun --help` lists the settings.[^entry]

## Why not use an existing tool

No tool we read measures the memory of each command on both macOS and Linux. [[architecture/qrun-alternatives]] compares six tools and says when to check them again. buildlock is the closest on Linux, and turnstile is the closest on macOS.[^research]

## In what order waiting commands start

Waiting `qrun` commands start in arrival order. If a slot is free but an earlier command still waits, a later command waits too, with the reason `an earlier command is waiting`.
This keeps free slots for a heavy command, so some capacity can stay unused for a while. Without the order, light commands could take each slot as it became free. On 2026-12-22 a `node` command gave up after ten minutes, while a `just build` that arrived almost six minutes later started after 15 seconds.[^order]

- While the first slot is busy, short commands can pass earlier long ones. A measured command that fits the spare memory beside that one slot can also pass. When the first slot opens, the oldest eligible waiter gets first turn. New short commands cannot replace the first job and keep a heavy build waiting indefinitely.[^overlap]
- If exactly one command holds the first slot, an ordinary one-slot job can pass long waiters after it spends ten seconds waiting **only for its turn**. Time blocked by capacity does not count. This gives earlier jobs about twenty chances to start before a later job uses a whole free slot. Without this rule a check spent 1,104 of its 1,800 seconds waiting for earlier commands despite fitting the limits. A job admitted this way can still delay a build until it finishes.[^order]
- A known small command needs no slot, so the order does not apply to it.
- Each waiter keeps a file named `wait.<arrival>.<pid>.<short or long>` in the private `qrun/` directory. It renews the file under the admission lock after each failed try, about twice a second. A file older than three seconds does not count, and the next waiter that finds a free slot removes it. A stopped or killed waiter can therefore delay others for only three seconds.
- A command that you resume with `fg` returns to its earlier place, because the file name keeps the arrival time.
- On Linux, a cgroup that is out of memory or under memory pressure admits no command at all. A command that waits for this holds up only later commands in the same cgroup, because its file names that cgroup. Any other limit of a cgroup holds up every caller. The limit counts all running commands, so a later command from another cgroup would keep the earlier one waiting.[^scope]
- A wrapper from an older checkout writes no file and ignores the order.[^order]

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

`qrun` uses the lowest limit it finds.
A one-minute load equal to the logical CPU count still permits overlap.
Excess load reduces the limit but never blocks the first command by itself.
Linux also checks CPU affinity, cgroup quotas and sustained CPU stalls.
Missing readings allow at most one job. They never override a known reason to block starts.[^capacity]

Linux checks host memory and each cgroup v2 ancestor, including the user slice.
A leaf can be unlimited while its parent is nearly full.
Compare each group's usage with its own `memory.high` and `memory.max`.
Credit half of the inactive file cache, not active pages.[^groups]

- Reserve one eighth of memory, up to 4 GiB. Block new starts at or below this reserve.
- Above the reserve, allow one job plus one more for every 3 GiB of headroom. Current usage already includes running jobs. See the measured exception below.
- Block new starts when memory stalls reach 5% over ten seconds. Check pressure even at a namespace root with no visible limits.[^groups]

macOS applies the same reserve and 3 GiB budget to the kernel's free-memory percentage, `kern.memorystatus_level`.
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
The first 64 bytes of a slot still contain only the child's PID, process group and session. Older wrappers read exactly three numbers. The weight, start time and state follow that prefix. Only the weight is still read. The other two fields stay because a wrapper from an older checkout rejects a record without them. A partial write can leave only the prefix. New callers wait rather than count a heavy command as one slot. A complete legacy record ends with a newline before byte 64.
Later callers count the surviving command until it exits.
A kill between launch and recording the PID can still free the slot early.[^survivor]

## Learned cost

Agents run arbitrary commands that nobody annotates, so `qrun` measures them. Bazel, ninja and task-spooler use declared weights, and GNU parallel uses fixed thresholds. Some newer tools also learn cost. [[architecture/qrun-alternatives]] lists them.[^research]

- A background thread sums the resident memory of the command, its descendants and its process group with `/bin/ps` every half second. `getrusage` reports only the largest child, so it misses parallel workers.[^cost]
- History keeps the last five peaks and run times under `~/.cache/codex-tmp/qrun/history/`. It stores a hash of the project directory and command line, not the arguments, which can contain credentials.
- In a Git repository, the project directory is the shared Git directory plus the path inside the checkout. All worktrees of a repository therefore share one history, but separate clones do not. Before 2026-12-25 the hash used the exact path, and each new worktree started with no history: 862 of 1,287 records held a single run. One `lint-markdown` waited 546 seconds to run for five.[^project]
- `qrun` accepts a Git directory only if it holds `HEAD`. The Codex sandbox mounts an empty `.git` for a moment, even in `/tmp`, and that changed the hash between two runs in the same directory.[^project]
- A command line that contains an absolute worktree path still has its own history.
- A short hash prefix limits the number of files to 4,096. A different full hash means a cache miss. Writers take turns so a simultaneous light run cannot erase a heavy one. A finished command releases the terminal and its slot before waiting for the history lock. Otherwise a busy writer can make the next command time out.
- Invalid history gives the command one slot. A failed sample teaches nothing, so a missing `ps` cannot make every command look small. A command that exits before the first sample still counts as a short run, even if it exits during terminal handoff. A final process scan can finish after the command exits. If the process table is valid but the job is gone, earlier peaks still count.
- A run that fails, or that a signal to `qrun` cancels, can stop at its first step. Its figures are therefore only a lower limit. They can raise the figures of the newest known run, but the failed run never counts as a run of its own and never pushes one out of the history. Without a known run, `qrun` keeps a failed run only if it needed more than one slot or 60 seconds. If you press Ctrl-C and the command exits 0, the run can still count as a success, because only the command gets that signal. Before 2026-12-25 a failed run counted like any other. After two quick failures, `just check` looked small and the next run skipped the queue. This happened to four runs, and two of them used 5.9 and 7.6 GB. A command that always fails therefore keeps its slot.[^failed]
- If the history contains at least two runs and all recorded runs stayed under 512 MiB and 15 seconds, the command starts at once without a slot. The command must also have run in the same checkout before. The first run in a new worktree can be much heavier, such as a build with an empty cache, so it takes a slot and other callers count it. For this check, the history keeps short hashes of the last 64 checkouts that ran the command.[^project]
- Any other known command counts one slot per 3 GiB of its largest recent peak. An unknown command counts one slot.
- A command can start alone even above the limit, or it would never start. A zero limit still blocks it.[^cost]
- A command is known to be short if the history contains at least two runs, all under 60 seconds, and it needs one slot. No CPU limit blocks a short command when exactly one other command runs. This covers load, CPU count, affinity, quota and CPU stalls. Without this rule, a ten-second command waits as long as the long one runs. Memory limits still apply, and a second short command waits.[^short]
- When just the first slot is occupied and its weight is one, a second command can use less than 3 GiB of headroom. Budget twice its largest measured peak, at least 1 GiB, in **every** memory scope after the reserve. A missing reading, memory pressure or a zero peak cannot grant this exception. The command still occupies one full slot. This prevents several starts from spending the same headroom.[^overlap]
- Use this budget for a known short command that ran in this checkout, or for five observations with at least four under 60 seconds and all under 120 seconds. On 2026-12-26 three waiters shared one history: four runs took at most seven seconds, one took 71 seconds, and none used more than 616 MiB (rounded). A single slower run had put them behind a three-slot build. The extra history lets them use spare memory without making them exempt from CPU limits.[^overlap]

`QRUN_HISTORY=0` turns learning off. The queue tests use it, so a repeated probe still meets the queue.[^cost]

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
- `qrun.wait.causes` splits the active wait by cause. A cause is the waiting reason without counts or scope, such as `another command is starting` or `memory headroom`. `admission checks` is the time that `qrun` spends probing, claiming and starting.
- `qrun.admit.limit`, `qrun.admit.active` and `qrun.admit.reason` record the limit, the running weight and the resource that set the limit when the command started. For a short command beside one other command, the limit includes the exception to the CPU limits.
- `qrun.admit.overlap_bytes` is the measured budget checked beside the first slot, or `null` when no such check applied. It is not a measurement of actual use or proof that the command would otherwise have waited.
- `qrun.short` is true if the history marked the command as short. Compare it with `qrun.run.seconds` to check the 60-second cut-off.
- `process.cpu.time` comes from `wait4`. It counts the command and the children it waited for.
- `qrun.memory.peak`, `qrun.sample.count` and `qrun.sample.seconds` come from the `ps` sampling. When learning is off, the peak is null and the count and seconds are 0.
- `qrun.sample.seconds` is the elapsed time around each sample, not CPU time. One sample took about 31 ms of CPU with 880 processes on macOS, so the log records this cost too.
- `qrun.timed_out` marks a command that gave up after its wait limit. Such a command has no run time.
- `qrun.cancelled` marks a command whose wait a signal ended. `qrun.signal` names the signal, and `qrun.wait.seconds` leaves out the time that the job was stopped. Such a command has no run time. If a signal ends a command that already runs, `qrun.signal` is set and `qrun.cancelled` is false.
- `qrun.error` holds the errno name, such as `ENOENT`, of a command that could not start. Such a command has no exit code and no run time.
- The log keeps no arguments and no paths. It keeps the program name, the `just` recipe name and the history key, which is a hash of the project directory and the command line.
- Each write is one `O_APPEND` line under 4 KiB, so concurrent wrappers do not mix lines. A failed write never changes the exit status and prints nothing, because callers read the command's own stderr.
- A full disk or a file-size limit can cut a line short. The next write then starts on a new line, so the cut line stays one bad line. The queries below set `ignore_errors = true`, so DuckDB reads that line as a row of nulls and does not stop.
- At 8 MiB the file becomes `events.1.jsonl`, and a new file starts. A lock and an inode check let only one of several wrappers rename the full file.

`qjust check` also appends the GNU parallel joblog row of each leg to `~/.cache/codex-tmp/check-legs.tsv`, after the start time of the run. The file is private, because its last column names changed paths. An empty `CHECK_LEG_LOG` turns this off. A failed write, or a target that is not a regular file, prints one `check:` warning and keeps the result.[^legs]

The first 286 events, from 2026-12-21 and 2026-12-22 on one Mac with 24 GB, led to the current rules. Three commands that ran for 8 to 17 seconds made up about 22 of the 30 minutes of waiting. The old macOS warning limit of one job and high load caused those waits. Pausing was never turned on.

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
- A large `an earlier command is waiting` total shows how much waiting the arrival order adds.

No telemetry SDK, daemon or dashboard is used. The wrapper runs `python3 -BIS` on every command, so it cannot import third-party packages, and an SDK import would add tens of milliseconds to each command.[^events]

[^entry]: `bin/qjust:2`, `bin/qrun:3`, `zshenv`, `scripts/qrun.py#main`, `scripts/qrun_capacity.py#capacity`.
[^wait]: `scripts/qrun_slots.py#reserve`.
[^order]: `scripts/qrun_order.py#Place`, `scripts/qrun_slots.py#_try_reserve`, `tests/lib/test_qrun.py#test_a_later_command_does_not_overtake_a_waiting_one`, `tests/lib/test_qrun.py#test_a_short_known_command_passes_a_waiting_one`, `tests/lib/test_qrun.py#test_a_stopped_or_killed_waiter_does_not_hold_up_others`. The idea comes from [buildlock](../sources/buildlock.md).
[^project]: `scripts/qrun_monitor.py#project`, `tests/lib/test_qrun.py#test_worktrees_of_one_repository_share_what_qrun_learned`, `tests/lib/test_qrun.py#test_an_empty_git_directory_does_not_change_the_history`.
[^starts]: `scripts/qrun_slots.py#_probe_slot`, `scripts/qrun_slots.py#_try_reserve`.
[^capacity]: `scripts/qrun_capacity.py#_limits`, `scripts/qrun_capacity.py#_linux_limits`.
[^groups]: `scripts/qrun_capacity.py#_memory`, `scripts/qrun_capacity.py#_group_limits`.
[^mac]: `scripts/qrun_capacity.py#_mac_memory`, `scripts/qrun_capacity.py#SwapGrowth`, `tests/lib/test_qrun.py#test_mac_memory_warning_permits_overlap_while_swap_is_steady`, `tests/lib/test_qrun.py#test_mac_memory_warning_blocks_overlap_while_swap_grows`. The swap rule comes from [turnstile](https://turnstile.marginalutility.dev/pressure) (fetched 2026-12-22).
[^short]: `scripts/qrun_slots.py#_try_reserve`, `scripts/qrun_monitor.py#cost`, `tests/lib/test_qrun.py#test_one_short_known_command_starts_beside_a_long_one_under_load`, `tests/lib/test_qrun.py#test_a_short_command_still_waits_for_memory`.
[^overlap]: `scripts/qrun_capacity.py#Limit`, `scripts/qrun_monitor.py#History`, `scripts/qrun_slots.py#_try_reserve`, `tests/lib/test_qrun.py#test_measured_job_uses_spare_memory_while_a_build_waits`, `tests/lib/test_qrun.py#test_backfill_does_not_take_the_released_primary_slot`.
[^slots]: `scripts/qrun_slots.py#_try_reserve`, `scripts/qrun_slots.py#_refresh_legacy`, `chezmoi/.chezmoidata/codex.yaml` (`writable_roots`), `tests/qrun.bats:17`.
[^nested]: `bin/qjust:2`, `scripts/qrun.py#nested`.
[^launch]: `scripts/qrun.py#ScriptResume`, `scripts/qrun.py#run`, `scripts/qrun_slots.py#AdmissionStop`.
[^terminal]: `scripts/qrun.py#run`, `tests/lib/test_qrun.py#test_ctrl_z_stops_the_job_and_fg_resumes_it`.
[^survivor]: `scripts/qrun_monitor.py#_publish`, `scripts/qrun_slots.py#live_pid`, `scripts/qrun_slots.py#_record_weight`, `tests/lib/test_qrun.py#test_slot_stays_locked_when_a_sigkill_ends_the_wrapper`.
[^research]: `~/.local/share/cheese/paulnsorensen-dotfiles/research/resource-aware-command-queue-prior-art/resource-aware-command-queue-prior-art.md`.
[^cost]: `scripts/qrun_monitor.py#History`, `scripts/qrun_monitor.py#tree_memory`, `tests/lib/test_qrun.py#test_history_records_the_peak_of_the_whole_command_tree`, `tests/lib/test_qrun.py#test_a_heavy_command_takes_one_slot_per_3_gib`.
[^failed]: `scripts/qrun_monitor.py#_after_failure`, `tests/lib/test_qrun.py#test_quick_failures_do_not_make_a_command_look_small`, `tests/lib/test_qrun.py#test_a_failed_run_can_only_raise_the_learned_cost`.
[^cancelled]: `scripts/qrun.py#Cancelled`, `scripts/qrun_events.py#_unstarted`, `tests/lib/test_qrun.py#test_events_record_a_cancelled_wait`, `tests/lib/test_qrun.py#test_a_cancelled_wait_excludes_the_stopped_time`.
[^wake]: `scripts/qrun.py#signal_pipe`, `tests/lib/test_qrun.py#test_a_signal_just_before_the_wrapper_blocks_reaches_the_command`.
[^timeout]: `scripts/qrun_slots.py#WaitBudget`, `scripts/qrun.py#seconds`, `tests/lib/test_qrun.py#test_max_wait_gives_up_with_the_last_reason`.
[^scope]: `scripts/qrun_order.py#blocker`, `scripts/qrun_capacity.py#own_group`, `tests/lib/test_qrun.py#test_a_group_that_admits_nothing_holds_up_only_itself`, `tests/lib/test_qrun.py#test_commands_outside_a_full_group_do_not_overtake_it`, `tests/lib/test_qrun.py#test_which_waiting_commands_hold_up_another`.
[^events]: `scripts/qrun_events.py#record`, `scripts/qrun_events.py#describe`, `scripts/qrun_slots.py#WaitBudget`.
[^legs]: `tests/check-affected.sh:68`, `tests/check-affected.bats:108`.

_Source: qrun implementation, cross-repository process tests, the prior-art research of 2026-12-17 and 2026-12-22, and the event logs of 2026-12-21 to 2026-12-25 · Updated: 2026-12-26 · Supersedes: one slot per command, unbounded waits, flat numbered slots, unconditional start spacing, manual stop delivery in scripts, the macOS warning stop, the macOS warning limit of one job, `QRUN_SUSPEND`, starts in no fixed order, and history for each exact directory_
