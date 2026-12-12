# Harness Permission Models & How `ap` Maps Onto Them

The three `ap` harnesses — Claude Code, Codex, and Copilot — each have a different permission/tool-access model: different surfaces, vocabularies, and precedence. Permission control splits into three orthogonal levers:

1. **Per-command / per-tool rules** — "allow `git status`, deny `rm`, allow this one MCP tool." Fine-grained allow/deny lists keyed on a command or tool name. This is what people usually mean by "the allowlist."
2. **Posture / mode** — the coarse stance: read-only vs. write, sandbox confinement, how aggressively the agent pauses to ask.
3. **MCP-tool scoping** — which tools a given MCP server even *exposes* to the model, upstream of any allow/deny rule.

`ap` declares permissions once and lowers them per harness. The mapping is lossy and uneven: no single lever reaches all three targets with full vocabulary, and some native surfaces remain intentionally outside renderer ownership.

For renderer mechanics see [[agent-profile]]; for each harness's wider config surface see [[../harnesses/index]].

## TL;DR

- **`ap` ships no default permissions.** No hardcoded default set anywhere in the package (verified: zero `DEFAULT_ALLOW`/`DEFAULT_DENY` constants). Permissions are *purely profile-declared*; if a `profile.yaml` declares nothing, nothing is written and the harness falls back to the user's own live config. `ap` only layers additively. The one exception is an **isolated** Claude launch, which cuts inheritance (`--setting-sources ""`) so its surface is exactly its declared `tools` + deny.
- **Three levers, not one.** Per-command rules reach Claude through config and Codex through its `.rules` DSL; Copilot exposes runtime flags only. Posture reaches all three through different surfaces. MCP-tool scoping is statically expressible in all three, but no single channel carries the full vocabulary.
- **Where `ap` is lossy today:** Codex per-command rules, MCP scoping, and isolated-launch posture are implemented. Codex profile-driven posture, and Copilot MCP exposure remain gaps.

## How `ap` declares permissions

Two channels in `profile.yaml`, both defaulting to empty:

| Channel | Profile key | Merges from `include:`? | Used by |
|---|---|---|---|
| Install / project render | `settings.permissions_allow` / `settings.permissions_deny` | yes — union + sorted (`parse.py`) | Claude settings, Codex `.rules` + MCP scopes, Copilot launch flags |
| Launch overlay (isolated) | top-level `permissions_allow` / `permissions_deny` | **no** — outermost profile only | isolated Claude launch |

The isolated top-level fields are launch-only. Nested `settings.*` fields feed renderers and `ap copilot-flags`; the deny channel union-merges through includes. Claude's live baseline is separately owned by the canonical permissions fragment and chezmoi settings source.

---

## Lever 1 — Per-command / per-tool rules

Fine-grained allow/deny keyed on a command (`Bash(git:*)`), a file path (`Read(...)`), or an MCP tool (`mcp__server__tool`). This is the lever with the widest *vocabulary* divergence and the one Codex/Copilot can't express in config at all.

### Claude Code — full allow / deny / ask, the richest surface `<certain>`

The only harness with a first-class deny path in config.

- **Surface:** `settings.json` → `permissions: { allow: [], deny: [], ask: [] }`. CLI: `--allowedTools` / `--disallowedTools` (skip-the-prompt), `--tools` (availability — restricts the model's context).
- **Precedence:** evaluated **deny → ask → allow**, first matching rule wins. Rules **merge across all scopes** (managed > CLI > local > project > user) — a deny at *any* level cannot be cancelled by an allow at another.
- **Rule syntax:** `Bash(cmd:*)` (`:*` = trailing wildcard; space before `*` enforces a word boundary; compound commands split on `&&`/`||`/`;`/`|`/newline, matched per-subcommand; wrappers like `timeout`/`nice`/`xargs` stripped first). Bare `Bash` (≡ `Bash(*)`) removes the tool from context; scoped `Bash(rm *)` leaves it visible but blocks matches. Path tools anchor: `//abs`, `~/home`, `/project-root`, `./cwd`; `*` = one dir depth, `**` = recursive. Also `WebFetch(domain:example.com)`, `Agent(Explore)`.
- **Docs:** [settings](https://code.claude.com/docs/en/settings) · [permissions](https://code.claude.com/docs/en/permissions) · [cli-reference](https://docs.anthropic.com/en/docs/claude-code/cli-reference)

### Codex — **no per-command rule-list in config** `<certain>`

The key surprise: there is **no `allowed_commands` / `trusted_commands` / `permissions.allow` array** in `config.toml` (verified three ways — `codex-config-reference.md:49`, the exec-policy page, and agent-approvals-security). Per-command allow/deny lives in a *separate* file with a DSL: the **execpolicy `.rules`** at `~/.codex/rules/default.rules` (Starlark-like `prefix_rule()` / `exact_rule()` with `decision = allow | prompt | forbidden`). The TUI "always allow" writes here automatically; `--ignore-rules` skips it for a run. **Update (#264 / #272):** this DSL file is no longer TUI-only — `ap` now *writes* Codex `.rules` (the user-level floor to `~/.codex/rules/` via #264's `_write_rules`, and the per-repo overlay to `<repo>/.codex/rules/ap-canonical.rules` via #272), so `ap` **can** lower per-command rules onto Codex through the execpolicy file — just not through `config.toml`. The earlier "`ap` cannot lower a per-command rule onto Codex" framing held only before #264. (Codex *does* expose the other two levers — see below.) See [Project-scoped permission overlay](#project-scoped-permission-overlay-ap-perms).

### Copilot CLI — runtime flags only, no config `<certain>`

Per-tool allow/deny is runtime `--allow-tool` / `--deny-tool`; deny wins over allow. `ap copilot-flags` lowers the nested permission channel for the Copilot wrapper, but there is no persistent Copilot config surface for these rules.

**Lever-1 reach:** Claude receives settings rules; Codex receives its `.rules` DSL; Copilot receives wrapper flags.

---

## Lever 2 — Posture / mode

The coarse stance: read-only vs. write, sandbox confinement, gate aggressiveness. This is the lever **Codex renders most cleanly**, and the one that maps an isolated `review`-style profile to a genuinely read-only run.

- **Claude** `<certain>` — `defaultMode` / `--permission-mode`: `default`, `acceptEdits`, `plan`, `auto`, `dontAsk`, `bypassPermissions`. `--setting-sources ""` (or `settingSources: []`) disables the three filesystem sources (managed policy still loads). `permissions.additionalDirectories` grants file access only; `--add-dir` also loads skills/plugins.
- **Codex** `<certain>` — two static `config.toml` keys: `sandbox_mode` (`read-only` | `workspace-write` | `danger-full-access` — what the process *can* do) and `approval_policy` (`untrusted` | `on-request` | `never`; `on-failure` deprecated — when Codex *pauses to ask*), including the granular form `approval_policy = { granular = { sandbox_approval, rules, mcp_elicitations, request_permissions, skill_approval } }` (`codex-config-reference.md:10-29`). An isolated read-only profile maps directly to `sandbox_mode = read-only` + `approval_policy = untrusted`. CLI: `--sandbox`, `--ask-for-approval`/`-a`, `--dangerously-bypass-approvals-and-sandbox`/`--yolo`.
- **Copilot** `<certain>` — `--allow-all-tools` (env `COPILOT_ALLOW_ALL`), `--allow-all`/`--yolo`; `~/.copilot/config.json` `trustedFolders` (path trust, not tool perms); a `preToolUse` hook can return `permissionDecision: allow|deny`.
- **Docs:** Codex [config-reference](https://developers.openai.com/codex/config-reference) · [exec-policy](https://developers.openai.com/codex/exec-policy) · [cli/reference](https://developers.openai.com/codex/cli/reference)

**Lever-2 reach:** Codex (richest static surface), Claude (`defaultMode`/`--permission-mode`), and Copilot (flags + `trustedFolders`).

---

## Lever 3 — MCP-tool scoping

Which tools a server exposes to the model — upstream of allow/deny. This is the only lever statically expressible in all three `ap` harnesses, so it is the natural backbone of a cross-harness model.

- **Claude** `<certain>` — `mcp__server__tool` / `mcp__server__*` rules in the same `permissions.allow`/`deny` surface as Lever 1.
- **Codex** `<certain>` — `[mcp_servers.<name>]` → `enabled_tools` (allowlist) / `disabled_tools` (denylist), plus `tools.<tool>.approval_mode` (`auto`|`prompt`|`approve`) and `default_tools_approval_mode` (`config-reference`).
- **Copilot** `<certain>` — per-MCP-server `tools` field in `~/.copilot/mcp-config.json` controls exposure (`["*"]` = all; a named list restricts) (`copilot-cli-permissions-raw.md:57-72`). Plus `~/.copilot/settings.json` `disabledMcpServers`/`enabledMcpServers`.

**Lever-3 reach:** all three natively. `ap` currently renders it for Claude through permission rules and for Codex through `enabled_tools` / `disabled_tools`; Copilot remains a renderer gap.

---

## What `ap` renders today

Native capability (above) is not the same as what `ap` lowers. Current render state per lever:

| Harness | Lever 1 (per-command rules) | Lever 2 (posture) | Lever 3 (MCP scoping) | File written |
|---|:---:|:---:|:---:|---|
| **Claude** (install) | ✅ allow only † | ✗ | via Lever 1 | `.claude/plugins/local/<profile>/settings.json` |
| **Claude** (isolated) | ✅ allow **+** deny | ✅ `--setting-sources ""` + `--tools` | via Lever 1 | ephemeral `settings.json` |
| **Codex** | ✅ via `.rules` DSL (#264/#272) | launch: Auto pinned (#324) ◊ | ✅ `enabled_tools`/`disabled_tools` (#272) | `.codex/rules/ap-canonical.rules` + `config.toml` |
| **Copilot** | ✗ (flags-only) | ✗ | ✗ not rendered | — |

† Claude install writes plugin-scoped `permissions.allow` if non-empty (`claude.py:472-484`); the live root `settings.json` merge never touches permissions. Deny is written only on the isolated launch path (`overlay.py`).
◊ The isolated **launch** overlay (`overlay.py:_write_codex_config`, #324) pins Codex's Auto perms — `approval_policy = "on-request"`, `approvals_reviewer = "auto_review"`, `sandbox_mode = "workspace-write"`; regression `test_overlay.py:test_codex_isolated_config_defaults_to_auto_permissions`. This is *launch* posture only; the install/perms render still emits no `sandbox_mode`/`approval_policy`. Codex Lever 1 (`.rules`) and Lever 3 (`enabled_tools`/`disabled_tools`) render via `render()` and `render_project_permissions` (`codex.py:97-98,600-612`, #264/#272); see [Project-scoped permission overlay](#project-scoped-permission-overlay-ap-perms).

Net: a profile's per-command rules reach Claude and Codex, and Copilot is flags-only. Posture is rendered for isolated Claude and Codex launches. MCP scoping is rendered for Claude and Codex. Remaining gaps are profile-driven Codex posture, and Copilot.

## Project-scoped permission overlay (`ap perms`)

`ap perms` (#272, issue #267) is a **third render path** alongside install and launch: a per-repo permission overlay that lowers into a repository's *project* config, layering **additively** on top of the #264 user-level canonical floor. It is the first `ap` path that writes permission files into a target repo rather than `$HOME`.

- **Surface:** `ap perms [--local] [--target <repo>] [--harness claude,codex]` (`cli.py` `cmd_perms`). Default writes committed `<repo>/.claude/settings.json` + `<repo>/.codex/{config.toml, rules/ap-canonical.rules}`; `--local` writes the gitignored personal Claude `settings.local.json` and **skips Codex** (no personal-settings analog) with a one-line note. `/setup-perms` is the driver.
- **Declaration:** `<repo>/.agent-profiles/_permissions/profile.yaml` — the *same* `_permissions` schema as the floor, committed as the repo's source of truth.

### Why fixed-path + standalone parse (the two non-obvious calls) `<certain>`

1. **Fixed-path resolution, never name-discovery.** `cmd_perms` builds `<target>/.agent-profiles/_permissions/profile.yaml` directly and errors if absent. Using `find_profile_dir("_permissions")` would fall through the search roots to the **global floor** (`$DOTFILES_DIR/profiles/_permissions`) when a repo lacks its own fragment — silently rendering the machine floor into the repo. The error-if-absent guard is what makes "no overlay" safe.
2. **Standalone parse, never `include: [_permissions]`.** The fragment is parsed on its own (`parse_manifest(frag.parent)`). Routing it through `include: [_permissions]` would make `parse._merge_two` **union the floor's allow list into** the overlay (and `_parse_with_includes` takes `permissions_*` from the outermost profile only), so the project file would carry floor+overlay — a leaky replacement, not an additive delta. Standalone parsing keeps the project file a pure delta. Two tests lock this: a known floor entry (`Bash(git:*)`) must not appear in a project render whose fragment never declared it.

### Renderer reuse, not new logic `<certain>`

Both renderers gained one thin public method, `render_project_permissions(manifest, target, *, local=False)`, reusing the #264 writers retargeted from `$HOME` to the repo:

- **Claude** (`claude.py`) reuses `_merge_root_settings` semantics — owns `permissions.{allow,deny}`, preserves sibling keys (`defaultMode`, user `mcpServers`), idempotent. For a perms-only fragment it writes *only* the permissions block (no plugins / skills / agents / mcps).
- **Codex** (`codex.py`) calls `_write_rules` (lever 1 → `.codex/rules/ap-canonical.rules`) + `_write_mcp_tool_scopes` (lever 3 → `[mcp_servers.<s>] enabled_tools` / `disabled_tools` in `.codex/config.toml`). Both derive their working set from the canonical `Bash(...)` / `mcp__*` rules themselves, so a perms-only fragment drives them fully. No-op under `--local`.

A `--harness` value resolving to neither claude nor codex errors loudly — it is **not** silently dropped (perms supports only those two).

### Scope and the Codex caveats

- **Claude + Codex only.** Copilot has no repo-committable permission file (flags / interactive only) — deferred to #268. Same Lever-1 reach limit as above, now reflected in the project path.
- **Codex trust gate** `<certain>` — untrusted projects skip *all* `<repo>/.codex/` layers, so the Codex half is inert until the user trusts the repo (an explicit user act; `ap` does **not** auto-write trust markers). Expected behaviour, not a bug.
- **Codex partial-table merge** `<speculative>` — the overlay writes `<repo>/.codex/config.toml` carrying only `[mcp_servers.<s>] enabled_tools` (no `command` / `args`), relying on Codex merging it with the user-level server definition at runtime for trusted projects. Documented per research but unverified without a live Codex binary; if Codex does not merge partial server tables, the project config would need the server `command` re-declared.

### Why committing rendered config is correct here

The repo's general rule is "never commit rendered artifacts." The project overlay is the deliberate exception: the rendered `<repo>/.claude/settings.json` and `<repo>/.codex/` files are consumed by Claude / Codex *in that downstream repo*, and committing them is the point — zero-friction permissions for teammates who clone it. The *source* (`.agent-profiles/_permissions/profile.yaml`) is committed too; re-rendering is idempotent, so there is no drift class here to self-heal.

### Committed overlay is path-agnostic; destructive rules go local `<certain>`

The committed surface (fragment + rendered `settings.json` + `.codex/`) carries only portable, path-free rules. Destructive commands scoped to the project root (`Bash(mkdir /abs/path/*)` …) embed the clone's absolute path — committing them would bake one machine's path (and username) into every clone, where the rule silently matches nothing. `/setup-perms` therefore merges the destructive set into the gitignored `.claude/settings.local.json` instead; Claude unions allow rules across scopes, so committed-portable + local-destructive compose at runtime. Two consequences to know:

- **Codex never receives destructive path rules** — it has no personal-layer analog (`ap perms --local` skips it), so Codex prompts for destructive commands. Expected, not a renderer gap.
- **`ap perms --local` owns `settings.local.json`'s `permissions.{allow,deny}` wholesale** — a bare re-render replaces them with just the fragment's portable set, dropping the merged destructive layer (and any hand-curated entries). Re-run `/setup-perms --local` to restore. This overwrite-ownership is the documented semantics, not a bug.

## Planned fixes & remaining gaps

1. **Claude `settings.permissions_deny` not consumed.** The install renderer writes allow rules only; isolated launch writes deny rules.
2. **Codex profile-driven posture renderer.** Isolated launch pins one posture, but does not lower a profile-declared posture or the granular approval form.
3. **MCP-scoping renderer for Copilot.** Its `mcp-config.json` supports static tool restriction, but `ap` does not emit it.

The through-line: **no single channel reaches all three harnesses with full vocabulary.** Declare intent once, then lower it per lever: per-command rules to Claude/Codex, posture to all three native surfaces, and MCP scoping to all three server schemas. (Cursor removed 2026-12-11; its notes are in Git history.)

## Provenance

Native-model facts extracted via `/briesearch` (2026-06-02) from each vendor's official docs (URLs cited inline); raw bodies under `.cheese/research/harness-perms/raw/`. `ap` mapping + the render specs grounded by reading `agent_profile/renderers/*.py` + `overlay.py` + `parse.py` (file:line in the specs). Codex correction (`478705f`, this PR) replaced the false "Codex has no static config permission surface" framing with the per-lever split above.

See also [[agent-profile]] · [[config-drift]] · [[../harnesses/claude]]
