# Architecture

Native chezmoi sources deploy shared agent configuration.

- [[land-workflow]] — how `/land` picks the review gate and the merge command, why a review goes stale, repository merge policies, and the merge watcher.
- [[agents-dir]] — the `agents/` registry system: MCP / hook / sub-agent / skill registries, the system-prompt body, and the shared cheese-flair assets. Declares *what* every agent gets.
- [[global-agents-doc]] — the `agents/AGENTS.md` global agent doc deployed to Claude, Codex, and Pi, with routing detail kept in the system-prompt layer.
- [[agent-profile]] — why dotfiles retired isolated sessions and what stays user-owned.
- [[cross-harness-plugins]] — the plugin registry and native Claude marketplace integration.
- [[agent-vs-skill-tiering]] — when a behaviour earns a sub-agent vs a skill (the two axes: isolation, detect-vs-fix), the cross-repo ownership constraint (dotfiles agents ↔ easy-cheese skills), the self-filter-vs-wire-protocol scoring rule, and the deferred cheese-agent cleanup backlog.
- [[subagent-turn-budgets]] — why sub-agents now compact at `autoCompactWindow` (175000 for sonnet and opus agents, 150000 for haiku) instead of stopping at turn caps (2026-10-20, re-set 2026-12-11), how shadow files bring the built-in `Explore`/`Plan`/`general-purpose` agents under the same window, the measured early trigger, plus the historical turn and context data behind the old `maxTurns` caps (PR #344).
- [[harness-permissions]] — native permission models for Claude and Codex.
- [[auto-mode-allow-rules]] — why Claude auto mode drops broad allow rules, and why `claude.yaml` carries narrow subcommand rules for routine `gh`, `git`, `just`, `node`, and `uv` calls. Merge, push, `gh api`, and inline interpreters stay with the classifier on purpose.
- [[unattended-session-controls]] — the control map for long unattended sessions: the sandbox, cloud sessions, acceptance checks, Stop hooks, CI and `CODEOWNERS`, `REVIEW.md`, and Projects, with what this repo has for each. From [[sources/rethinking-claude-code-best-practices]].
- [[codex-equivalents-of-claude-controls]] — the Codex equivalent of each Claude Code control from [[sources/rethinking-claude-code-best-practices]] (approval reviewer, command rules, sandbox, hooks, review rules), the three controls that Codex lacks, and what this repo applies.
- [[mcp-secret-handling]] — the current secret model: managed MCP credentials never reach the daily user or any harness config. Each credential-bearing managed entry launches `agent-secret-proxy` against a fixed per-consumer socket; a root-owned broker holds the credential, enforces the tool ceiling, and gates writes behind an operator nonce. (Supersedes the retired `${VAR}`/`envFile` passthrough design — no managed entry has a credential delivery channel any more.)
  - [[agent-secret-isolation-001]] — ADR: put reusable credentials behind per-consumer *system* identities, not a same-UID cache, keychain, or user service.
  - [[agent-secret-isolation-002]] — ADR: authorize provider operations in a local MCP firewall (secretless stdio proxy, policy-filtered `tools/list`/`tools/call`) rather than hosted OAuth or profile-only allowlists.
  - [[agent-secret-isolation-003]] — ADR: move mutation approval off the agent's own terminal onto an operator-only control socket, bound to consumer+tool+canonical args+nonce with a 60s one-shot expiry.
  - [[macos-agent-secret-socket-directory]] — `/var/run/dotfiles-agent-secrets` is volatile on macOS, so the launchd template must recreate it before the broker binds its sockets; the `--ensure-socket-parent` broker mode is macOS-only (systemd's `RuntimeDirectory` already covers Linux); `ProcessType` must stay `Standard`, because `Background` starved the MCP upstream past Claude's 30 s connect timeout.
- [[cc-launch-env]] — `bin/cc-env-exec`, the launch-time wrapper that reloads non-secret `.env` settings into tmux-spawned Claude launches *and scrubs retired credential names plus the obsolete user secret cache* (and the argv-visibility reason it isn't `tmux new-session -e`).
- [[mcp-schema-loading]] — which harnesses defer MCP tool schemas, and how the per-harness config loads tilth up front.
- [[config-drift]] — why live harness config can diverge from generated state, the drift classes, and harness-doctor repair paths.
- [[cross-harness-guards]] — the git-guard adapters for Claude and Codex plus the Claude-only sensitive-file guard.
- [[adr-chezmoi-authoritative-claude]] — the ADR series behind chezmoi-authoritative global Claude config: retiring `ap` from live installs, the forked `claude.yaml` registry, MCPs via the `claude mcp` CLI + manifest, and `exact_` dirs + wholesale settings-key authorship.
- [[codex-first-class-review]] — Codex first-class fixes: user-level hook command resolution, hook-health diagnostics in `harness-doctor`, MCP tool-scope cleanup, and the remaining `PreToolUse` matcher-verification gap.
- [[chezmoi-authoritative-codex]] — the Codex counterpart to the Claude ADR series: `~/.codex` converges on `dots sync` from `codex.yaml` + `private_dot_codex/`, why `config.toml` is *merged* (the CLI writes its own runtime state into the same file) while `mcp_servers` is replaced wholesale, and the chezmoi attribute-order / `private_` gotchas.
- [[t3-code-launch]] — the T3 Code counterpart: T3 launches Claude through the Agent SDK with `bypassPermissions` by default, which makes Claude Code inject a Bash-over-file-tools preamble that pulls agents off tilth; chezmoi merges `providers.claudeAgent.launchArgs` into `~/.t3/userdata/settings.json` and ships a T3-only `--settings` file that disables claude.ai connectors. Also records the stale `~/.cargo/bin/hallouminate` 0.4.1 timeout that looked like a T3 MCP failure.
- [[t3-server-settings]] — the T3 server-behavior keys that `t3.yaml` owns: the sparse per-environment model, the `settings_by_os` split, favorites and the live model catalogs, the guarded `t3 service protect` step, and why chezmoi does not manage `~/.t3/service.env`.
- [[qrun]] — the per-user queue for heavy commands: start order, limits from load and memory, learned cost, the wait limit, and the event log with its queries.
- [[qrun-alternatives]] — six build queue tools compared with `qrun`, and when to compare them again.

## Routing and orchestration doctrine

- [[subagent-routing-policy]] — "discover, then commit": never ask a cheap worker to judge its own capability; gather bounded facts, let a deterministic policy pick the route, and spend frontier tokens only at serial bottlenecks (the shared plan, the fresh-context review).
- [[fanout-fanin-discipline]] — the *how* to [[subagent-routing-policy]]'s *whether*: the wall-clock-vs-token economics of a fan-out, and why parallelism buys latency rather than lower total spend.
- [[knowledge-graph-playbook]] — digest of the Anthropic KG/multi-agent playbook, kept for the doctrine that transfers here: stage-tiered model selection, shared memory over an orchestrator bottleneck, grounded evaluation, unattended-loop discipline.
- [[omp-agent-model-effort]] — the workload model and effort table. Registry effort pins Claude and Codex; OMP thinking stays independent.
- [[workflow-fanout-caps]] — every fan-out in the saved multi-agent workflows (now `chezmoi/dot_t3/workflows/dotfiles/*.mjs`) needs a code count cap and a named model. A schema `maxItems` or a prompt limit is not a cap. Origin: a move-my-cheese run that started 46 opus verify agents.
- [[workflow-runtime-choice]] — ultracode, saved Claude workflows, or T3 Workflows: ultracode costs more tokens for speed; T3 Workflows fit saved multi-agent jobs, scheduled or interactive, because they checkpoint and ask in the run; and T3 definitions are pre-defined `.ts` files in `~/.t3/workflows/`.

## Workflows

- [[tui-suite]] — the TUI design suite: the `tui-design`/`tui-verify`/`tui-demo`/`term-theme` skills, and why agent-tty (adaptive capture) and VHS (scripted, palette-true capture) are both kept rather than one replacing the other.
- [[explorer-artifact-contract]] — read-only explorers may still write an optional `.cheese/explore/` evidence artifact unless the caller requests no-write; a reachable `tilth_write` tool makes the renderer classify Explorer as writable, so the read-only path restriction is an instruction contract, not an OS boundary.
- [[dotfiles-t3-workflows]] — the six saved multi-agent workflows (move-my-cheese, age-fanout, brie-ground, deep-research, triage-sweep, hill-climb-threads) run on T3 Code since 2026-12-20, beside two workflows that started there: session-report and harness-climb. Covers the `chezmoi/dot_t3/workflows/` layout, the runtime that maps the Claude workflow API onto T3, the start command, and the version and read-only gotchas.
- [[t3-workflow-diagrams]] — one state graph per dotfiles T3 workflow, with the model and effort of each step.
- [[saved-workflows]] — history and gotchas of the saved Claude workflows. `claude/workflows/` now holds only the `deep-research` stub that hides the bundled Claude workflow.
- [[cheese-board-workflow]] — retired in PR #1830. The page records `cheese-board.js`, the former strategy layer above `cheese-factory`: it triaged issues, grounded them in this wiki, minted validated mini-specs, and wrote one strategy page. It never mutated GitHub and never ran `cheese-factory`.
- [[hill-climb-ratchet]] — the `hill-climb` skill (one measured iteration per invocation, loopable from Claude `/loop` or a Codex `codex exec` shell loop) and the `hill-climb-threads` workflow, plus the **ratchet gate**: a CI threshold per deterministic count that only tightens. Method from [[sources/how-we-made-claude-ai-faster]].
- [[until-skill]] — the `until` skill: a short instruction-only loop for Claude and Codex that ends at `EXIT: DONE`, `LIMIT` or `BLOCKED`, and asks for a sharper goal when the user names no provable result. Records why the `climb` runner was dropped.
- [[harness-climb]] — the `harness-climb` skill: propose-only harness edits from session analytics, a critic that cannot edit itself, a gate file frozen before merge, a field gate after the deploying sync, and the `soak-check` CI hold on Claude and Codex pins.
- [[hill-climb-vs-rrsi]] — hill climb vs the RRSI harness-search loop: both are greedy one-incumbent climbs, but hill climb requires a deterministic count while RRSI handles noisy task scores with k trials, a noise band, a token-cost rule, and a leakage critic. Why a harness-improvement loop takes the hill-climb ratchet and driver shape but not its metric rule.
- [[move-my-cheese-workflow]] — the incremental PR-age marker workflow: why convoy's combine/consolidate phases were dropped (background runs cannot pause for an approval gate) and why the marker is a PR comment rather than a git note.

## Conventions and retirements

- [[sourced-shell-libraries]] — the `bin/lib/*.sh` + `.sync-lib.sh` contract: no top-level side effects, including strict mode. Learned the hard way in PR #580.
- [[serena-retirement]] — Serena is no longer installed, configured, or exposed as an MCP; tilth is the sole code-intelligence MCP. Usage data behind the call is on the page. **Any surviving Serena reference elsewhere in this wiki is historical, not routing guidance.**

For the harness-specific consumption (and official upstream docs for each native config surface), see [[../harnesses/index]]. For the operational plumbing (sync, chezmoi, local-llm, dev environment), see [[../operations/index]].
