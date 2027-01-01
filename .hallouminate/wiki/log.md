# Ingest Log

## Log

2026-07-01 · 0dc5b5d98eee412c · new-page · operations/claude-dotfiles-ownership.md · Captured Claude Code dotfiles ownership split, settings merge policy, and destructive cleanup rule.
2026-07-01 · 0dc5b5d98eee412c · merged · operations/sync-and-chezmoi.md · Replaced stale create_settings summary with modify_settings authoritative/preserved/unknown-key policy.
2026-07-01 · 0dc5b5d98eee412c · merged · harnesses/claude.md · Updated Claude settings/config row to point at current chezmoi modify_settings ownership.
2026-07-01 · 0dc5b5d98eee412c · merged · architecture/config-drift.md · Updated settings drift model for repo-owned vs ap-managed/live settings.

2026-07-01 · a89d382fedaf2fa3 · merged · operations/claude-dotfiles-ownership.md · Added Claude+chezmoi destructive-management policy: CLI uninstall/remove for runtime objects, modify_ for partial settings ownership, exact/remove only repo-owned paths.

2026-07-03 · claudeplugings · merged · operations/claude-dotfiles-ownership.md, architecture/cross-harness-plugins.md · Bridged native-claude plugins (milknado, hallouminate) into the chezmoi-authoritative pipeline: modify_settings.json overlays enabledPlugins/extraKnownMarketplaces from agents/plugins/registry.yaml; run_onchange + claude-plugin-reconcile.sh prime/prune the CLI marketplace index and installed_plugins.json (manifest-owned only). Corrected the stale "preserved from the live file / reasserted by ap" settings-merge bullet; noted the isolated-only gate on_render_native_plugins.

2026-07-09 · a03e06a48829321c · conflict-flagged · decisions/session-convergence-001-fixture-cli-plus-indexes.md · Reconciled disproven index sub-decision: EXPLAIN on live DB shows DuckDB does not use secondary ART indexes for base-table filter scans (SEQ_SCAN); reverted the CREATE INDEX work, superseded the "profile-derived indexes" half, kept CLI/no-MCP/no-timer.

2026-07-09 · a03e06a48829321c · merged · decisions/session-convergence-002-sweep-in-work-recovery.md · Added implementation note for work-recovery --wheypoint write mode (shipped 2026-07-09; git: provenance branch-only, schema-valid degradation).

2026-07-20 · e89738679e9e5f1d · new-page · operations/omp-fanout-worker-models.md · Captured OMP subagent fan-out guardrails, model-role cost split, and OpenRouter worker model shortlist for cheap coder/menial workers.

2026-07-20 · 79ffca5de4346cf6 · new-page · harnesses/omp.md · Curated OMP Todo behavior, extension seams, adapter constraints, and the guarded-direct-cutover decision.
2026-07-20 · f9494484bf66a3a5 · merged · harnesses/omp.md · Added the implemented Milknado ownership contract, exact input-event protocol, verification coverage, and residual autocomplete/lifecycle limits.

2026-07-20 · fb6d1f78afb65c9f · merged · harnesses/omp.md · Recorded Milknado's fail-closed completion behavior, the repository-wide just check gate, inherited flavor resolution, and config validation coverage.

- 2026-07-20 · c7392ceb2d2f2bc2 · new-page · architecture/saved-workflows.md · cheese-factory replaces curd-flock (PR #486); page seeded from untracked main-clone copy so the corpus converges
- 2026-07-20 · c7392ceb2d2f2bc2 · merged · architecture/saved-workflows.md · smoke-verified: workflow-spawned agents have the Skill tool (resolves cheese-factory spec open question)
- 2026-07-20 · c7392ceb2d2f2bc2 · merged · architecture/saved-workflows.md · vm-realm deepEqual gotcha for tests/workflows (spread-clone / Array.from convention)

2026-07-24 · ac33ad5418f0c6a0 · new-page · architecture/subagent-routing-policy.md · Discover-then-commit routing doctrine: scoper change profile, hard overrides, 8-dim score, DIRECT/SCOPED_SINGLE/PLAN/FAN_OUT/STAGED/ESCALATE, layered authority, model-role tiers, worker escalation rule, calibration metrics (claims 1–3 of subagent-routing-guide).
2026-07-24 · ac33ad5418f0c6a0 · new-page · architecture/fanout-fanin-discipline.md · Fan-out economics + sizing table, patterns, fan-in contract, write ownership/contract freeze/integrator rule, context packets, validation pyramid, failure modes + recovery ladder (claims 4, 5, 8).
2026-07-24 · ac33ad5418f0c6a0 · merged · architecture/subagent-turn-budgets.md · Added upstream spawn-depth/concurrency caps section: CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH, MAX_CONCURRENT_SUBAGENTS, Explore-inherits-model gotcha, teams-vs-subagents (claim 6).
2026-07-24 · ac33ad5418f0c6a0 · merged · harnesses/codex.md · Added sub-agent routing knobs section: per-agent TOML tiering, config.toml [agents] block (not yet in seed), AGENTS.md as routing-policy carrier (claim 7).

2026-07-24 · 9a680a14e9bdf39a · new-page · operations/prompting-claude-opus-5.md · Opus 5 prompting deltas: review accuracy holds at low effort + report-everything-filter-separately, delegation eagerness/restraint rules, native self-verification (drop verify scaffolding aimed at Opus 5), effort economics (xhigh coding start; low/med strong), 1M ctx default, thinking-disabled artifacts.
2026-07-24 · 9a680a14e9bdf39a · merged · architecture/subagent-turn-budgets.md · Opus 5 delegation-eagerness note under spawn/concurrency caps: explicit criteria or deterministic caps; no self-verify subagents; one when one suffices.
2026-07-24 · 9a680a14e9bdf39a · merged · architecture/subagent-routing-policy.md · Current-state cross-ref: Opus 5 review-at-low-effort / severity-prompt recall / over-verification deltas.

2026-07-24 · 32c0769bb78d8fb7 · new-page · architecture/knowledge-graph-playbook.md · KG playbook digest: stage-tiered models (haiku extraction / sonnet reasoning), hybrid deterministic-blocking + LLM arbitration, shared-memory/blackboard for orchestrator-workers (90.2% / 10-15x), grounded evaluation + escalate-unverifiable, precision-first store writes (scoped vs Opus 5 report-everything reviews), production checklist + feedback-loop doctrine.
2026-07-24 · 32c0769bb78d8fb7 · merged · architecture/fanout-fanin-discipline.md · New section: shared memory instead of the orchestrator bottleneck (blackboard, 90.2% / 10-15x figures, hallouminate as the repo's store).
2026-07-24 · 32c0769bb78d8fb7 · merged · architecture/subagent-routing-policy.md · Two doctrine lines: deterministic pre-filter before LLM arbitration (Layered authority); grounded reviewer + escalate-unverifiable (Where to spend the strong model).

2026-07-28 · ca104a4762647d63 · merged · architecture/global-agents-doc.md · Added the external evidence and working 4–5k effective-global-stack budget hypothesis, clarified technical limits versus adherence targets, recorded content-placement guidance, and refreshed current repo-stack measurements.

2026-07-28 · preamble-20260728 · merged · architecture/agents-dir.md · Reassigned phase handoff ownership from the preamble to the four agent bodies and recorded the compact preamble's direct tilth, wiki-grounding, and delegation responsibilities.
2026-07-28 · preamble-20260728 · merged · adr/cheese-factory-workflow.md · Replaced stale preamble fan-out and continuation attributions with ADR-005 and coder-owned contracts.

2026-08-01 · 6d6acbacd0478a02 · merged · harnesses/omp.md · Corrected exact-version verification to include both pre-final-apply and post-successful-final-apply probes, retention on post-probe failure, and current regression ranges.

2026-08-09 · bitwarden-runbook-20260809 · new-page · operations/bitwarden-secrets-manager.md · Bitwarden provider runbook reconciled against b09e39c: three-Secret inventory (GitHub App dropped), web-application creation to keep values out of the `bws secret create` argv fallback, the single-line constraint imposed by env-output parsing, least-privilege machine account, root-shell token boundary, and rotation with broker restart.
2026-08-09 · bitwarden-runbook-20260809 · new-page · sources/*.md · Localized verified Bitwarden vendor evidence (Secrets, access tokens, machine accounts, CLI, quick start, plans) plus the bws 2.1.0 renderer source behind the single-line constraint.
2026-08-09 · bitwarden-runbook-20260809 · merged · architecture/mcp-secret-handling.md · Linked the provider-side Bitwarden runbook from the broker architecture page.
2026-08-09 · bitwarden-runbook-20260809 · merged · index.md, operations/index.md · Registered the sources section and the Bitwarden runbook.
2026-08-09 · bitwarden-runbook-20260809 · conflict-flagged · sources/bws-2-1-0-output-rendering.md · Corrected the superseded claim that the fetch path uses `-o json` with `jq`: b09e39c ships `bws secret list -o env` with matched-quote stripping, so multiline values remain unsupported and JSON is recorded as the fix if that need returns.

2026-08-17 · mise-precedence-20260817 · new-page · operations/mise-manifest-precedence.md · Recorded the mise config-precedence deadlock (#677) against a re-read of the checkout: proximity-based precedence demotes the manifest below the live config, `verify_harness_versions` gates the only step that would refresh it, and the fix is `apply_mise_manifest` in the prepare phase (`.sync-lib.sh:147`, `chezmoi/.sync:43`) — with an explicit do-not-delete note, since the pre-existing `MISE_CONFIG_FILE` exports make it look redundant. Supersedes the closed #721, which credited those exports with the fix.
2026-08-17 · mise-precedence-20260817 · new-page · operations/mise-github-auth.md · Split the mise/GitHub credential fix out of the precedence page per one-topic-per-file. Corrected provenance to #676 (not #677) and the rate-limit mechanism to non-semver pins forcing remote release-list fetches, with `nextest/cargo-nextest` as the only pin that never cached.
2026-08-17 · mise-precedence-20260817 · new-page · operations/omp-install-etxtbsy.md · Split the omp `ETXTBSY` staging fix (#677) out of the precedence page. Corrected the mechanism direction: the running process holds the inode open for execution and the kernel refuses the writer.
2026-08-17 · mise-precedence-20260817 · merged · operations/sync-and-chezmoi.md · Added the prepare → package-sync → final-apply phase-ordering section that two pages referenced but which did not exist, including the hardcoded-literal behaviour of `verify_harness_versions`.
2026-08-17 · mise-precedence-20260817 · merged · operations/index.md · Registered the three new pages under Packaging and machine state.

2026-08-23 · omp-guard-lockstep-20260823 · merged · operations/sync-and-chezmoi.md · Refreshed the stale `verify_harness_versions` literal (`omp/17.2.12`→`omp/17.3.0`, line spans) and added the OMP guard/pin lockstep gotcha: the two renovate managers over `.sync` and `packages/sync.sh` plus the `groupName: oh-my-pi` packageRule that bundles them into one PR (a split deadlocks automerge on the `tests/packages.bats` tripwire); codex-cli still manual (#743, #754).
2026-08-23 · omp-guard-lockstep-20260823 · merged · operations/mise-manifest-precedence.md · Corrected the same stale `omp/17.2.12` literal and line numbers, cross-linked the new lockstep note.

2026-09-06 · wiki-harvest-20260906 · new-page · operations/just-check-read-only-gate.md · Recorded PR #885: `just check` used to open with `lint-fix` (a mutating step), so verification could silently rewrite tracked source; `check` now runs read-only legs only, plus the nested-worktree markdownlint ignore added in the same PR.
2026-09-06 · wiki-harvest-20260906 · merged · operations/index.md · Registered just-check-read-only-gate.md under Repo-local traps.
2026-09-06 · wiki-harvest-20260906 · merged · architecture/explorer-artifact-contract.md · Corrected stale "proposed, not merged" status: PR #886 (commit 9fc9251) merged and deployed on main; verified against agents/agent_definitions/explorer.md.
2026-09-06 · wiki-harvest-20260906 · merged · architecture/cross-harness-guards.md · Corrected stale "proposed, not merged" status on the Tilth payload coverage section: PR #891 (commit 5b8bb72) merged and deployed on main; verified editTargets/move_file handling against agents/lib/sensitive-file-guard.js and claude/hooks/worktree-guard.js.

2026-09-08 · 98ab6e3d49b0f009 · merged · operations/sync-and-chezmoi.md · Record persistent environment setup for parser tests; temporary function assignments cause false failures.

2026-09-08 · c980af7ece888d18 · new-page · operations/ci-optimization.md · Record import-only timing, attempt identity, and comparison limits.

2026-09-08 · ci-optimize-skill · merged · operations/ci-optimization.md · Record approval boundaries and executable source-name encoding.

2026-09-19 · 3481e45760db7ca6 · merged · operations/subagent-dispatch-analytics.md · Records soft-stop evidence, full-file write responses, checkpoint failures, and uncapped parent takeover. Historical samples remain unchanged.

2026-09-28 · opencode-native · new-page · harnesses/opencode.md · Re-added OpenCode as a native chezmoi harness (opencode.yaml + drift-gated modify_opencode.json, tilth and shared MCPs, secret-path permissions, preamble via `instructions`). Merged the harness index and sync-and-chezmoi pages.

2026-09-29 · milknado-worker-mcp-20260929 · merged · architecture/agents-dir.md · Recorded the milknado fleet worker MCP file: bare claude with `--strict-mcp-config --mcp-config ~/.config/milknado/worker-mcp.json` loads 3 servers instead of 15 after eight workers exhausted a 31 GiB devbox; an `ap` profile (adapter keys on argv[0]) and `--setting-sources ""` (drops skills) were rejected; milknado appends the project `.mcp.json` as a fourth config.

2026-09-29 · milknado-fleet-retire-20260929 · merged · architecture/agents-dir.md · Retired the milknado-fleet workflow, worker TOML, and worker MCP file; `.chezmoiremove` drops `~/.config/milknado/worker-mcp.json`, `exact_workflows` drops the workflow copies. Milknado plugin, MCPs, and package stay.

2026-10-01 · vaudeville-credential-file-20261001 · merged · architecture/mcp-secret-handling.md · Record nonsecret Vaudeville path configuration and distinguish same-user files from managed MCP isolation. Source hashing was unavailable because the sensitive-file guard rejected a prose-only hashing command.

2026-10-01 · fb5237314daff339 · merged · architecture/mcp-secret-handling.md · Supersede Haiku default with pinned Jev through explicit OpenRouter endpoint. Preserve file-backed credentials and text-model overrides. All three frozen retrieval probes return the page at rank 1.

2026-10-06 · e91e26d44753117a · merged · architecture/cross-harness-guards.md · Record bounded scratch and small-file exemptions. Preserve uncertain path context and require known read-only script forms.

2026-10-06 · hill-climb-20261006 · new-page · sources/how-we-made-claude-ai-faster.md · Ingested the Anthropic post on the claude.ai 3x speedup: deterministic counts over wall-clock, the per-thread loop, ratcheting CI thresholds, flags, and steering.
2026-10-06 · hill-climb-20261006 · new-page · architecture/hill-climb-ratchet.md · Recorded the hill-climb skill, the hill-climb-threads workflow, and the ratchet gate: no loosen command, STOP file as the cross-harness loop signal, one ratchet file per parallel thread, skeptic verify per gain.
2026-10-06 · hill-climb-20261006 · merged · domain-model.md, architecture/index.md · Added the Ratchet gate and Hill-climb thread terms and the architecture index entry.

2026-10-07 · just-fixes-affected-check · new-page · operations/affected-check-gate.md · Recorded the affected-only `just check` gate: selection rules, the rejected sibling and mention closures, the BDD research verdict, and selection measured over 60 commits.
2026-10-07 · just-fixes-affected-check · merged · operations/index.md · Registered affected-check-gate.md under Repo-local traps.

2026-10-08 · 1e3c11d2eab700a0 · merged · architecture/agents-dir.md · Records executable skill assets, reference separation, and recursive deployment for PR #1209.
2026-10-08 · pr-1217-progressive-disclosure · merged · architecture/agents-dir.md · Credits the progressive-disclosure decisions to PR #1217. Adds the button-group and SVG group roles and the stricter check-widget stub from the review fix.

2026-10-09 · harness-climb · new-page · architecture/harness-climb.md · Recorded the harness-climb skill: propose-only PRs, frozen gate file, field gate after the deploying sync, Codex n/a guards, self-edit denial, label-event-free soak override (re-run reads labels).
2026-10-09 · harness-climb · merged · operations/sync-and-chezmoi.md, domain-model.md, architecture/index.md · Added the sync-history log, the Field gate and Soak window terms, and the architecture index entry.

2026-10-09 · pr-1224-cure · skipped-near-duplicate · architecture/harness-climb.md · Dominant-version window rule was already on the page.
2026-10-09 · pr-1224-cure · merged · architecture/harness-climb.md · Context-token cost, sub-agent exclusion, freeze leakage check, single STOP check and stop-check, sync-regressed, ci-soak-gate guard and aggregate checkout, re-ingest note.
2026-10-09 · pr-1224-cure · merged · operations/session-analytics-gotchas.md · Codex token_usage rows, per-harness token fields, parent_session_id for sub-agent rollouts.
2026-10-09 · pr-1224-cure · merged · operations/sync-and-chezmoi.md · Dirty marker on sync-history lines and the shared DOTFILES_STATE_DIR default.
2026-10-09 · pr-1224-cure · merged · operations/dev-environment.md · CI ruff pin, local ruff drift, tomllib sort and PLR0402 gotchas.

2026-10-11 · 69cdb117d9385336 · merged · harnesses/wheypoint-stop-hook.md, harnesses/opencode.md · PR #1253: confirmed mutation and checkpoint results replace model verdicts across Claude, Codex, and OpenCode.
2026-10-11 · pr-1267 · merged · harnesses/wheypoint-stop-hook.md, harnesses/opencode.md · Retired the wheypoint Stop hook and OpenCode idle plugin in every harness; the skill stays.
2026-10-11 · pr-1267 · merged · architecture/move-my-cheese-workflow.md · #1268: every writer stage runs isolated, state moves through refs and SHAs, and a successful run cleans up.
2026-10-11 · pr-1267 · merged · architecture/move-my-cheese-workflow.md · #1269–#1272: judges read the integration worktree, planners write runnable checks, age-fanout retries blocked dimensions, and needs-input takes answers back. The age-fanout reconcile gap was not real: the guard allows `.cheese/`.
2026-10-11 · pr-1267 · merged · architecture/move-my-cheese-workflow.md · claude-workflows assessment: land survives a spent budget, every stage result passes a code check, mechanical reads are exact commands, the done advisor gates every success, and stage branches survive a failed run.

2026-10-13 · build-ci-parallelization-20261013 · merged · operations/test-suite-performance.md · Record read-only lint fan-out and Ubuntu shard hints. Supersede the stale mutating-gate description. Preserve worker defaults and failed-baseline comparison limits.

2026-10-14 · 8d50142076b0af8d · merged · harnesses/codex.md · Record the dedicated Codex uv cache inside the existing writable root.
2026-10-28 · green-harvest-pi-1.4.0 · merged · harnesses/pi.md · Record that Pi 1.4.0 limits compaction.reserveTokens to trigger timing; summaries use the model output limit.

2026-11-01 · e9d49180ff821096c · merged · architecture/t3-code-launch.md · Record T3's single model-selection default and same-slug capability limitation.

2026-11-01 · 7c93ca36e0f9e820 · merged · architecture/t3-code-launch.md · Record the approved Sol/high T3 default because per-model effort defaults are unsupported.

2026-11-01 · e3376c641462af92 · merged · architecture/global-agents-doc.md · Worktree session ownership: offline eval cases name case-local synthetic capability and Git observations; explicit observed commits; case-local fixtures; offline scope limits.

2026-11-11 · b2fc27b0f72f067e · merged · operations/session-analytics-gotchas.md · Recorded canonical prompt coverage and conservative benchmark cohorts. Exact retrieval rank: 1. Natural-query ranks: 1 and 2.

2026-11-11 · d12f60ced848c892 · merged · operations/session-analytics-gotchas.md · Record Skillz package ownership, canonical prompt selection, benchmark cohort limits, and composite result joins. All three frozen retrieval probes return this page at rank 1.

2026-11-15 · wiki-harvest-auto/dotfiles-20261115 · curated · harnesses/pi.md · Record Pi package bump traps: pin-test literal and pi-subagents child prompt inheritance. Supersedes the 2026-10-25 curation PR.

2026-11-29 · retire-gouda-skills · merged · operations/ci-optimization.md, operations/dev-environment.md, architecture/agents-dir.md, architecture/hill-climb-ratchet.md · Retired the local build-optimize, ci-optimize, and coderabbit skills; git-gouda owns them, the third as config-review-bot. Recorded the per-file mix of same-name local and vendored copies.

2026-11-17 · pr-1596-prefix-safety · merged · architecture/config-drift.md · Record inactive mise discovery and explicit npm prefix selection. The executable path alone does not constrain removal.

2026-11-18 · pr-1597-daemon-lifecycle · curated · architecture/config-drift.md · Record the new-install restart condition and stopped-daemon preservation. Package replacement alone does not update a running daemon.

2026-11-22 · wiki-harvest-auto/dotfiles-20261122 · curated · harnesses/pi.md · Record the Pi CLI pin-test literal trap and the Pi 1.6.0 model and thinking-level limits.

2026-11-25 · 563f01987f0def44 · merged · architecture/cross-harness-guards.md · Documented why jq binding analysis adds file operands without changing command or program recognition.

2026-11-29 · wiki-harvest-auto/dotfiles-20261129 · curated · architecture/harness-climb.md · Recorded the optional gate field `intervention`, why round harness-r1 needs it, and its soak-check and revert side effects.

2026-11-29 · pr-1715-t3-server-settings · new-page · architecture/t3-server-settings.md · Moved the T3 server settings decisions out of t3-code-launch. Recorded the live model catalog source, the protect guards for crabbot, and the rejected service.env channel.

2026-12-11 · 7ad28046e15eec62 · merged · operations/bitwarden-secrets-manager.md, sources/bitwarden-secrets.md, sources/bitwarden-machine-accounts.md · Require pre-created Bitwarden records and a read-only machine account.

2026-12-11 · a5cf622fc997e500 · merged · harnesses/codex.md, architecture/chezmoi-authoritative-codex.md · Use canonical Codex keys and clarify what enforces read-only access.

2026-12-11 · f5845782efa5e838 · merged · architecture/t3-server-settings.md, architecture/t3-code-launch.md · Protect T3 userdata and recognize the two app-owned flags.

2026-12-11 · 1008adfff59c6f47 · merged · operations/sync-and-chezmoi.md · Explain sync argument checks, separate previews, pinned downloads and account-owned Claude skills.

2026-12-11 · 61a0ba8d7b08e03d · merged · operations/dev-environment.md · Record why older Git needs one repository-scope retry in a linked worktree.

2026-12-11 · 21686b2766b15380 · merged · architecture/chezmoi-authoritative-codex.md · Record the supported Codex Vim setting and the strict startup failure with the old key.

2026-12-12 · cbfc17030cc74d61 · merged · architecture/agents-dir.md · Keep Doop design tasks with shared evidence in one evaluation family to avoid reusing the same fixture across splits.

2026-12-12 · dca8b8daf3e78b40 · merged · harnesses/cursor.md · Archived the four cheese-grok skills and four commands from PR #1813. Recorded how hard they pressed for evidence and human authorship, what Reader mode denied, and how to recover the originals at 1346d858.

2026-12-12 · d9b4dac5dc41ecb7 · merged · architecture/agents-dir.md · Retired the second MCP installer. Keep the profile registry and shared plugin helpers. Updated the shell library and credential handling examples.

2026-12-12 · 6781fa3bc3e2fb5c · merged · operations/sync-and-chezmoi.md · Explained why dots sync must recognize help after other options before passing arguments to .sync.

2026-12-12 · f4f6bc082310c99b · merged · operations/test-suite-performance.md · Require a working directory for each final process except the completed inventory command. Keep live files when macOS hides processes or reports an alias.

2026-12-12 · f4f6bc082310c99b · merged · operations/affected-check-gate.md · Select the whole Bats suite for shared setup and TAP counter changes because individual tests need not name these files.

2026-12-14 · 832352f46c11736c · merged · operations/bin-doctor.md · Validate custom uv caches before pruning and bound lock waits for each existing root.
2026-12-14 · 9be62d62052d228d · merged · operations/session-analytics-gotchas.md · Reuse package artifacts across Bats runs without sharing writable tools or session homes.
2026-12-14 · 1355a2a5beb36b13 · merged · architecture/t3-code-launch.md · Expand Claude’s agent cache path in the T3 settings template.
2026-12-14 · 0c8f79c27488c803 · merged · operations/dev-environment.md · Put Rust build defaults in Cargo so direct launches use the same policy.

2026-12-14 · a6187a616a80cf06 · merged · operations/bin-doctor.md · Reject top-level cache links and project markers such as uv.lock and setup.py without walking package trees.

2026-12-14 · e38620b840828bd5 · merged · architecture/global-agents-doc.md · Agents use qjust for top-level Just calls in every repository. A shared process-owned lock serializes them across sandboxes without locking nested Just calls or waiting for persistent descendants.

2026-12-14 · 5ccf87a8364c2742 · merged · architecture/global-agents-doc.md · Use qrun for large commands and qjust for every top-level Just call. The wrapper alone holds one lock because arbitrary commands can close inherited file descriptors or start persistent children.

2026-12-16 · c68797d98c67f9ff · merged · architecture/cross-harness-guards.md · Explain why Tilth checks only proven paths, limits saved-result reads and rejects ambiguous dotenv globs.

2026-12-16 · 9ba3aa3999b7ea52 · merged · operations/session-analytics-gotchas.md · Distinguish the historical absolute-path sample from current relative assignments with a known working directory.

2026-12-16 · d191f536a595d030 · merged · architecture/global-agents-doc.md · Base qrun and qjust concurrency on CPU allocation and memory headroom. Count surviving jobs and stagger starts so simultaneous callers cannot all spend the same capacity.

2026-12-16 · e06980f4c0b48436 · merged · architecture/global-agents-doc.md · Release qrun locks before a terminal stop. Explain long waits, keep numbered slots private and honor known pressure even when other readings fail.

2026-12-16 · ab916603db442397 · new-page · architecture/qrun.md · Explain why only overlapping jobs wait between starts and how admission protects shared slots.

2026-12-16 · ab916603db442397 · merged · architecture/global-agents-doc.md · Keep the queue rule here and link to the foreground queue for the resource and lock details.

2026-12-16 · f24faf6df919a0f3 · merged · architecture/qrun.md · Explain why a command that starts after Ctrl-Z needs a stop before its wrapper stops.

2026-12-16 · 200026c32094345c · merged · architecture/qrun.md · Supersede the manual stop above. After admission the terminal stops the script directly. A stopped wrapper uses one slot and leaves spare capacity available.

2026-12-16 · 472d4e31ace14192 · merged · architecture/qrun.md · Recheck capacity and the start gap on fg before native launch. Do not mistake a delayed start for a stopped script.

2026-12-16 · 472d4e31ace14192 · merged · architecture/global-agents-doc.md · Point the queue rule to the updated admission loop.

2026-12-18 · 75e7a27ea690a7bc · merged · architecture/global-agents-doc.md · Explain why Claude needs full Tilth names in the shared instructions and in Explore and Plan.

2026-12-18 · 2d07c451bedff95e · merged · architecture/harness-climb.md · Explain why only the reviewed lone-read metric freezes by Git reference and how the field gate verifies it.

2026-12-18 · d666536c2db4736e · merged · architecture/harness-climb.md · Pause new dotfiles proposals after three rounds without an eligible change, but keep checks on merged changes available.

2026-12-19 · 8c979e5e7798b21d · merged · architecture/harness-climb.md · Resume Harness Climb proposals only after the recorded scope or merged field blocker clears. Audit incomplete database attempts without counting them as rounds.

2026-12-19 · 89778569b093edda · new-page · sources/rethinking-claude-code-best-practices.md · Source page for Anthropic's "Rethinking Claude Code best practices" post.
2026-12-19 · 89778569b093edda · merged · architecture/global-agents-doc.md · Added what the post removes from CLAUDE.md, when a rule becomes a deny rule, hook, or CI check, and the 2026-12-19 instruction-file audit.
2026-12-19 · 89778569b093edda · merged · architecture/auto-mode-allow-rules.md · Added that a surviving allow rule skips the classifier, the audit of narrow rules, and the machine-local autoMode block.
2026-12-19 · 89778569b093edda · merged · architecture/harness-permissions.md · Added what a Claude deny rule is for and what its matching does not cover.
2026-12-19 · 89778569b093edda · new-page · architecture/unattended-session-controls.md · Control map for the sandbox, cloud sessions, acceptance checks, Stop hooks, CI and CODEOWNERS, REVIEW.md, and Projects, with the repo state for each (7 claims).
2026-12-19 · 89778569b093edda · retrieval-warning · architecture/harness-permissions.md · Query "Is a deny rule checked before the auto mode classifier?" expects this page in the top 3; observed auto-mode-allow-rules, session-analytics-gotchas, and the source page; rank absent.
2026-12-19 · 89778569b093edda · ingested · — · 11 claims

2026-12-19 · — · findability-measure · — · 8/9
2026-12-19 · codex-equivalents · new-page · architecture/codex-equivalents-of-claude-controls.md · Maps each Claude Code control from the post to its Codex equivalent, with the three gaps, the repo state, and the open questions.
2026-12-19 · codex-equivalents · merged · architecture/harness-permissions.md · Added the managed Codex rules file, why it holds only forbidden rules, and the retired `untrusted` approval value.

2026-12-20 · eb797daf40aa4c2e · new-page · sources/claude-code-dynamic-workflows.md · Record the Claude Code dynamic workflows page: ultracode opt-ins, token cost, runtime limits, and resume rules.

2026-12-20 · eb797daf40aa4c2e · new-page · sources/t3-code-workflows.md · Record the T3 Code Workflows page: pre-defined `.ts` definitions, checkpoints, triggers, and agent-step failure handling.

2026-12-20 · eb797daf40aa4c2e · new-page · architecture/workflow-runtime-choice.md · Compare ultracode, saved Claude workflows, and T3 Workflows with local step and token counts, and record how T3 definitions are pre-defined here.

2026-12-20 · eb797daf40aa4c2e · merged · architecture/index.md · Link the workflow runtime choice page from the routing doctrine list.

2026-12-20 · eb797daf40aa4c2e · new-page · architecture/dotfiles-t3-workflows.md · Record the move of the six saved Claude workflows to T3 Code: layout, runtime mapping, start command, and gotchas.

2026-12-20 · eb797daf40aa4c2e · merged · architecture/workflow-runtime-choice.md, architecture/saved-workflows.md, architecture/index.md, sources/claude-code-dynamic-workflows.md, sources/t3-code-workflows.md · Change the runtime decision: saved multi-agent jobs now run on T3, and dotfiles manages `~/.t3/workflows/dotfiles.ts`.
2026-12-20 · eb797daf40aa4c2e · ingested · — · 7 claims

2026-12-20 · — · findability-measure · — · 9/10

2026-12-20 · 6d421b1038840498 · new-page · sources/swe-ci-continuous-integration-benchmark.md · SWE-CI (arXiv 2603.03823): most of 20 models regress across long multi-round CI loops; no one-pass arm.
2026-12-20 · 6d421b1038840498 · new-page · sources/anthropic-building-effective-agents.md · Evaluator-optimizer loops need clear criteria, environment ground truth, and stopping conditions; URL now redirects to /research/.
2026-12-20 · 6d421b1038840498 · merged · architecture/hill-climb-ratchet.md · Added "Acceptance first, then optimization" and "Hard checks are not traded for the metric" decisions with SWE-CI evidence.
2026-12-20 · 6d421b1038840498 · merged · architecture/global-agents-doc.md · Recorded why the PR #1328 acceptance-check rules exist and the behavioral research that supports them.
2026-12-20 · 6d421b1038840498 · merged · architecture/saved-workflows.md · Workflow harness answers agent() from fixtures, so offline tests prove orchestration only, not live agent actions.
2026-12-20 · 6d421b1038840498 · retrieval-warning · architecture/hill-climb-ratchet.md · Probe "Do agent loops regress tests across iterations?" ranked 4; top 3 were sources/swe-ci-continuous-integration-benchmark.md, sources/anthropic-building-effective-agents.md, operations/test-suite-performance.md.
2026-12-20 · 6d421b1038840498 · ingested · — · 4 claims and 2 source pages from the behavioral acceptance refresh report (original report bacd6d5e7dce22d1).

2026-12-20 · — · findability-measure · — · 11/12

2026-12-20 · f647815b1690d879 · merged · architecture/config-drift.md · Add the stale tilth binary drift pattern: the installer checks the binary commit against the `nightly` tag without the REST API quota.

2026-12-21 · 23f38d0eb9465cb4 · merged · architecture/config-drift.md · A failed tilth refresh restores the previous binary; the apply fails only when no working binary remains.

2026-12-20 · b2b179d08a0b40a6 · merged · architecture/harness-climb.md, architecture/dotfiles-t3-workflows.md · Add the `harness-climb` T3 workflow as a loop driver: one agent round per step, ended by the ledger checks, with the state kept in the dotfiles clone.

2026-12-21 · b2b179d08a0b40a6 · merged · architecture/harness-climb.md, architecture/dotfiles-t3-workflows.md · The `harness-climb` workflow reads the ledger checks in code steps (`exec` with `okCodes`), checks STOP before the first round, and keeps the default state in the main checkout (`rt.project`).

2026-12-25 · efe853770668e746 · new-page · sources/buildlock.md · Closest Linux tool to qrun: arrival order, and one learned history for all worktrees of a repository.
2026-12-25 · efe853770668e746 · new-page · sources/turnstile.md · Closest macOS tool to qrun: needs macOS 26 and a daemon, and has no Linux version.
2026-12-25 · efe853770668e746 · new-page · sources/agent-slots.md · Runs on macOS and Linux without a daemon, but learns run time only.
2026-12-25 · efe853770668e746 · new-page · sources/slot-build-pool.md · Shares one compiler-job pool through a daemon; Linux binaries only.
2026-12-25 · efe853770668e746 · new-page · sources/loadmaster.md · Runs tasks with declared weights in arrival order.
2026-12-25 · efe853770668e746 · new-page · sources/pueue.md · The only mature queue in the comparison; a daemon with a fixed count for each group.
2026-12-25 · efe853770668e746 · new-page · architecture/qrun-alternatives.md · Compares six tools with qrun, says what qrun took from them, and says when to check again.
2026-12-25 · efe853770668e746 · merged · architecture/qrun.md · Added the arrival order, the history shared by worktrees, and the empty `.git` placeholder of the Codex sandbox; moved the tool comparison to its own page.
2026-12-25 · efe853770668e746 · ingested · — · 4 claims

2026-12-25 · — · findability-measure · — · 18/19

2026-12-25 · 3f9e705ba89542f8 · new-page · architecture/t3-workflow-diagrams.md · One state graph per dotfiles T3 workflow, with the model and effort of each step.
2026-12-25 · 3f9e705ba89542f8 · merged · architecture/dotfiles-t3-workflows.md, architecture/move-my-cheese-workflow.md, architecture/workflow-fanout-caps.md · Record the PR #1915 review fixes: role defaults, fresh recon, the agent limit, failed-agent handling, and the cleanup rule.
2026-12-25 · 3f9e705ba89542f8 · merged · architecture/harness-climb.md, architecture/t3-workflow-diagrams.md · The T3 driver refuses a thread with no ledger unless `newThread` is set, and reads the ledger after a failed round.

2026-12-24 · f782f454ec1b9ebf · new-page · sources/the-unreasonable-effectiveness-of-html.md · Capture Shihipar's reasons for preferring HTML for review and for testing a recurring pattern before making a skill.

2026-12-24 · f782f454ec1b9ebf · new-page · operations/technical-html-artifacts.md · Distinguish code walkthroughs and diff reviews from service topology. Explain how an editor returns a choice to the agent.

2026-12-26 · 07cd91a022d6f884 · merged · operations/technical-html-artifacts.md · Pin the comparison and show why matching a test file does not verify a browser interaction.

2026-12-26 · b836331aa1703a29 · merged · operations/technical-html-artifacts.md · Check the inputs that must stay fixed in an HTML experiment. Splitting one file changed the default weight of 12 others.

2026-12-27 · until-20261227 · new-page · architecture/until-skill.md · The short loop skill that replaces the unmerged `climb` runner, why the user must name the result, and its measured limits.

2026-12-29 · until-letters-20261229 · merged · architecture/until-skill.md · Why a pushback offers lettered exits, why a vague side limit no longer stops the loop, and the results of 48 live runs.

2026-12-26 · a791e3d344848f15 · merged · operations/technical-html-artifacts.md · Explain why the technical HTML skill checks the visible label and verifies unchanged values separately from the total.

2026-12-26 · 577d38525e0fe7b5 · merged · operations/technical-html-artifacts.md · Source every material claim and test visible labels. Paired skillz cases keep the same evidence together.

2026-12-26 · 5e4b92809795f779 · merged · operations/technical-html-artifacts.md · Explain why each HTML task needs a good page and a close failure, and what only the model judge checks.

2026-12-26 · 932167057427ceaf · merged · operations/technical-html-artifacts.md · Distinguish unreadable submissions from setup failures and check print from every selection.

2026-12-26 · 9194c6b555cdc13c · merged · architecture/global-agents-doc.md · Explain focused local checks, shorter writing guidance, and when agents may publish or merge.

2026-12-28 · f3d09650aeaf81ef · merged · harnesses/codex.md · Keep the skill description budget until smaller listings pass unseen routing prompts.

2026-12-28 · 33393f5e1f377cae · merged · architecture/harness-climb.md · Record the Codex reviewer comparisons and why three prompt changes did not improve repeatable detection.

2027-01-01 · 7a481d5ea61c3f16 · merged · architecture/agents-dir.md · Explain why /qb keeps a project-wide scan and asks before T3 actions.

2027-01-01 · dbecd0b20c827b4b · merged · architecture/agents-dir.md · Explain how /qb follows approved runs and relays verified results within the user’s limits.

2027-01-01 · f6d78e66a93ed347 · merged · architecture/agents-dir.md · Explain why /qb verifies linked handoffs before using advance approval to settle each named worker.

2027-01-01 · 60d6cec38a843250 · merged · architecture/agents-dir.md · Explain why /qb previews take precedence over relay approval and held actions stay out of recommendations.
