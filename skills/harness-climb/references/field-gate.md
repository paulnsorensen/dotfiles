# Field gate

The field gate measures a merged change on later claude and codex sessions.
It reads every setting from the gate file in the merge commit. A working-tree edit or a PR body changes nothing.

## Gate file

`freeze` writes `harness-climb/gates/<thread>-r<n>.json` and commits it with the change:

- `thread`, `round`, `component` — identity of the round.
- Exactly one measurement: `targeted_query` (SQL) or `targeted_metric` (the reviewed dotfiles reference below). Both return `harness`, `sessionId`, and `value`. The gate averages `value` per session.
- `direction` — `lower` or `higher`. It says which way `value` must move for a gain.
- `guard_composite_version` — the guard set that applies. An unknown version gives `inconclusive`.
- `min_sessions`, `soak_days`, `sync_grace_days`, `token_per_gain` — gate thresholds.
- `intervention` — optional full commit SHA. Use it when an earlier PR merged the measured change. It must be an ancestor of the merge commit. The windows and the grace then use this commit instead of the merge commit.
- `target` and `lab` — only in the gate file of another repository. `target` names the repository. `lab` holds the lab verdict, the exit code of each check, the replay command, and each overridden check. A dotfiles gate file has neither key.

For a new query, use `--targeted-query` or `--targeted-query-file`. Scope it to `harness IN ('claude','codex')`. Both options always run the leakage check, even for a copy of the reviewed SQL.

On dotfiles, `--targeted-metric lone-read-turns` measures Claude tool turns only. The gate stores `targeted_metric` with exactly two fields: `id` is `lone-read-turns` and `blob` is `b5c7c85000f9948d255a56f74348aee1ae416bdf`. It stores no SQL, path, or command.

Freeze requires this blob at `skills/harness-climb/metrics/lone-read-turns.sql` with mode `100644` on both the base commit and `HEAD`. It dry-runs the verified Git bytes. The field gate checks the same path, mode, and blob at the merge commit and runs those bytes against the session database. Neither step reads the working copy. Do not supply commands or `--rows`. If verification fails, stop. Do not fall back to inline SQL.

## Windows

These rules apply to a dotfiles round. A tilth round reads another deploy log; see [Tilth target](#tilth-target). The rules on the session database, the versions, and the statistics apply to both.

- The after window starts at the first clean line of `sync-history.log` whose SHA contains the merge commit. It lasts `soak_days`. Each rule in this section reads `intervention` for the merge commit when the gate file sets it.
- No such line, and `now` is not past `sync_grace_days` after the merge commit time, gives `not-due`. The ledger stays `pending`.
- No such line after that grace gives `inconclusive` with reason `sync-late`.
- A sync later than `sync_grace_days` after the merge gives `inconclusive` with reason `sync-late`.
- Before the after window ends, the result is `not-due`.
- A sync inside the after window whose SHA lacks the merge commit gives `inconclusive` with reason `sync-regressed`. Every clone and worktree writes the log, so that line means a deploy dropped the change.
- A `not-due` result is never a ledger verdict.
- A session database with no `version` column gives `inconclusive` with reason `version-unavailable`.
- A session database without the `parent_session_id` and `context_tokens` columns gives `inconclusive` with reason `schema-outdated`. Run `uvx agent-session-analytics==0.2.1 ingest --force` to fix it.
- The before window ends where the after window starts. It begins `soak_days` earlier.
- The gate compares version lines, not releases. For both harnesses, a version line is the major and minor part: Claude `2.1.310` and `2.1.337` share `2.1`; Codex `0.166.0` and `0.166.1` share `0.166`. In round 1 of thread `harness`, no exact Claude release had `min_sessions` sessions in both windows.
- A version line change inside the two windows does not clip a window. The gate keeps the dominant line: the line with at least `min_sessions` sessions in both windows and the most sessions in total. It drops the sessions of other lines. With multiple lines and a dominant line, `version` names the selected line, `versions` lists all lines, and `excluded` counts dropped sessions.
- With multiple lines but no line with `min_sessions` in both windows, the result reports `versions` but not `version` or `excluded`. It gives `inconclusive` with reason `version-changed`.
- A session database that the gate cannot refresh gives `inconclusive` with reason `db-stale`.

## Statistics

The gate compares window means per harness with a Welch test at two standard errors.

- A target gain beyond two standard errors, with the guards intact, gives `keep`.
- A target move the wrong way beyond two standard errors gives `revert` with reason `target`.
- A guard regression gives `revert` and names the guard.
- A token rise larger than `token_per_gain` times the gain gives `revert` with reason `token-cost`.
- No target effect and a token drop beyond two standard errors gives `keep-cheaper`.
- No target effect and no token drop gives `inconclusive` with reason `no-effect`.
- Fewer than `min_sessions` in either window gives `inconclusive` with the counts.
- Tokens are never a guard. Codex records no permission denials or stop-hook blocks, so those guards are `n/a` for codex. `n/a` is never a pass.

The candidate verdict combines the two harness verdicts. `revert` beats `keep`, `keep` beats `keep-cheaper`, and anything else is `inconclusive`.

## Revert

A `revert` verdict sets `action` to `open-revert-pr`. The gate changes no branch, no HEAD, and no file. Open the revert PR through `/plate`. A human merges it.

## Tilth target

A gate file with `"target": "tilth"` belongs to a round on the tilth repository.

### Gate file home

`freeze --target tilth` commits the gate file to `harness-climb/gates/` of the tilth repository, in the PR of the change.
The field gate reads its settings from the merge commit. One merge then fixes the change and its gate together.
A gate file in dotfiles cannot do this: the tilth merge commit does not exist at freeze time, so the file cannot name it.
`ledger pending` finds the merge commit on tilth `main` from the gate file path, as it does for dotfiles.
The round state (`ledger.md`, `critic.json`, `lab.json`) stays in the dotfiles `.harness-climb/<thread>/`.

### Deploy signal

The host installs tilth from the nightly npm package at each sync.
The installed binary reports its build commit: `tilth --version` prints `0.0.0-experimental+<short sha>`.
Each sync appends `<epoch> <short sha>` to `tilth-history.log` beside `sync-history.log`.
A failed or aborted sync also writes the line, because it can install a new build.
The field gate resolves each SHA in the tilth checkout. Run `git fetch origin main` there first.

- The after window starts at the first log line whose build contains the merge commit.
- No such line, and `now` is not past `sync_grace_days` after the merge commit time, gives `not-due`.
- No such line after that grace gives `inconclusive` with reason `deploy-late`. A first line later than the grace gives the same result.
- A line that git cannot resolve to one commit stops the search for the first build. Inside the grace the result is `not-due`, because a fetch can resolve the line. After the grace it is `inconclusive` with reason `deploy-unknown`.
- An unresolved line inside the before window or the after window gives `inconclusive` with reason `deploy-unknown`. The gate does not guess what an unknown build contains.
- No log line at or before the start of the before window gives `inconclusive` with reason `deploy-history-short`. The gate cannot know which build ran then.
- A line inside the after window whose build lacks the merge commit gives `inconclusive` with reason `deploy-regressed`.
- A tilth build that reports no commit writes the line `<epoch> unknown`. The gate reads it as a build that git cannot resolve, so it never assumes that the last known build still runs.

The gate file is a frozen record, so the field gate reads it with the policy of today.
A target that the policy does not have gives `inconclusive` with reason `target-unknown`.
A component that the target no longer has gives `inconclusive` with reason `component-unknown`.
A gate whose lab ran with a test override gives `inconclusive` with reason `lab-override`.

### Confounding

Every nightly deploys all commits on tilth `main`, not only the round.
The gate lists the commits that entered or left the host build.
The range runs from the start of the before window to the end of the after window.
It drops the commits of the round itself.
A remaining commit that changes a path of the round's component gives `inconclusive` with reason `confounded`. The result lists these commits in `confounders`.
A commit that changes only other components, test files, in-source test modules, or documents does not count.
The freeze refuses a second unmeasured round on one component, so two rounds do not confound each other.

### Limits

- The confounding check reads paths, not behavior. A `tilth-core` commit can change the output of every tool, and the gate does not count it against a `tilth-search` round.
- A component that changes often on `main` gives `confounded` often. Keep other work on that component off `main` for the two windows, or accept the verdict.
- An in-source test module is a top-level `mod tests { ... }` behind a `#[cfg(test)]` guard line. `hc_rust.py` matches its braces and skips strings, comments, and char literals. It is not a Rust parser. A change is test-only when the file text outside the module is the same before and after. A file with no module that the scan can read has no test-only change, so every change to it counts as production code.
- An `inconclusive` verdict counts toward the stop after three rounds without a `keep`.
- The log records a build only at a sync. A manual install between two syncs is not in the log.
- The log names the `tilth` on the PATH of the sync. A harness that starts another binary is not covered.
- A session that starts before the sync keeps its old server process. A dotfiles round has the same limit.
- The first tilth round needs one log line that is older than its before window. Sync once after this change deploys, and let `soak_days` pass before the first tilth merge.
- The soak hold in dotfiles CI reads dotfiles gate files only. A tilth round does not hold a `claude-code` or `codex` pin bump. The dominant-version rule still applies.
