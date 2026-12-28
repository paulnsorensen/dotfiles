# OpenAI Codex CLI

OpenAI's coding-agent CLI. Config lives under `~/.codex/`, centred on `config.toml`. Docs root: [developers.openai.com/codex](https://developers.openai.com/codex).

Chezmoi merges managed settings into `~/.codex/config.toml` and preserves runtime state. See [[architecture/chezmoi-authoritative-codex]].

## Capabilities, docs, and repo wiring

| Capability | Official doc | This repo |
|---|---|---|
| Hooks | <https://developers.openai.com/codex/hooks> | `agents/hooks/registry.yaml` → `~/.codex/hooks.json`. `matcher` (e.g. `startup\|resume\|clear`) is codex-only for SessionStart. `timeout` in seconds. Codex 0.148.0+ runs `async: true` command hooks in the background (up to 8 concurrent per session) — no longer ignores the field; see the `async` field note in the registry for what this repo currently wires. |
| Sub-agents | <https://developers.openai.com/codex/subagents> | The registry supplies each agent’s instructions. A read-only agent gets an explicit no-edit instruction.[^codex-read-only-render] The parent sandbox sets the actual limits. |
| MCP | <https://developers.openai.com/codex/mcp> | `chezmoi/.chezmoidata/codex.yaml` supplies the managed `[mcp_servers]` entries. |
| System prompt | [AGENTS.md cascade](https://developers.openai.com/codex/guides/agents-md) · [`model_instructions_file` key](https://developers.openai.com/codex/config-reference) | The tilth preamble followed by `agents/preamble.md` (`tilth preamble --append`) wired as `model_instructions_file` in `config.toml` (`install-prompts`). `agents/AGENTS.md` → `~/.codex/AGENTS.md` (the instruction chain: `~/.codex/AGENTS.md` → repo root → cwd, concatenated root-down). The `model_instructions_file` key ("replacement for built-in instructions instead of AGENTS.md") is documented in the config reference, the cascade order in the AGENTS.md guide. |
| Settings / config | <https://developers.openai.com/codex/config-reference> | Chezmoi merges the registry into `~/.codex/config.toml` on each apply and preserves runtime state. See [[../architecture/chezmoi-authoritative-codex]]. |
| Skills | <https://developers.openai.com/codex/skills> | `skills/` → shared `.agents/skills/<n>/`. Codex **does** support `SKILL.md` skills (progressive disclosure). |

[^codex-read-only-render]: `.sync-lib.sh:_cz_render_codex_agent` and `tests/sync-codex-sources.bats`.

### Sub-agent routing and permissions

- **Agent files:** `.sync-lib.sh` renders `~/.codex/agents/<n>.toml` from `agents/registry.yaml`. It includes `sandbox_mode = "read-only"` as a compatibility hint where the registry excludes all write tools.[^codex-read-only-render] [Codex subagents](https://learn.chatgpt.com/docs/agent-configuration/subagents) inherit the parent sandbox. Use a restricted parent when the review must not write. A prompt alone cannot enforce that boundary.
- **Thread limit:** `chezmoi/.chezmoidata/codex.yaml` sets `agents.max_concurrent_threads_per_session = 32` and `max_depth = 1`. The merge removes the old `max_threads` alias. Codex 0.177.3 accepts either spelling but rejects both together. The [config reference](https://learn.chatgpt.com/docs/config-file/config-reference) calls the automatic approval reviewer `auto_review`.
- **AGENTS.md is the routing-policy carrier**: Codex discovers it global →
  project with closer files overriding, so a stricter scoper/review policy can
  live inside a sensitive subtree (payments, auth) and override the global one.
- Codex's own guidance: start parallelism with read-heavy work (exploration,
  tests, triage, summarization); be conservative with parallel writers.

## Quirks

- **Skill descriptions are on (2026-12-27)**: `codex.yaml` sets `features.omit_skill_descriptions: false` and `skills.max_context_tokens: 10000`.[^codex-skill-descriptions] Codex 0.176.0 and later omit each skill description from the listing by default, so the model picks a skill by name only. A replay on `gpt-6.2-sol` at high effort ran 37 one-turn probes in a fresh repository, with the live catalog of 82 skill names. The right skill loaded in 73 of 93 trials without descriptions and in 61 of 62 with them. Eight probes missed at least once without descriptions and one with them (two-sided sign test over probes, p = 0.016). The misses without descriptions were on core workflows: `affinage` 0 of 3, `melt` 0 of 3, `briesearch` 1 of 3. A run on `gpt-6.3-astra` at medium effort gave 79 of 93 against 62 of 62. Descriptions add about 6,300 input tokens to the first turn and did not cause a skill load on the no-skill probes (12 of 12). The score is skill loading, not the quality of the result, and the probes are one-turn prompts. A smaller catalog did not repair the misses on `gpt-6.3-astra` (3 of 10 trials), so do not expect pruning to replace this setting. Revisit when the Codex minor version, the default model, or the catalog size changes much.
- **Codex update review (2026-10-31)**: The source pin advances from `rust-v0.162.1` to `rust-v0.166.0`.[^codex-166-pin] Release 0.163 removes the patched zsh backend. Release 0.164 retires the `worktrees` and voice feature flags. The authoritative registry sets neither retired flag.[^codex-163-164] Releases 0.165 and 0.166 add provider, model, session, and terminal features. Their notes report no required hook or per-agent configuration migration.[^codex-165-166] Keep the sandbox temporary-directory workaround; this review does not verify a fix. PR #1150 records the earlier 0.155.0–0.159.3 survey. PR #1451 records the 0.163.0–0.164.0 survey. This update preserves those reviews and does not advance a reconciliation marker.[^codex-pr-surveys]

- **Output verbosity (2026-12-06)**: `codex.yaml` sets the global `model_verbosity: "low"` to shorten final answers.[^codex-verbosity] The key is a root scalar, so it covers the main session and every sub-agent. A live check on codex-cli 0.166.0 ran `codex exec` on `gpt-6.1-sol`, `gpt-6-sol`, `gpt-6-luna`, and `gpt-6-astra`. Each call exited 0 and logged no verbosity or unsupported-parameter line. For one prompt, `low` gave a 211-word answer and `high` gave a 428-word answer. That is one sample per arm, so it shows direction only. The merge preserves undeclared root keys, so removal from `codex.yaml` does not remove the key from a live `config.toml`. Claude Code has no equivalent key; it uses `outputStyle: "Concise"`.
- **Dedicated uv cache (2026-10-14)**: Codex sets `UV_CACHE_DIR` to `~/.cache/codex-tmp/uv-cache`.[^codex-uv-cache] This keeps dependency-cache writes inside the existing writable root. It prevents shared-cache lock failures without granting write access to `~/.cache/uv`.
- **codex-cli pin (2026-10-15 doc-drift pass)**: `chezmoi/dot_config/mise/config.toml` bumped `aqua:openai/codex` from `rust-v0.160.0` to `rust-v0.162.1` (reconciled marker was 0.159.3). The 0.160.0 and 0.161.0 release pages carried no readable notes in this pass, so those two are unchecked. Visible 0.160.1, 0.162.0, and 0.162.1 notes touch no hook event, matcher, or timeout schema, and no per-file `~/.codex/agents/<n>.toml` field. 0.162.0 adds managed Git worktree tools (behind the `worktrees` feature flag), dynamic tool inheritance for fresh V2 sub-agents, and `tui.mouse_scroll_speed`. It also rejects unknown `tui` keys under strict config validation (#50525); the only `tui` key this repo's `codex.yaml` touches is Codex's own `tui.model_availability_nux`, so this is expected to be a no-op. 0.162.0 hardens the Linux sandbox (writable sandbox-construction executables are rejected; ripgrep config cannot weaken deny globs). The `/tmp` placeholder leak in the sandbox-temp-dir note above is not reported fixed in these notes, so keep the `~/.cache/codex-tmp` workaround. CI must run the project tests.
- **codex-cli pin (2026-09-10 doc-drift pass)**: `chezmoi/dot_config/mise/config.toml` bumped `aqua:openai/codex` from `rust-v0.153.4` to `rust-v0.154.0`. Checked the [rust-v0.154.0 release](https://github.com/openai/codex/releases/tag/rust-v0.154.0) against all four governed surfaces (this doc, `agents/hooks/registry.yaml`, `agents/registry.yaml`, the mise pin): headline items (GPT-6-Astra model/Bedrock catalog entries, experimental `--worktree`/`/worktree` session isolation, inline question answering, a Windows daemon server, Vim replace mode, richer `/copy`) are all product-surface, not config/schema, and none of the release's bug fixes touch the hook event/matcher/timeout schema or the per-file `~/.codex/agents/<n>.toml` schema (`name`/`description`/`developer_instructions` + optional overrides). One deprecation worth flagging: **the `codex mcp-server` entry point was removed** in this release; a repo-wide `grep -ri mcp-server` confirms nothing here ever invoked it (the only hits are unrelated — Serena's own `start-mcp-server` arg, Copilot's `mcp-config.json`, and doc/test examples), so this is a pure no-op for us. The open roles/multi-agent-V2 design question tracked in [dotfiles#503](https://github.com/paulnsorensen/dotfiles/issues/503) is unaffected — 0.154.0 adds nothing to that surface.
- **codex-cli pin (2026-08-30 doc-drift pass)**: `chezmoi/dot_config/mise/config.toml` bumped `aqua:openai/codex` from `rust-v0.146.0` to `rust-v0.151.0`. Surveyed the intervening releases (0.147.0–0.151.0) against this repo's governed Codex surfaces (hooks registry, sub-agent registry, this doc, the mise pin): the only change found to reach anything this repo configures is background/async hooks, called out above and in `agents/hooks/registry.yaml`'s `async` field comment. Everything else in that range (Bedrock provider, `codex agents`/`codex doctor`/`codex queue` commands, thread credits, session fork/export/archive, `max`/`ultra` SDK reasoning effort, MCP tool-result rewriting extensions) is either a product-surface change with no config/doc footprint here, or (the `Interrupt` hook event some third-party changelogs attribute to 0.150.0) not corroborated by the official hooks doc's event list as of this pass — not added on that basis.
- **Sandbox temp dir is off /tmp (2026-10-06)**: workspace-write makes `/tmp` a writable root unless `sandbox_workspace_write.exclude_slash_tmp = true` (codex-rs `protocol.rs`, tag rust-v0.160.0). The Linux bubblewrap helper creates empty placeholder mount targets (`.git`, `.codex`, `.agents`, `.aws`) in writable roots and leaks them when a run crashes (`linux_run_main.rs` `register_synthetic_mount_targets` / `cleanup_synthetic_mount_targets`). A leaked empty `/tmp/.git` broke git discovery for every tool under `/tmp`, so pytest temp dirs failed tests in other repos (2026-10-03..06). TMPDIR is unset in Codex processes on crabbot, so `codex.yaml` also sets `writable_roots` and `shell_environment_policy.set.TMPDIR` to `~/.cache/codex-tmp`. The merge script expands `~/` because TOML cannot. No upstream issue covered the leak as of 0.160.1.
- **Legacy hook migration**: the renderer one-time-removes legacy `[[hooks.<event>]]` blocks (written by the retired `agents/hooks/sync.sh`) so a managed hook doesn't fire twice — Codex merges `hooks.json` + `config.toml` hooks at load.

[^codex-verbosity]: `chezmoi/.chezmoidata/codex.yaml:28-30`; `tests/sync-codex-sources.bats:78-79`.
[^codex-skill-descriptions]: `chezmoi/.chezmoidata/codex.yaml` (`features`, `skills`); `tests/sync-codex-sources.bats` ("shows skill descriptions"). Method and raw counts: `codex exec` replay in an isolated `CODEX_HOME`, 185 trials, 0 invalid, recorded in the description of the PR that added the setting.
[^codex-166-pin]: `chezmoi/dot_config/mise/config.toml:89`.
[^codex-163-164]: [0.163.0 release](https://github.com/openai/codex/releases/tag/rust-v0.163.0); [0.164.0 release](https://github.com/openai/codex/releases/tag/rust-v0.164.0); `chezmoi/.chezmoidata/codex.yaml:25-61`.
[^codex-165-166]: [0.165.0 release](https://github.com/openai/codex/releases/tag/rust-v0.165.0); [0.166.0 release](https://github.com/openai/codex/releases/tag/rust-v0.166.0).
[^codex-pr-surveys]: [PR #1150](https://github.com/paulnsorensen/dotfiles/pull/1150/files); [PR #1451](https://github.com/paulnsorensen/dotfiles/pull/1451/files).

## Codex skill description budget

Keep the 10,000-token budget for skill descriptions. Test 6,000 on unseen prompts before lowering it. The smaller budget cut median input by 18.3% on four prompts that used no tools. That is not a saving across complete tasks.[^budget]

With 89 entries, each budget (4,000, 6,000 and 10,000) routed 30 of 31 skill prompts correctly and left all six no-skill prompts alone. Each missed a different prompt. The score measures the first skill choice, not whether the skill loaded or completed the task. Do not pool it with the earlier skill-loading results.

The 4,000-token listing cut the `mold` description before “concurrency”. On a job-locking design prompt, Codex chose `culture` instead of `mold` twice in three attempts at 4,000 and never at the larger budgets. The repeats targeted the initial misses. They suggest a risk from clipping, not proof of the cause.

[^budget]: Local routing replay, 2026-12-28, dotfiles `0c88d528`, Codex CLI 0.180.0, `gpt-6.2-sol` at high effort. Each prompt ran in a fresh read-only process with its own `skills.max_context_tokens` setting. The managed default is in `chezmoi/.chezmoidata/codex.yaml:67-69`. Median input including cache hits on the same four prompts: 14,124, 15,787.5 and 19,320 tokens, respectively. Each of the three missed prompts ran twice more per budget.

## Skill discovery hypotheses and failure modes

When Codex appears not to have a repo skill, distinguish four different cases:

1. **Using slash-command syntax for a skill.** Codex does not create one slash command per skill. Official Codex docs list `/skills` as the skill picker and `$<skill-name>` as explicit skill mention; `/harness-doctor` is not a valid Codex skill invocation. Custom prompts can be slash-invoked as `/prompts:<name>`, but those are deprecated and are a separate mechanism from skills.

2. **Installed but omitted from the initial prompt.** Codex's official skills docs say the initial in-context skill list is capped (roughly 2% of context, or 8,000 chars when unknown), and large installs may have skills omitted from that list. That cap only affects discovery/implicit routing; Codex can still read the full `SKILL.md` when a skill is selected. This explains a session where `harness-doctor` existed under `~/.agents/skills/harness-doctor/SKILL.md` and was listed by `npx --yes skills list --global`, but the session's advertised skill list did not mention it. Long frontmatter descriptions make this worse: `harness-doctor` had a 1,042-character description during the 2026-06-12 audit.

3. **External source name is not the installed skill name.** `skills/_registry.yaml` lists sources. `chezmoi/lib/install-external.sh` installs skills by the names in their `SKILL.md` files. Use the skill name rather than a source-prefixed name.

4. **Stale source-qualified references can leak into rendered agent metadata.** `agents/registry.yaml` still used `easy-cheese:cheez-search`, `easy-cheese:cheez-read`, and `easy-cheese:cheez-write` in several agent `skills:` lists during the 2026-06-12 audit (`agents/registry.yaml:27`, `:63`, `:109`, `:216-217`, `:232-233`, `:250-251`, `:268-270`). The live install showed the actual Easy Cheese skills present as un-namespaced directories, but rendered Claude agent frontmatter still referenced `easy-cheese:...`. Treat that as a dotfiles bug, not a missing install; fix the registry references or make renderers normalize source-qualified names.

Fast diagnosis checklist:

```bash
npx --yes skills list --global
# Look for the skill's actual installed name and path.

ls ~/.agents/skills/<name>/SKILL.md
ls ~/.codex/skills/<name>/SKILL.md  # optional compatibility mirror, not Codex's only source

python3 - <<'PY'
import tomllib, pathlib
print(tomllib.loads(pathlib.Path('~/.codex/config.toml').expanduser().read_text()).get('skills'))
PY
# If this prints None, no [[skills.config]] disables are present.
```

If a skill is on disk and not disabled, first suspect wrong invocation syntax, initial-list budget, or a naming mismatch. If it is absent from disk, inspect `skills/_registry.yaml`, `chezmoi/lib/install-external.sh`, and the last `dots sync` output.

[^codex-uv-cache]: `chezmoi/.chezmoidata/codex.yaml:40-46`; `tests/sync-codex-sources.bats:81-109` verifies absolute paths, stale-value replacement, and unchanged writable roots.

_Source: Codex 0.177.3 strict configuration check, OpenAI subagent documentation, and the managed configuration; Codex routing replay · Updated: 2026-12-28 · Supersedes: copy-once settings and per-agent sandbox enforcement assumptions_
