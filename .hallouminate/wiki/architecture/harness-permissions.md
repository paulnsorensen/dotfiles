# Harness permissions

Claude Code and Codex use different permission rules. Check three separate controls:

1. **Per-command / per-tool rules** — "allow `git status`, deny `rm`, allow this one MCP tool." Fine-grained allow/deny lists keyed on a command or tool name. This is what people usually mean by "the allowlist."
2. **Posture / mode** — the coarse stance: read-only vs. write, sandbox confinement, how aggressively the agent pauses to ask.
3. **MCP-tool scoping** — which tools a given MCP server even *exposes* to the model, upstream of any allow/deny rule.

Edit the native harness configuration, not a shared permissions file. See [[../harnesses/index]] and [[auto-mode-allow-rules]].

## Lever 1 — Per-command / per-tool rules

Fine-grained allow/deny keyed on a command (`Bash(git:*)`), a file path (`Read(...)`), or an MCP tool (`mcp__server__tool`). This is the lever with the widest *vocabulary* divergence because Codex uses a separate rules file.

### Claude Code — full allow / deny / ask, the richest surface `<certain>`

The only harness with a first-class deny path in config.

- **Surface:** `settings.json` → `permissions: { allow: [], deny: [], ask: [] }`. CLI: `--allowedTools` / `--disallowedTools` (skip-the-prompt), `--tools` (availability — restricts the model's context).
- **Precedence:** evaluated **deny → ask → allow**, first matching rule wins. Rules **merge across all scopes** (managed > CLI > local > project > user) — a deny at *any* level cannot be cancelled by an allow at another.
- **Rule syntax:** `Bash(cmd:*)` (`:*` = trailing wildcard; space before `*` enforces a word boundary; compound commands split on `&&`/`||`/`;`/`|`/newline, matched per-subcommand; wrappers like `timeout`/`nice`/`xargs` stripped first). Bare `Bash` (≡ `Bash(*)`) removes the tool from context; scoped `Bash(rm *)` leaves it visible but blocks matches. Path tools anchor: `//abs`, `~/home`, `/project-root`, `./cwd`; `*` = one dir depth, `**` = recursive. Also `WebFetch(domain:example.com)`, `Agent(Explore)`.
- **Docs:** [settings](https://code.claude.com/docs/en/settings) · [permissions](https://code.claude.com/docs/en/permissions) · [cli-reference](https://docs.anthropic.com/en/docs/claude-code/cli-reference)

### Claude deny rules for actions that cannot be undone

A Claude deny rule is for an action that cannot be undone. Claude Code checks a deny rule before the auto mode classifier, so the classifier never sees a matching call. Both statements come from Anthropic's post "Rethinking Claude Code best practices". The source page is [[sources/rethinking-claude-code-best-practices]].

- The test for a deny rule is one question: if the agent gets this wrong once, can it be taken back? Wrong code can be reverted. Discarded uncommitted changes, or a key read into the transcript, cannot.
- A Bash deny rule matches only the command text. `Bash(git checkout -- *)` does not block `git checkout .` or `sh -c 'git checkout -- .'`. This is why this repo uses the `git-guard` hook for destructive git commands. The hook blocks `git checkout .` on a dirty tree, but it does not look inside `sh -c`, so the second form still gets past it. See [[cross-harness-guards]].
- A `Read` deny rule also covers `cat`, `head`, and `sed`, but only when the command names the file. `grep -r`, a script, `cat .env*`, and `source .env` get past it.
- `Read(/.env)` covers the repo root only, and `Read(.env)` covers every folder. A variant such as `.env.production` needs its own rule.
- Claude Code reads project settings only from the folder where it starts.
- With the Bash sandbox on, the operating system also enforces `Read` deny rules for every program that a command starts.

*Source: [[sources/rethinking-claude-code-best-practices]] · Updated: 2026-12-19 · Supersedes: none*

### Codex — **no per-command rule-list in config** `<certain>`

The key surprise: there is **no `allowed_commands` / `trusted_commands` / `permissions.allow` array** in `config.toml` (verified three ways — `codex-config-reference.md:49`, the exec-policy page, and agent-approvals-security). Per-command allow/deny lives in a *separate* file with a DSL: the **execpolicy `.rules`** at `~/.codex/rules/default.rules` (Starlark-like `prefix_rule()` / `exact_rule()` with `decision = allow | prompt | forbidden`). The TUI "always allow" writes here automatically; `--ignore-rules` skips it for a run.

**Lever-1 reach:** Claude uses settings rules. Codex uses its `.rules` DSL.

### Codex managed rules file (2026-12-19)

The Codex rules file `chezmoi/private_dot_codex/rules/dotfiles.rules` mirrors the Claude deny rules for `sudo`, `bws`, and `security`. Chezmoi deploys it to `~/.codex/rules/dotfiles.rules`. It is the Codex mirror that ADR-004 in [[adr/land-agent-secret-broker]] named as follow-up F004. Codex loads every `.rules` file in `rules/` next to an active config layer, so the file works beside the `default.rules` file that the TUI writes.[^codex-rules]

- The file holds `forbidden` rules only. The strictest decision wins, so a later broad allow rule in `default.rules` does not open these commands.
- The file holds no `allow` rule. Codex runs an allowed command outside the sandbox, so an allow rule is a larger grant than a Claude allow rule. `tests/codex-rules.bats` rejects an allow rule in the file.
- The file holds no `prompt` rule for `git push`, `gh pr merge`, or `gh api`. Codex has network access in the sandbox, so these commands run with no review. A `prompt` rule would send them to the approval flow. The config reference lists rule prompts as one approval category (`approval_policy.granular.rules`), and `approvals_reviewer = "auto_review"` sends approval requests to the reviewer agent.[^codex-config] No live session confirmed that a rule prompt reaches the reviewer and not the user. A prompt that reaches the user stops an unattended run. Confirm that with `git push --dry-run` in a Codex session before you add a `prompt` rule.
- The rules add friction and are not the boundary. A rule matches the start of the argument list only, so a command inside `bash -lc '...'` is not matched.
- `shell_environment_policy.ignore_default_excludes = false` removes each variable whose name contains `KEY`, `SECRET`, or `TOKEN` from the commands that Codex starts.[^codex-config] It is the Codex match for the Claude sandbox setting `credentials.envVars`. The repo does not set it, because a command line tool that reads an API key from the environment would stop working in Codex. The operator decides.

[^codex-rules]: <https://developers.openai.com/codex/rules> (fetched 2026-12-19).
[^codex-config]: <https://developers.openai.com/codex/config-reference> (fetched 2026-12-19).

*Source: OpenAI Codex documentation and `codex execpolicy check` on codex-cli 0.179.0 · Updated: 2026-12-19 · Supersedes: none*

---

## Lever 2 — Posture / mode

The coarse stance: read-only vs. write, sandbox confinement, gate aggressiveness.

- **Claude** `<certain>` — `defaultMode` / `--permission-mode`: `default`, `acceptEdits`, `plan`, `auto`, `dontAsk`, `bypassPermissions`. `--setting-sources ""` (or `settingSources: []`) disables the three filesystem sources (managed policy still loads). `permissions.additionalDirectories` grants file access only; `--add-dir` also loads skills/plugins.
- **Codex** `<certain>` — two static `config.toml` keys: `sandbox_mode` (`read-only` | `workspace-write` | `danger-full-access` — what the process *can* do) and `approval_policy` (`on-request` | `never`; `untrusted` is retired and `on-failure` is deprecated — when Codex *pauses to ask*), including the granular form `approval_policy = { granular = { sandbox_approval, rules, mcp_elicitations, request_permissions, skill_approval } }` (`codex-config-reference.md:10-29`). CLI: `--sandbox`, `--ask-for-approval`/`-a`, `--dangerously-bypass-approvals-and-sandbox`/`--yolo`.
- **Docs:** Codex [config-reference](https://developers.openai.com/codex/config-reference) · [exec-policy](https://developers.openai.com/codex/exec-policy) · [cli/reference](https://developers.openai.com/codex/cli/reference)

**Lever-2 reach:** Codex uses sandbox and approval settings. Claude uses `defaultMode` or `--permission-mode`.

---

## Lever 3 — MCP-tool scoping

Which tools a server exposes to the model — upstream of allow/deny.

- **Claude** `<certain>` — `mcp__server__tool` / `mcp__server__*` rules in the same `permissions.allow`/`deny` surface as Lever 1.
- **Codex** `<certain>` — `[mcp_servers.<name>]` → `enabled_tools` (allowlist) / `disabled_tools` (denylist), plus `tools.<tool>.approval_mode` (`auto`|`prompt`|`approve`) and `default_tools_approval_mode` (`config-reference`).

See also [[config-drift]] · [[../harnesses/claude]] · [[../harnesses/codex]].
