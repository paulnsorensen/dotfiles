# Test Suite Performance

The Bats suite is dominated by repeated integration setup, not by insufficient runner parallelism. On a 15-core macOS host, 1,246 tests took 239–265 seconds with 15 jobs; 8 jobs regressed to 334 seconds and 30 jobs took 266 seconds. Keep the CPU-count default and shorten the work inside tests before tuning job count.[^1]

## Highest-payoff targets

### Stop full Claude/OMP assembly in narrow chezmoi tests

`tests/chezmoi-wiring.bats` took 159 seconds alone. Nine early tests invoke the complete `chezmoi/.sync` orchestration while asserting only config preservation, source selection, or two legacy-symlink cases.[^2] Every successful invocation rebuilds the registry-selected Claude and OMP exact trees before the mocked `chezmoi apply`; the source functions stage, copy, delete, and replace those trees.[^3]

The implementation extracts config/bootstrap/migration logic into sourced functions and tests those seams directly. One end-to-end `.sync` test retains ordering and apply coverage, using a per-test source destination so the file can parallelize safely.[^4]

### Remove the hook-sync serialization defect

`tests/agents-hooks-sync.bats` previously took 44 seconds and serialized 79 tests because `hook_codex_apply` used `mktemp ".../hook-sync.XXXXXX.toml"`; BSD `mktemp` does not randomize that template when `XXXXXX` is not the suffix.[^5] The implementation uses trailing `XXXXXX`, removes file serialization, and caches registry JSON at file scope instead of running `yq` plus harness filtering in every setup.[^6]

### Reduce repeated package-script setup

`tests/packages.bats` previously took 35 seconds alone. Its 52 tests each wrote seven executable mocks, and 32 executed the entire package sync script.[^7] Immutable mock executables now initialize in `setup_file` and copy into each isolated sandbox; representative normal, upgrade, and failure paths retain full integration coverage.

## Second wave

- `teardown_test_env` now tries `rm -rf` first, then uses `chmod -R` and retries only after failure. A few Go/prek caches can still require the fallback.[^8]
- Workflow parsing is cached by path in `tests/workflows/harness.mjs`; each execution still receives a fresh VM context.
- `wt-sweep` and `disk-guard` copy a plain Git seed before adding linked worktrees. Each remote-backed copy gets its own bare origin. A linked seed would retain absolute paths to another test.[^fixture-copies]
- Pytest's read-only shipped-manifest fixtures are module-scoped; repeated setup previously cost roughly one second per case.[^9]

## Private test fixtures and CI weights (2026-12-11)

Bats owns the temporary directory for each run. Resolve the chezmoi shim before replacing `HOME`. Do not sweep other runs by PID: a sandbox can deny a probe of a live process. Analytics ingests once per file. Each report gets a writable copy of the database and logs, not links to shared files.[^fixture-copies]

Keep the real mount check in cleanup tests. Fixtures can add mounts but cannot hide one. macOS reads the native mount table. Linux uses `/proc`. A failed mount check cannot authorize deletion.[^native-probes]

On macOS, `lsof` can exit successfully and omit entire processes. Verify the working directory of each process in the final `ps` list, including processes that started during the scan. Exclude only the `ps` command that the guard started and waited for. If a directory is missing or its identity is uncertain, `wt-sweep` keeps the worktree and `disk-guard` keeps its caches. Check directory identity as well as names: the same directory can appear under both `/Users` and `/System/Volumes/Data/Users`.[^native-probes]

Refresh the weights from all four JUnit artifacts of the same CI run. Run 48938367573 reported 152.64 seconds of test time for analytics, which had a weight of 3. The scheduler adds these weights, not elapsed job times. Recheck them after changing fixture costs. It uses the median for a new file until the next refresh.[^weights-december]

[^fixture-copies]: tests/setup_suite.bash:3-17; tests/test_helper.bash:43-72; tests/analytics-skill-scripts.bats:17-42; tests/wt-sweep.bats:81-106; tests/disk-guard.bats:66-81.
[^native-probes]: scripts/disk-guard-prune.py:13-21,52-122; bin/lib/worktree.sh:22 (wt_parse_lsof_cwds, wt_load_process_cwds, wt_process_cwd_inside); tests/worktree-lib.bats:47; tests/disk-guard.bats and tests/wt-sweep.bats, macOS omitted-PID cases.
[^weights-december]: tests/shard-weights.tsv; tests/lib/shard.sh:24-62; GitHub Actions run 48938367573, artifacts `bats-timings-1` through `bats-timings-4`.

*Source: PR #1821, native macOS process checks · Updated: 2026-12-12*

## CI gate coverage

GitHub CI's `test` job is a 4-way shard matrix running `just test --shard N/4` (Bats); `just test-python` (agent-profile pytest) and `just smoke` (Node workflow tests) run in a separate `test-extras` job. The workflow-smoke test asserts those exact recipes so deleting one fails before merge.[^10] See "CI wait: sharding and the prek setup defect" below for the measurements behind that layout.

## Implemented results (2026-07-25)

The speed changes reduced a warm full Bats run from the 256.02-second pre-change median to 169.03 seconds, saving 86.99 seconds (34.0%). A final `just check` completed in 155.25 seconds with all 1,251 Bats tests and 152 workflow smoke tests passing.[^result-gate]

- Chezmoi wiring fell from 231.54 to 26.51 seconds after config/migration seams moved into `.sync-lib.sh`; the retained production `.sync` end-to-end run covers all seven exact-tree categories, external vendoring, agent frontmatter, and executable hook attributes.[^result-chezmoi]
- Hook sync fell from 46.76 seconds to an uncontended 18.31 seconds by fixing BSD `mktemp` templates and removing file serialization.[^result-hooks]
- Package tests fell from 39.03 to 27.97 seconds by constructing immutable mock executables once per file and copying them into each sandbox.[^result-packages]
- Workflow smoke fell from 0.50 to 0.37 seconds by caching compilation while retaining a fresh VM context per run.[^result-workflows]
- Canonical-permission pytest fell from 9.71 to 4.90 seconds by making shipped-manifest fixtures module-scoped.[^result-pytest]

The full agent-profile pytest result remains the same known baseline: 903 passed, 2 skipped, and four Serena-contract failures; the speed diff did not change those failing tests.[^result-pytest-baseline]

[^result-gate]: Local benchmark, 2026-07-25: `/usr/bin/time -p just test`; `/usr/bin/time -p just check`.
[^result-chezmoi]: .sync-lib.sh:31-149; chezmoi/.sync:32-50; tests/chezmoi-wiring.bats:717-798
[^result-hooks]: agents/hooks/lib.sh:278-306,349-364,410-448; tests/agents-hooks-sync.bats:17-49
[^result-packages]: tests/packages.bats:12-44
[^result-workflows]: tests/workflows/harness.mjs:6,149-169; tests/workflows/harness.test.mjs:50-69
[^result-pytest]: agent-profile/tests/test_canonical_permissions.py:96-118
[^result-pytest-baseline]: Local benchmark, 2026-07-25: `uv run pytest -q`; identical failures before and after the speed changes.

## First-exec inode tax (2026-07-31, cause corrected 2026-08-01)

macOS charges a large one-off cost on first exec of a new executable inode — measured median 574 ms fresh-inode vs 22 ms same-inode repeat. (Cause: see "Mechanism: what this is not" below — this is *not* confirmed to be Gatekeeper/XProtect assessment.) A test file that writes or copies mock executables per test pays that tax per mock per test. `cp -p` from a `setup_file` master creates new inodes, so the 2026-07-25 packages fix (build once, copy per test) did not remove the cost. Evidence: xtrace timestamps on one solo `packages.bats` test showed each mock's *first* invocation slow (`brew tap` 175 ms, `mise install` 229 ms, one-shot `curl|sh` 318 ms) with repeats fast; the file summed 661 s of the suite's 1,826 s duration-sum (70 tests, 9.4 s avg under 15-job load, 2.06 s solo).[^12]

Fix pattern (implemented in `tests/packages.bats`): **symlink** the `setup_file`-built mocks into each test's `MOCK_BIN` instead of copying — exec through a symlink assesses the shared target inode once per suite run. Invariants the pattern depends on:

- Every mock writer must `rm -f` its target before `cat >`: writing through a symlink truncates the shared master and corrupts concurrently running tests. This includes inline `cat > "$MOCK_BIN/…"` sites in test bodies, not just the `write_mock_*` helpers.
- Shared mocks must resolve log paths from the environment at runtime (escaped `\$VAR` in heredocs), never baked in at write time — `write_mock_sh`/`write_mock_mise` previously baked `$TEST_HOME` paths via unquoted heredoc delimiters.
- Tests that simulate a missing tool via `rm -f "$MOCK_BIN/x"` still work (removes the symlink); the shared master dir must therefore never be added to `PATH`.

Result: the whole file runs in 7–10 s at 15 jobs; the full Bats leg fell from 247 s to ~155 s. The same pattern applied to `tests/sync-orchestrator.bats` (renamed from `sync-rollback.bats` — the rollback subsystem it was named for was deleted in the chezmoi consolidation; the file tests the live `.sync` orchestrator) took it from 104 s duration-sum (13 tests, ~8 s avg under load) to 3.3–3.6 s for the whole file. Remaining files with the same per-test executable-writing shape (turn-budget-guard, tool-reroute, git-guard, local-llm, sensitive-file-guard) were all converted on 2026-08-01. chezmoi-wiring's end-to-end apply test measured 57.6 s and, later, 173.8 s solo — both cold runs; warm (its `run_onchange_*` scripts skip on a second run), the whole file runs in 18 s, so no single file bounds the parallel tail — the cost is aggregate across files. Measured impact of the five conversions: full 15-job suite, two warm runs per arm, before 106 s/116 s vs after 88 s/94 s (~18%). Per-file solo duration-sum gains overstate suite impact: under 15-way parallelism a ~44 s duration-sum saving amortizes to a fraction of that in wall time, and an uncontrolled single-shot A/B (no warm-run control) measured 113 s vs 113 s — no gain, purely from cold-then-warm ordering.

External research (2026-07-31, cited long-form under the durable corpus's `research/bats-parallel-overhead/` and `research/macos-first-exec-assessment/`): bats-core evaluates each `.bats` file n+1 times — one counting pass plus a fresh child process per `@test` that re-sources the whole file — so heavy top-level file code multiplies by test count; GNU parallel's dispatch floor is 3–10 ms/job (negligible here); no faster dispatcher exists in bats-core (rush/jobserver requests unimplemented).

### Mechanism: what this is not (2026-08-01)

`log stream --predicate 'process == "syspolicyd" || process == "XprotectService"'` ran across a 20-exec window of fresh-inode bash scripts: **no detectable syspolicyd/XProtect activity** — `GK performScan` counts stayed flat at 0–7/sec with no spike aligned to any exec. A Mach-O positive control, run in the same window, *did* fire the full pipeline (`GK performScan`, CFNetwork notarization round-trip, XprotectService AnalysisService activation), costing 1.4–2.6 s per fresh-content binary — confirming the instrumentation was valid and the bash negative is a real negative, not a broken probe.

Nuance: `cp` copies of an already-Apple-signed Mach-O (`/bin/echo`) cost only ~1.2–1.7 ms — fresh *content* triggers Gatekeeper, not merely a fresh inode. The bash fresh-vs-same delta is large and reproducible (20/20 interleaved trials, fresh slower every time), but its magnitude tracked ambient system load (145 ms to 2.6 s per exec across batches) — consistent with contention on a shared exec-policy IPC path rather than a fixed per-inode assessment.<speculative>

Conclusion: keep the symlink pattern — it is justified by the measured timing win. Do **not** attribute that win to Gatekeeper/XProtect. Do **not** run `spctl developer-mode enable-terminal` on this evidence; it is confirmed only to affect Mach-O scanning, and its effect on whatever slows fresh bash execs is unverified.

Caveat: the test host had severe ambient syspolicyd noise (~128,600 log lines in under 5 minutes, continuous `Unable to initialize qtn_proc: 3` errors, present before and between tests). Whether a quiet host would show a smaller bash delta is <don't know>.

## Gate layout and env leak (2026-07-31)

The July 2026 gate included `lint-fix`; that mutating layout is historical, not the current verification command.[^13]
`just check` now selects affected read-only legs and dispatches them concurrently through GNU parallel.
`just check --all` runs all seven legs; `lint-fix` remains an explicit, separate command.[^gate-20261013]
`just lint` also runs its four independent read-only dependencies concurrently through `[parallel]`.
This removes serial lint execution in CI without adding jobs or changing test-worker defaults.[^lint-20261013]

`packages.bats` `setup()` now unsets `DOTFILES_DEV`: leaked as `true` from the invoking shell, `heal_missing_cask_apps` (#569) runs `brew list --cask` on the cache-hit path on Darwin, failing the two cache-skip tests on dev machines while Linux CI stays green (the heal is Darwin-only). Tests opt in explicitly.

## macOS fixture-path normalization (2026-08-06)

macOS commonly supplies `TMPDIR` with a trailing slash. `tests/test_helper.bash` appends another separator when constructing `TEST_HOME`, while child scripts such as `.sync` derive their working directory with `pwd`, which collapses repeated separators. Tests that compare emitted absolute paths must derive the expected path from `pwd` after entering the fixture directory; do not skip these platform-independent behaviors on macOS.[^14]

[^14]: tests/test_helper.bash:10; .sync:11; tests/sync-orchestrator.bats:396-404

## CI wait: sharding and the prek setup defect (2026-09-12)

PR #964 cut the median pull-request wait from 518.5 seconds to 88 seconds. The two changes were not equal, and the smaller one was the obvious one.

**The dominant cost was one test file, invisible on macOS.** `tests/git-hooks.bats` ran `prek install-hooks` in `setup()`, which Bats re-runs before every test; each test also gets a fresh `$TEST_HOME`. On a cold ubuntu runner that rebuilt every hook environment 12 times, at 82-90 seconds each: 1,028.9 seconds of the suite's 1,283.2 seconds of measured CI cost, or **80.2%**. The same file cost 4.74 seconds on a developer macOS host, where the shell exports a persistent warm `PREK_HOME` (`zsh/core.zsh`) — a 217x platform divergence that hid the defect from every local benchmark in this page's earlier sections.

Fix: build the hook environments once in `setup_file()` into a file-scoped `PREK_HOME` under `BATS_FILE_TMPDIR`, keeping per-test `$TEST_HOME`, git repo, and `prek install -f` isolation. The file fell to 1.6 seconds in CI (134.6 to 4.98 seconds measured locally with the ambient `PREK_HOME` unset). Deliberate tradeoff: a warm-shell local run of that file got ~2 seconds *slower*, because the throwaway cache can no longer reuse the developer's real one. That is accepted — reusing an ambient cache would make `prek install-hooks succeeds without errors` depend on machine state, which is the exact breakage that test exists to catch.

**Sharding was the smaller half.** A 4-way matrix alone took the wait from 518.5 to 284 seconds (-45%); the git-hooks fix took it to 92 (-82%). Both together leave ~25 seconds of fixed runner startup plus ~50 seconds of tests.

Gotchas worth keeping:

- **Local weights do not transfer to CI.** Shard weights measured on a 15-core macOS host packed to a 1.000 imbalance ratio locally and ran 61/85/107/281 seconds on a 4-core ubuntu runner. Weights must come from the runner. `tests/shard-weights.tsv` is now refreshed from the `bats-timings-N` JUnit artifacts every `test (N)` job uploads; the refresh command is in that file's header.
- **JUnit CPU-seconds still do not predict wall time exactly.** Weights refreshed from real ubuntu data project a 1.000 ratio but ran 74/85/64/78 (1.33x spread), because each job carries fixed setup the weights do not model. Refreshing bought 92 to 88 seconds — the smallest win of the exercise. Do not over-invest in balance.
- **A `@test`-count proxy is worthless for weighting.** `tool-reroute.bats` has 93 tests and costs 13.8 seconds; `chezmoi-wiring.bats` has 66 and costs 31.8.
- **The ci-optimize helper cannot certify this kind of change.** Sharding renames `test` to `test (1..4)` plus `test-extras`, so `compare` returns `context_selected_job_names_differs` at any sample count, and the acknowledgement schema waives only `environment`, `cache_state`, and `local command`. Report raw full-wait observations; do not claim a helper-verified delta.

The general lesson: a per-test `setup()` that builds a tool environment is a cache miss multiplied by test count, and it is invisible wherever that cache is already warm. Look for it before tuning parallelism.[^15]

[^15]: CI measurements, 2026-09-12: baseline runs 34673627407, 34663469445, 34663461747, 34651972813, 34627641215, 34626470685, 34626441391, 34626407468; post-change runs 34675258516 (shards only), 34677837749 (git-hooks fixed), 34678074937 (weights refreshed). Per-file costs from each run's `bats-timings-N` JUnit artifacts.

## One-test unittest wrappers set the Bats tail (2026-10-21)

A Bats test that runs a whole Python unittest suite is one serial job. `bats --jobs` cannot split it. `harness-climb.bats` ran all 11 `tests/harness_climb` modules in one `unittest discover` call. Under suite load that one test took 479 s, and the whole Bats leg took 599 s. The leg could not end before that test.[^16]

`harness-climb.bats` now registers one test per module with `bats_test_function` (bats-core 1.11+). The loop globs `test_*.py`, so a new module gets a test without an edit. The file fell to 54 s at 15 jobs. Per-module discovery loads the same 420 test IDs as the single run. A failing module fails its test, and a module that runs no tests also fails.

Gotchas:

- **Discover order hid import bugs.** Two modules passed only because an earlier module had imported something. `test_ledger` used `unittest.mock` without the import. `test_freeze_query` imported `hc_freeze` before `support` put the scripts directory on `sys.path`. Run each module alone before you split a suite.
- **The run-tests.sh header count misses dynamic tests.** It counts `^@test` lines. The TAP plan line is correct.
- **Interleave A/B runs on a shared host.** Sequential runs of `just check-all` ranged from 375 s to 745 s as other agents changed the load. An ABBA order gave a helper-comparable result: median 412 s before and 363 s after, 4 eligible runs each. The new revision was faster in all 6 adjacent pairs.

Look for other single tests that wrap a whole suite before you tune `--jobs`. `check-affected.bats` runs the affected-selector unittest suite in one test (18.6 s in the same run).

[^16]: Local benchmark, 2026-10-21, macOS 15-core host: `./tests/run-tests.sh --timings DIR` JUnit report; `bats --jobs 15 --timing tests/harness-climb.bats`; interleaved `nice -n 10 just check-all` on revisions fc03b007 and fd2ebdcb.

## Symlinked `agent-profile` and the uv environment (2026-11-29)

`make_isolated_chezmoi_source` symlinks the real `agent-profile` directory into the sandbox of the chezmoi end-to-end test.
The `install-agent-profile` run_onchange script then runs `uv sync --project` through that symlink.
uv does not resolve the symlink.
It created `.venv` in the real checkout, and the entry points and `direct_url.json` named the sandbox path.
Teardown deleted the sandbox, so `just test-python` failed afterwards.
The `pytest` entry point named a missing interpreter (exit 127), or a different `pytest` ran without the project dependencies (`ModuleNotFoundError: No module named 'tomlkit'`).
The defect needed an absent or out-of-date real `.venv`, because `uv sync` changes nothing in a current environment.
A fresh worktree always meets that condition.[^uv-env-20261129]

**Fix.** `setup()` in `tests/chezmoi-wiring.bats` exports `UV_PROJECT_ENVIRONMENT="$TEST_HOME/agent-profile-venv"`.
An absolute value puts the project environment outside the project directory.
The end-to-end test asserts that the sandbox environment exists and that no file in the real `.venv` names the sandbox.

**Accepted cost.** The end-to-end test now runs a cold `uv sync` on each run: about 7 seconds on a 24-core Linux host.
`HOME` is the sandbox, so the uv cache is empty and uv builds `pyyaml` and `regex` from source.
Before the fix, a current real `.venv` made that step a no-op.
The reason matches the `git-hooks.bats` `PREK_HOME` decision: a reused ambient environment makes the test depend on machine state.

Rules:

- Do not move the pin into `setup_test_env`. `agent-instruction-budget.bats` and `sync-codex-sources.bats` run `uv run` against the real project environment.
- Do not assert that the real `.venv` stays absent. Those files create it at the real path in parallel jobs. Assert on the sandbox path.
- To repair a damaged environment, delete `agent-profile/.venv`. The next `uv run` creates it again.

[^uv-env-20261129]: tests/chezmoi-wiring.bats, `setup()` and the `chezmoi apply deploys the assembled ~/.claude payload` test; chezmoi/.chezmoiscripts/run_onchange_after_install-agent-profile.sh.tmpl:13-25. Local probe, 2026-11-29, uv 0.13.10.

## Benchmarking protocol

Use at least three warm runs and report the median. Bats supports `-T/--timing`; use JUnit output to aggregate testcase duration by `classname`, but validate suspected files alone because parallel resource contention inflates individual test durations. Compare the existing CPU-count job setting with one lower and one oversubscribed value before changing it.

[^1]: Local benchmark, 2026-07-25: `/usr/bin/time -p bats --jobs {8,15,30} tests/*.bats`; 15-job runs were 239.28s, 256.02s, and 264.59s.
[^12]: Local benchmark, 2026-07-31: `bats --formatter tap13 --timing --jobs 15 tests/*.bats` aggregated per file; solo trace via `BASH_ENV` xtrace shim with `PS4='+$EPOCHREALTIME'` gated on `$0 == */sync.sh`.
[^13]: Local benchmark, 2026-07-31: `time just check` — 291.1 s serial-leg sum before (bats 247.5, pytest 34.9, lint 5.5, lint-fix 1.3, smoke 1.9), 157.2 s wall after, exit 0. justfile:71-80; tests/packages.bats:12-68.
[^2]: tests/chezmoi-wiring.bats:56-300
[^3]: chezmoi/.sync:39-49; .sync-lib.sh:489-613
[^4]: tests/chezmoi-wiring.bats:68-77,717-798
[^5]: fbc80c6:tests/agents-hooks-sync.bats:17-21; fbc80c6:agents/hooks/lib.sh:410-448
[^6]: tests/agents-hooks-sync.bats:17-49
[^7]: fbc80c6:tests/packages.bats:12-45,47-187,208-210
[^8]: tests/test_helper.bash:44-58
[^9]: agent-profile/tests/test_canonical_permissions.py:93-118; local `uv run pytest -q --durations=20`, 2026-07-25.
[^10]: justfile:51-68; .github/workflows/test.yml:40-77; tests/workflows/all-parse.test.mjs:102-114

### Parallel-check verification (2026-10-13)

The refreshed shard table uses Ubuntu run 38008877100 and covers the 112 Bats files in the pre-merge checkout.
It includes `hill-climb.bats` and the Python unittest wrappers present at revision `0cf54ea1`.[^weights-20261013]
The shard table changes assignment, not coverage. New main-branch files use the median fallback.
Retain the CPU-count Bats default and pytest `-n auto`; this change does not establish benefits from more workers.[^gate-20261013]

A failed baseline cannot establish a speed gain, even when the repaired gate passes.
Historical CI runs include a soak check absent from the original baseline checkout.
The main-branch merge adds that check. Do not compare these runs as equivalent validation workloads.[^comparison-20261013]

[^gate-20261013]: justfile:62-96; tests/check-affected.sh:40-64; tests/run-tests.sh:134-157.
[^lint-20261013]: justfile:7-9; tests/just-check.bats, lint concurrency and failure regression.
[^weights-20261013]: tests/shard-weights.tsv; <https://github.com/paulnsorensen/dotfiles/actions/runs/38008877100>.
[^comparison-20261013]: operations/ci-optimization.md, Comparison limits; failed baseline on revision 58643403315d3d2332bde03671c0f5b1651b2271, 2026-10-10.

*Source: approved parallel-check plan and CI timing artifacts · Updated: 2026-10-13 · Supersedes: current-tense July mutating-gate description*
