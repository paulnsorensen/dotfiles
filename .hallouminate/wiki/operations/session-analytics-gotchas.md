# Session-analytics gotchas

Measurement traps from coding-agent sessions. Each dated section records the evidence available at that date.

## `tool_uses.bash_cmd` records the pre-hook command

The `tool-reroute` PreToolUse hook rewrites `cd <path> && git …` to `wt-git …` through `updatedInput`. The transcript stores the model's original input. Adoption of `wt-git` is therefore invisible in `tool_uses`. Measure rewrites from `tool_results` (`command not found: wt-git`) or add a decision log to the hook.

## `tilth_write` echoes the whole file after each edit

tilth 0.8.4 returns the full post-edit file with a fresh tag in every `tilth_write` result. In coder sub-agents this is ~30% of all tool-result bytes (median 8 KB per call). `tilth_read` is ~34%. The coder does not start large (median 22k tokens); it grows to a 112k median peak over ~54 turns.

## Sub-agent transcripts carry no agent type

`~/.claude/projects/<proj>/<session>/subagents/agent-<id>.jsonl` has `agentId` and `isSidechain` but no `subagent_type`. Join on the parent's `Agent` tool_use `input.prompt` prefix, or use `~/.local/state/claude-turn-budget/decisions.jsonl` (`budget_type`, `action`, `agent_id`).

## Auto-mode classifier prompts are not in transcripts

Only classifier blocks appear (`denied by the Claude Code auto mode classifier`). Approved prompts leave no record. Add a `Notification` hook on `permission_prompt` or a `PermissionDenied` hook to measure prompt volume.

## `cd-strip`'s cwd is Claude Code's tracked cwd, not the shell's live $PWD

The two can diverge after a `pushd`, a sourced script, or a `bash -c 'cd … && …'`. Check by grepping `decisions.jsonl` for `strip` records whose `rewrite` starts with `./`, `../`, or a bare script name.

## No-op directory rewrites require logical path safety

Physical path equality does not prove that `cd` has no effect.
A symlink target can change logical `PWD` while retaining the same physical directory.
Path normalization can also remove a missing component and hide a failing `cd`.[^rewrite-safety]

Reject uncertain path forms instead of extending a partial shell parser.
Git-chain rewrites must also preserve environment assignments and wrappers, or leave the command unchanged.[^rewrite-safety]

## Permission logs use bounded metadata

Permission suggestions can include complete shell commands in rule content.
Persist suggestion metadata rather than rule content.
Apply redaction at the shared persistence boundary before truncation.
Caller-only redaction lets new fields bypass the policy; truncation can cut a credential before the sanitizer recognizes it.[^log-safety]

Redaction covers known credential forms, not arbitrary secret detection.
Keep log directories and files private even when they already exist.
Open log descriptors in nonblocking mode.
FIFO paths otherwise block before file-type validation.
Check file permissions on the open descriptor.
Use that same descriptor for writes.
A pathname check followed by append permits a symlink swap.[^log-safety]

Keep rotation in one bounded open-and-validate loop.
Separate open sites duplicate validation and trigger CodeQL's check/use heuristic, which does not inspect flags.[^codeql-race]

## Write-redirect guard: variable targets and the retired skill name (2026-10-01)

A 14-day analysis found 205 `tool-reroute/io` write-redirect blocks in 134 sessions. Two causes were guard defects, not agent mistakes:

- **Variable targets resolved in-tree.** `S=/private/tmp/...; cat > $S/intent.json` resolved `$S/intent.json` relative to cwd, so the guard denied a valid out-of-tree scratch write. The guard now expands a leading `$NAME` or `${NAME}` from assignments, resolved in command order. A redirect sees only assignments that ran before its segment. Command-local prefixes such as `D=x cmd` never apply. An assignment-only segment in a pipeline, in the background, or beside `&&`/`||` drops its names. A leading `~` in a value expands to HOME. The guard seeds `PWD`, `HOME`, and `CLAUDE_PROJECT_DIR`, and treats a leading `$(pwd)` as cwd. It delegates when the leading expansion is unknown, such as an unset variable, another `$(...)`, or a backtick.
- **The deny text named a retired skill.** It said "use the cheez-write skill", which no longer exists. It also seeded new files with `prepend`. The text now names `mcp__tilth__tilth_write` and shows a `create_file` template.

**Superseded 2026-10-03.** The write-redirect deny now applies to every file target outside `/dev`, so the variable resolution above was removed. A variable target denies, and the hint shows `<absolute path>` instead of the raw expansion. See [[../architecture/cross-harness-guards]].

**Historical sample (2026-12-09).** The resolver then handled only `$NAME` or `${NAME}` assigned a literal absolute path. In two 7-day windows, 89 of 111 and 38 of 62 denied variable-target reads and searches had such an assignment.

The [current guard](../architecture/cross-harness-guards.md) also accepts a relative path when it knows the working directory. Without that directory, it cannot prove which file the command will use. Resolution can lift a denial but cannot add one.[^relative-binding]

The same pass added `tilth_write` rules to `agents/preamble.md`. Top `tilth_write` failures in 14 days were:

- A TAG reused for lines its read never displayed: 138.
- A `replace_text` `old` outside the displayed section: 19.
- JSON parse errors: 11.
- `create_file` on existing paths: 11.

The preamble budget rose to 575 tokens for these rules.

`tool-reroute/search.js` still names the retired `cheez-search` skill in its deny text.

[^relative-binding]: `tests/tool-reroute-context.bats:24` and `agents/lib/tool-reroute/shell.js:346`.

_Source: PR #1856 guard tests · Updated: 2026-12-16 · Supersedes: the absolute-only rule of 2026-12-09_

## Codex token rows and sub-agent sessions (2026-10-09)

The Codex ingest writes each non-duplicate `token_count` event as a `raw_entries` row of `type = 'token_usage'`. Only `model_turns` and the tool-efficiency token-economics query read these rows. A query that filters `type = 'assistant'` never sees Codex token usage, and `sessions.entry_count` excludes the rows.

Token fields differ by harness. Claude `input_tokens` excludes cache reads and cache creation. Codex `input_tokens` includes cached tokens. Use `model_turns.context_tokens` for a cross-harness context measure.

A Codex sub-agent rollout keeps its own session id. Its first `session_meta` names the parent in `source.subagent.thread_spawn.parent_thread_id`, which becomes `sessions.parent_session_id`. Claude sidechains share the parent `sessionId` instead. Filter or fold on `parent_session_id` when sessions must be independent samples. A database built before PR #1224 needs `uvx agent-session-analytics==0.2.1 ingest --force` to gain these columns.

## Published package owns the engine (2026-10-11)

Skillz maintains the published `agent-session-analytics` package under `skillz-that-grillz/packages/agent-session-analytics`.[^skillz-package]
The package owns discovery, ingestion, database placement, and the canonical schema.
Dotfiles keeps report SQL and consumer tests, not a second engine.
Both prompt-analytics and tool-efficiency already use this package; report fixes do not require an engine migration.[^package-ownership]
Use `uvx agent-session-analytics==0.2.1 schema` for the schema and `uvx agent-session-analytics==0.2.1 db-path` for the database path.

A package test that uses native OMP or Pi logs must set an isolated `HOME`. The package discovers those roots below `HOME`; Claude, Codex, and Cursor overrides alone do not isolate them. Keep `CLAUDE_CONFIG_DIR`, `CODEX_HOME`, and `CURSOR_HOME` in the same fixture environment. This prevents a test from ingesting personal sessions.[^fixture-isolation]

Never call the package unpinned. The skillz skill bundles its own package build, which can differ from the pinned version. Two versions can use the same default database or different ones. When they share a database, a schema skew makes each version treat the other's database as stale and rebuild it, which takes about 75 s or runs out of memory. `@latest` also re-resolves against PyPI and rebuilds an ephemeral environment on every call. Use `uvx agent-session-analytics==0.2.1`; Renovate moves the pin.[^package-pin]

Never compute the database path in dotfiles code; ask `db-path`. `SESSIONS_DB` overrides the default path.

By default, an upgrade past 0.2.1 stops reading the old `${XDG_CACHE_HOME:-$HOME/.cache}/dotfiles/session-analytics/sessions.duckdb` file. The package then builds a new database from the session logs. The old file is unused after that unless `SESSIONS_DB` names it, and nothing deletes it. If `SESSIONS_DB` names it, an explicit `ingest` replaces its contents. It is about 3 GB on the operator's machine (2026-12-28).[^cache-move]

_Source: PR #1224 cure; `agent-session-analytics` 0.1.0 package and C4 consumer tests; 0.2.0 pin; 0.2.1 cache move; skillz-that-grillz PR #938 · Updated: 2026-12-28_

[^codeql-race]: <https://raw.githubusercontent.com/github/codeql/main/javascript/ql/src/Security/CWE-367/FileSystemRace.ql>; PR 878 alerts 110 and 111.

[^rewrite-safety]: PR 878 review reproductions; `agents/lib/tool-reroute/cd-strip.js`; `agents/lib/tool-reroute/cd-git.js`; `tests/tool-reroute.bats`.
[^log-safety]: PR 878 review reproductions; `agents/lib/jsonl-log.js`; `agents/lib/permission-log.js`; `tests/permission-log.bats`.

[^package-ownership]: `skills/session-analytics/SKILL.md`; `tests/session-analytics-ingest.bats`; `agent-session-analytics` package README.
[^package-pin]: skillz-that-grillz PR #511 (0.2.0, schema 3); `skills/session-analytics/scripts/report-lib.sh`; `skills/harness-climb/scripts/hc_db.py`; `renovate.json5`.
[^cache-move]: skillz-that-grillz PR #938 (`_db.py::_default_db_path`), merged 2026-12-28 and not in release 0.2.1.
[^fixture-isolation]: `tests/lib/session-analytics-package.bash`; package `tests/conftest.py`.

Bats session analytics tests reuse uv package artifacts, not writable virtual environments.
Resolve the installed uv and uvx and the caller's cache directory before changing `HOME`. Honor `UV_NO_CACHE`.
One process per run installs a copy of the pinned tool in the run directory. It tries offline first.
Recheck the warm marker after acquiring the lock: another caller may have finished while this process waited.
Consumers use `UV_OFFLINE=1`, run-local tool paths and separate test homes for session discovery.[^cache-warm]

[^cache-warm]: `tests/lib/session-analytics-package.bash:18-94`; `tests/session-analytics-cache.bats:4-114`.

## Canonical prompts and benchmark session cohorts (2026-11-11)

Prompt reports include Codex prompts through canonical `user_turns.text`.
Use `turn_index = 0` for openers and `(harness, sessionId)` for session counts and joins.
Legacy plain-string filters on `raw_entries` miss Codex prompts and Claude text blocks.
The package excludes injected context, tool results, and agent-run Codex prompts.[^report-prompts]

Tool reports separate benchmark sessions through a shared path-marker heuristic.
The default `retained` cohort excludes benchmark-marked sessions but retains unknown provenance.
Use `SESSIONS_COHORT=all` or `benchmark` to inspect other cohorts.
The audit table keeps all, retained, and benchmark counts visible; no log or database row is deleted.
Path markers can misclassify ordinary sessions that discuss benchmark artifacts.[^report-cohorts]

Benchmark sessions can distort harness-climb error rankings.
Separate them before proposing global instructions, and keep the unfiltered comparison.
An analysis of 2026-10-28 through 2026-11-10 finds 55 batch-limit failures before the path-marker filter and none afterward.[^benchmark-cohort]

`SESSIONS_SINCE` and `SESSIONS_UNTIL` define one UTC half-open window for every tool-efficiency report domain.
Result joins use `(harness, sessionId, tool_use_id)` and aggregate duplicate results before joining.
A canonical error wins over duplicate success results, including adapter-derived Codex errors.
Reports keep calls without results and show result coverage instead of counting missing results as success.[^report-cohorts]

[^skillz-package]: `skillz-that-grillz/packages/agent-session-analytics/pyproject.toml:1-29`, verified at `3117aa00ef67a112ef36d1190b0d046cb4efc586`; `skills/session-analytics/scripts/report-lib.sh:4-6`.
[^report-prompts]: `skills/prompt-analytics/scripts/analyze.sh`; `tests/analytics-skill-scripts.bats`; package `references/canonical-schema.md:123-139`.
[^report-cohorts]: `skills/tool-efficiency/scripts/cohort-lib.sh`; `skills/tool-efficiency/scripts/analyze.sh`; `tests/analytics-skill-scripts.bats`.
[^benchmark-cohort]: Local analysis evidence: `.harness-climb/session-analytics-2026-11-11/queries.json`, query `q7`; matching `results.json`. Database snapshot: 2026-11-11 05:16:51 UTC. These local artifacts are not committed.

## Grounding measurement traps (2026-12-02)

Codex code mode nests MCP calls in the `exec` custom tool as `tools.<name>(...)` JavaScript calls. `tool_uses` and `mcp_calls` hold only the `exec` wrapper, so a report that reads `mcp_calls` sees no Codex MCP call and reads Codex as "never grounds". Count nested call sites from `bash_cmd` instead. That count is of static call sites, so it is an estimate: it overcounts a call site that never runs and undercounts a call site in a loop. Codex logs each runtime MCP call as an `event_msg` `item_completed` item of type `McpToolCall` with a `status`. The package does not normalize those items yet (paulnsorensen/skillz-that-grillz#794). Since 2026-11-15, 248 local rollouts hold 142 runtime `ground` calls against 75 static call sites. With nested calls counted, Codex grounds in 126 of 256 sessions with tool calls (2026-11-15 to 2026-12-01).[^grounding]

Claude `ground` volume is mostly batched. A time window ("within 60 s of the previous call") measures parallel batches, not re-grounding. Group calls by `message.id` and split main thread from sidechain: 385 of 708 calls came from sub-agents in 17 sessions.[^grounding]

A flat `[[corpus]]` such as `cheez-wiki` reads the main checkout under `~/Dev`, not the worktree. Inside a repository with its own wiki, ground with `repo:<name>:wiki`.[^grounding]

The `grounding` domain of `skills/tool-efficiency/scripts/analyze.sh` applies these rules. The harness-climb step 3 records its baseline.

[^grounding]: `skills/tool-efficiency/scripts/analyze.sh` (`d_grounding`); `tests/analytics-skill-scripts.bats`; hallouminate assessment thread, 2026-12-02; dotfiles PRs #1733 and its follow-up.

_Source: session analytics Bats fixtures · Updated: 2026-12-14 · Supersedes: the run-only package cache in PR #1425_
