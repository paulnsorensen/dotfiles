# Operations

The repo's operational plumbing — the machinery that deploys config and the local dev environment, as opposed to [[../architecture/index]] (the agent-config system) and [[../harnesses/index]] (per-harness wiring).

- [[local-llm]] — the opt-in local-LLM stack: llama.cpp workers behind a LiteLLM proxy, the `localLLM` chezmoi gate, what's managed vs. runtime-only, and the `llm-*` commands.
- [[sync-and-chezmoi]] — how `dots sync` deploys (the symlink + `.sync` system, `SYNC_SKIP_LIST`, `bin/` PATH-from-clone), the chezmoi-managed subset, and the "shell functions need tests" convention.
- [[claude-dotfiles-ownership]] — treating `~/.claude/` as a runtime tree with repo-owned inputs: the settings scope model, the `modify_settings.json` merge/ownership policy, and the provenance-aware destructive-cleanup rule.
- [[zed-workspace-and-agents]] — Zed ACP agents, the code-first three-zone workspace default, and the deuteranopia-aware Modus theme decision.
  - [[zed-codex-acp]] — the two retained Codex entries in Zed (ACP Registry `codex-acp` vs. the repo-managed custom `Codex` agent) and why they stay separate.
- [[dev-environment]] — git tooling (difftastic, mergiraf, the conflict-resolution chain), prek pre-commit hooks, Claude marketplace plugins, and the skhd removal record.
- [[tmux-plugin-gotchas]] — tmux plugin wiring: why continuum silently disarms when `status-right` is rewritten after TPM runs, the required plugin declaration order, catppuccin palette injection via `theme/generate.sh`, and the live vs. repo plugin tree.
- [[remote-access]] — the remote-shell stack: Tailscale mesh transport → mosh (UDP, survives roaming/sleep) → tmux session persistence, the `mtmux` wrapper, and why Tailscale stays a manual install under the Homebrew-on-Linux package model.

- [[subagent-dispatch-analytics]] — measured behaviour of the phase agents across 578 real runs: dispatch size (not detail) drives the coder's 37% out-of-context rate, line anchors don't rescue an oversized dispatch, ~40% of the coder's budget goes to pre-write exploration, and the tool-reroute hook catches under 8% of the shell searches it targets. Query pack in `references/subagent-runs.md`.
- [[session-analytics-gotchas]] — measurement pitfalls a future session-log analysis would otherwise rediscover: `tool_uses.bash_cmd` records the pre-hook command, `tilth_write` result bytes dominate coder transcripts, sub-agent transcripts carry no `subagent_type`, and permission-log redaction/rotation must happen at the shared persistence boundary.

- [[omp-config-shape-drift]] — unknown-key gate tripping on nested `dev.autoqa.*` means a stale per-machine config serialization: normalize with an `omp config set` re-save; never fold the nested shape into the shared registry (the #487 flip-flop).
- [[omp-fanout-worker-models]] — OMP fan-out guardrails and evidence-dated worker-model cost research: separate parent reasoning from cheap worker roles, bound task fan-out, and treat speed rankings as provisional until measured locally.

- [[bitwarden-secrets-manager]] — the Bitwarden provider runbook behind `bin/vault-provision`: the exact three-Secret inventory, why records are created in the web application rather than via `bws secret create`, the single-line constraint the env-output fetch imposes, least-privilege machine account, root-shell access-token boundary, and key rotation.

## Repo-local traps

- [[git-stash-hygiene]] — the dotfiles tree carries unrelated WIP stashes, so a bare `git stash pop` applies someone else's WIP; pop only your own stash by exact ref, and untracked files don't stash via pathspec.
- [[just-check-claude-guard-flake]] — `just check` test 349 (claude-wrapper.bats) fails purely because ≥8 Claude sessions are running (the launcher guard), not because of the diff; confirm with `pgrep -cx claude` and rerun under `CLAUDE_GUARD=0`.
- [[just-check-read-only-gate]] — before PR #885, `check` opened with `lint-fix`, so verifying could silently rewrite tracked source; `check` now runs only read-only legs and `lint-fix` is a separate, explicit step.
- [[affected-check-gate]] — `just check` runs only the lint legs and test files that the change affects (path tokens in each test file, helper functions, and a source/import closure); `just check-all` runs everything, and CI still runs every leg. Records why the sibling rule and BDD tags were rejected.
- [[cloud-routines-location]] — the five Claude Code cloud routines live in the private `paulnsorensen/routines` repo, not in dotfiles/tilth; edit them there.
- [[agents-dir-not-chezmoi-managed]] — `~/.agents/skills` is a harness-managed cache, not chezmoi source; a stray `chezmoi add ~/.agents` captures it wholesale, and `.chezmoiignore` is the guard. Every assembled `exact_` skills tree also needs a markdownlint ignore.
- [[skill-cleanup-before-refresh]] — `install-external.sh` must snapshot the pre-refresh skill-lock state before `npx skills add` runs, or a retired upstream skill's directory survives with `source: null` and source-filtered cleanup can no longer find it.
- [[shared-checkout-branch-contention]] — the shared dotfiles checkout lets one agent session's commit land on another session's just-switched branch; verify `git branch --show-current` beside the commit, or use a dedicated worktree instead.

## Packaging and machine state

- [[alfred-workflows]] — Alfred workflows install by importing a package from `alfred/workflows/<name>/` (`alfred-wt install`), never by committing a partial `Alfred.alfredpreferences` that could replace live settings. Covers the `wt` worktree workflow, Alfred's `/bin/bash` 3.2 and minimal `PATH`, and the bash 5.2 `&` replacement trap.
- [[basedpyright]] — the global Python type checker: mise-pinned basedpyright replacing stock pyright (compat shims keep `pyright-langserver` resolving), its stricter `recommended` default with `failOnWarnings`, the based-only rules, the `--writebaseline` adoption workflow, and zero-config GitHub Actions annotations.
- [[bin-doctor]] — `bin/bin-doctor` finds commands with two or more installed copies, strays outside the manifests, and stale cargo metadata; `bin-doctor clean` runs weekly from a systemd timer or launchd agent. Read before adding a tool outside mise or packages.yaml.
- [[brew-machine-prune]] — the machine-side half of [[../adr/manifest-pinned-packages]]: `sync_brew` never uninstalls, so strays accumulate until pruned by hand. Read before pruning — `rustup` and `mise` must stay in brew (mise's `rust` is a symlink into rustup's tree; mise itself is the bootstrap trust root).
- [[mise-aqua-backend-retypes]] — an aqua-registry package retype breaks a working pin with no version change; the fix is a backend migration, not a version bump.
- [[mise-manifest-precedence]] — the live `~/.config/mise/config.toml` outranks any `MISE_GLOBAL_CONFIG_FILE` manifest, so a stale live file silently swallows a pin bump and wedges `dots sync` in a loop no re-run escapes; the fix is `apply_mise_manifest` in the prepare phase — do not delete it as redundant.
- [[mise-github-auth]] — `gh` keeps its token in the macOS keychain, so mise's default reader finds nothing and aqua release lookups go anonymous against the 60/hr cap; must be fixed with `MISE_GITHUB_CREDENTIAL_COMMAND`, never a `[settings]` block.
- [[omp-install-etxtbsy]] — `curl: (23)` during an omp install is `ETXTBSY` from overwriting a running binary, not a network fault; the fix is stage-then-`rename(2)`.
- [[rectangle-sync]] — why `rectangle/.sync` needs a hash stamp: it used to hard-restart Rectangle Pro on every `dots sync`, and SIGKILL leaves no crash report, so "the app keeps crashing" had no diagnostic trail.
- [[macos-modifier-keys]] — Caps Lock → Left Control stays a `hidutil` LaunchAgent because Apple exposes no supported CLI for the native per-keyboard preference; verify via the IORegistry driver state, not `hidutil property --get`, which can read back `(null)` while the mapping is live.
- [[macos-symbolic-hotkeys]] — never `defaults write ... -dict-add` a nested symbolic-hotkey dict as OpenStep text: leaf values serialize as strings, so `enabled = 0` becomes a non-empty `"0"` that macOS Tahoe treats as enabled. Managed writes go through `macos_write_symbolic_hotkeys`, which types edits with `plutil`.
- [[theme-contrast-policy]] — every scheme text role must clear WCAG AA (≥4.5:1 on base00/base01, ≥3:1 on base02) verified by relative-luminance math; four surfaces (Cursor, OMP, gitconfig branch colors, the Bats fixture) hand-mirror palette hexes and need updating alongside any scheme change.

## Measurement and prompting

- [[ci-optimization]] — import-only CI and local measurement contracts, attempt boundaries, and limits on comparison claims.

- [[test-suite-performance]] — the Bats suite is dominated by repeated integration setup, not runner parallelism; keep the CPU-count default and shorten the work inside tests instead of tuning job count.
- [[prompting-claude-opus-5]] — the Opus 5 behaviour deltas that actually change decisions here: model-tier pins, review fan-out sizing, verification scaffolding, delegation restraint.
