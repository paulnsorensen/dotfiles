# Harness climb: measured edits to the harness

The `harness-climb` skill runs an RRSI-style improvement loop on dotfiles-owned harness sources. It uses session analytics as evidence. It runs one round per invocation, with the driver shape from [[hill-climb-ratchet]]. Spec: `harness-climb` (mold spec, 2026-10-08).

A round runs the first step that applies: stop check, field gate due, analyze, propose, critic, lab, freeze, publish, ledger. Local state lives in `.harness-climb/<thread>/` (gitignored). Committed gate files live in `harness-climb/gates/<thread>-r<t>.json`.

## Decisions

**Propose only.** Each accepted candidate becomes a PR through `/plate`. The skill never merges, never runs `dots sync`, and never reverts on its own. A `revert` verdict opens a revert PR. Every edit changes every later session in several harnesses, and the field gate is weak, so a human merges.

**Two evaluators.** A lab runs before the PR only where a lab exists: `skillz autoimprove` for a skill with `evals/autoimprove.json`. Freeze derives the contract from that file, not from a flag. Every other component records `lab: held`. A field gate runs after merge on every change.

**Freeze commits the gate file before merge.** It holds the targeted query, the guard composite version, the minimum sessions, the soak length, the sync grace, and `token_per_gain`. The field gate reads it from the merge commit with `git show`, so a later edit or a PR body cannot move it. Freeze dry-runs the query and refuses a `;`, because an invalid query would only fail after the soak.

**An optional `intervention` anchors the windows on an earlier commit.** A gate file merges after its change when an earlier PR already landed the measured edit. Without an anchor, the before window would hold sessions that already had the edit, and the verdict would lean toward no effect. The gate field `intervention` holds a full commit SHA. It must be an ancestor of the merge commit, or the gate raises `GitError`. The first containing sync, the sync grace deadline, and the `sync-regressed` check then use this commit, not the merge commit. Round 1 of thread `harness` (`harness-climb/gates/harness-r1.json`) measures the tilth preamble change #1674 this way. It sets `sync_grace_days` to 3, because the first clean sync with #1674 came 2.1 days after its merge, and a 2-day grace would give `sync-late`. `freeze` has no `--intervention` flag, so a person sets the field by hand. `soak_check` still opens its window at the gate-file merge, so it blocks pin bumps about 3 days longer than the field gate needs. This is the safe side. A `revert` verdict reverts the round's merge commit (gate and tooling), not the intervention commit.

**The guard composite is a code constant.** It holds tool-error rate, permission denials, and stop-hook blocks per session. Codex records only tool-error rate, so the other two members are `n/a` for Codex and never count as a pass. Tokens per turn are not a guard. Only the cost rule (`cost <= token_per_gain * gain`) judges them.

**Unpaired Welch test at 2·SE.** The before and after windows hold different sessions. The threshold matches skillz `_gate.py`. One verdict per harness, then `revert` wins, then `keep` over `keep-cheaper`, else `inconclusive`.

**Dominant version, not clipping.** A harness version change inside the windows does not shorten the before window. The gate keeps the version with at least `min_sessions` sessions in both windows and the most sessions in total. It drops other versions and reports `excluded`. When no version meets that bar, the verdict is `inconclusive` with reason `version-changed`.

**Token cost reads context tokens.** The cost rule uses `model_turns.context_tokens + output_tokens` per turn. For Claude, `context_tokens` adds cache reads and cache creation to `input_tokens`. Codex `input_tokens` already includes cached tokens. Before PR #1224, Claude cost used `input_tokens` only, and the cache held almost all context (live averages: input 8, cache read 130,854). So a prompt-prefix edit had no visible cost.

**Sub-agent sessions do not count.** A Codex sub-agent rollout keeps its own session id and records `sessions.parent_session_id`. `hc_db.load_rows` excludes these sessions, because they are correlated with their parent and would shrink the standard error. Claude sidechains already share the parent `sessionId`.

**Freeze checks the query for leakage.** The critic never sees `targeted_query`, and the freeze commits it to a public repository. So the freeze runs the leakage denylist on the query and refuses a hit without echoing the text. A database failure reports as `session database unavailable`, not as a bad query (`hc_db.DbError`).

**STOP is one check.** `main()` checks the thread STOP file before it resolves any ref. `ledger stop-check` writes STOP with reason `diminishing-returns` after three field verdicts with no `keep`. `critic --denylist` exists only when `HARNESS_CLIMB_TEST_DENYLIST` is set.

**The critic cannot edit itself.** The scope check denies `skills/harness-climb/` and `skills/session-analytics/` with category `self-edit`. The skill runs its script from the loaded skill directory, not from the proposal checkout.

**Leakage denylist from real prompts.** The critic builds n-grams from Claude and Codex user prompts and checks added lines only. The denylist skips every prompt that starts with `<`, so `<command-args>` text does not enter it yet. This is a known issue. Project names match as whole tokens with a stop-list for generic directory words. Substring matching rejected most rounds. Rejection output never holds prompt or project text.

**Schema identifiers are not project text.** A project match skips each whole word that names a session-database table or column. The loader reads these names from `information_schema`. Before this rule, a project folder with a generic name matched one word of `tool_results`, so the freeze refused every tool-error query (round 1 of thread `tooling`, 2026-10-16). The same word outside an identifier still matches.

**A round names its target repository (2026-11-29).** `--target` selects one `hc_policy.Target`: path classes, refused paths, lab checks, deploy log, and comparison interval. The default `dotfiles` keeps every old rule, and a dotfiles gate file gets no new key. `tilth` is the second target. The critic accepts it only where `Cargo.toml` at the base names the package `tilth`, so the wider tilth allowlist cannot apply to another repository. The owner goal is tilth benchmark accuracy and cost, and this loop is the only one that keeps or reverts a change on later real sessions.

**Tilth components follow the tool surface.** The tags are `tilth-instructions`, `tilth-tool-desc`, `tilth-preamble`, `tilth-hook`, `tilth-read`, `tilth-search`, `tilth-write`, and `tilth-core`. Fine tags matter twice: the freeze allows one unmeasured round per component, and the field gate counts only same-component commits as confounders. One `src` tag would make almost every round confounded. A `tilth-instructions` round can also change `AGENTS.md` and `src/mcp/mod.rs`, because the first is the generated copy of `prompts/mcp.md` and the second holds its byte-lock test.

**Tilth refuses its judges and its identity as whole files.** `benchmark/`, `perf/ratchet/`, and `.github/` judge the loop. `Cargo.toml`, the lockfiles, `build.rs`, the npm manifests, and `tests/mcp_v2/test_version_identity.py` carry the fork version, and `build.rs` writes the commit that the deploy signal reads. `CLAUDE.md` holds the fork law. A line-level rule was rejected: a whole-file refusal is simpler and a round needs none of these files.

**A changed test is a warning, not a refusal.** A new file below `tests/` passes with no warning. A changed or deleted test file, a removed `assert` or `#[test]` line in `src/`, and an added `#[ignore]` each give a `test change` warning that the PR body must show. Most tilth unit tests are in-source, so a path rule alone would miss them. The byte-lock update of an instruction round is a legitimate case, so refusal would block that component.

**The tilth gate file lives in the tilth repository.** The field gate reads settings from the merge commit. The tilth merge commit does not exist at freeze time, so a gate file in dotfiles could not name it, and a second PR could merge late or never. One tilth PR holds the change and `harness-climb/gates/<thread>-r<n>.json`. `ledger pending`, `verify_merge_tree`, and the in-flight rule then work unchanged. The cost: the dotfiles soak hold does not see tilth gates.

**The tilth deploy signal is the build commit at each sync.** `record_tilth_history` (`.sync-lib.sh`) appends `<epoch> <short sha>` from `tilth --version` to `$DOTFILES_STATE_DIR/tilth-history.log`. `.sync` calls it before the failure exit, because a failed sync can still install a new nightly. `hc_deploy` resolves each SHA in the tilth checkout. An unresolved SHA, a log that starts inside the before window, and a later build without the merge give `inconclusive` (`deploy-unknown`, `deploy-history-short`, `deploy-regressed`). The npm package version was rejected as a signal: it maps to a commit only through the GitHub run number.

**Another same-component commit in the windows gives `inconclusive`.** Each nightly deploys every commit on tilth `main`. The gate takes the symmetric commit range between the build at the start of the before window and each later build up to the end of the after window. It drops the round's own commits. A remaining commit on a path of the round's component gives reason `confounded`. The gate does not shift windows or split the effect, because either choice would be a guess.

**The tilth freeze runs its lab itself.** It runs `just check` and `python3 scripts/ratchet_gate.py`, and the `--replay-cmd` command for a component that changes tool output. A flag that carried a verdict would trust the model. The replay CLI exits 0 for every candidate, so the lab also reads its report: no candidate comparison or a non-empty `new_error_tools` list fails. The skill finds the replay path at run time, because a tilth cleanup can move it. The gate file keeps exit codes only; the commands can hold local paths, so they stay in `lab.json` of the round state.

**The comparison stop is a status, not a `STOP` file.** After four merged tilth rounds that no recorded comparison covers, `ledger comparison-check` and `freeze` return `needs-human`. A `STOP` file would also block due field gates, so a `revert` verdict would wait for a paid run that takes hours. `ledger comparison --verdict <v> --commit <sha>` records the verdict as a ledger line with no `round` key. A comparison covers a round when its commit contains the round's merge commit. Every ledger under the state root counts.

## Gotchas

**The edit takes effect at the sync, not at the merge.** `dots sync` appends `<epoch> <HEAD sha>` to `$DOTFILES_STATE_DIR/sync-history.log` (see [[operations/sync-and-chezmoi]]). The after window starts at the first logged sync whose commit contains the merge. Before the sync grace ends with no such sync, the gate returns `not-due` and records nothing. After the grace it returns `inconclusive` with reason `sync-late`. Every clone and worktree writes the same log. When a sync inside the after window has a SHA without the merge, the gate returns `inconclusive` with reason `sync-regressed`. A sync from a dirty tree never counts as deploying a merge.

**Soak hold on harness pins.** The required CI job `soak-check` fails a PR that changes the `aqua:anthropics/claude-code` or `aqua:openai/codex` pin while a soak window is open. CI cannot read the local sync history. So the CI window opens at the merge of a gate file and closes after sync grace plus soak length. To override a hold, add the `harness-climb/soak-override` label. Then re-run the CI workflow. The job reads labels from the API at run time through `bin/ci-soak-gate labels`. Label events do not trigger CI, because a label-only run could post a green `test` check over a red one. `bin/ci-soak-gate guard` fails a PR that changes both `soak_check.py` and the mise pin file, so a PR cannot weaken its own hold. The required aggregate `test` job runs `bin/ci-soak-gate assert`, so it needs a sparse checkout of that one file.

**Ledger pending resolves the merge.** The ledger is append-only, and the latest line per round wins. `harness_climb.py ledger pending` finds each pending round's merge on main from the gate file path. An unmerged branch commit never counts as the merge.

## Deployment

The skill lives in `skills/harness-climb/` and Claude selects it through `claude.skills` in `chezmoi/.chezmoidata/claude.yaml`. Tests: `tests/harness-climb.bats` wraps `tests/harness_climb/`. Session analytics gained `sessions.version`, `sessions.parent_session_id`, `model_turns.context_tokens`, and Codex `model_turns` token rows for this loop; see `skills/session-analytics/references/canonical-schema.md` and [[operations/session-analytics-gotchas]]. A database built before PR #1224 lacks the new columns. The published package owns rebuilding it through `uvx agent-session-analytics==0.2.1 ingest --force`; `load_rows` no longer calls a dotfiles engine.

The package owns schema and ingestion so `harness-climb` reads one published contract. Its own SQL, statistical rules, and database-error split stay local. Consumer fixtures set an isolated `HOME` because the package discovers OMP and Pi logs below it; configured Claude, Codex, and Cursor roots alone do not prevent personal-log reads.[^package-boundary]

_Source: PR #1224 review and cure; C3/C4 package consumer migration · Updated: 2026-10-11_

[^package-boundary]: `skills/harness-climb/scripts/hc_db.py`; `tests/harness_climb/test_package_integration.py`; `tests/lib/session-analytics-package.bash`.
