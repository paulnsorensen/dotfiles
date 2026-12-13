# Cross-harness plugin support

`agents/plugins/registry.yaml` feeds Claude's settings overlay and marketplace reconciler. They read existing Git checkouts from `~/.cache/ap/plugins/<key>` or use the configured `path:`. A missing checkout does not authorize pruning that marketplace.[^current]

[^current]: `chezmoi/dot_claude/modify_settings.json:196`, `chezmoi/.chezmoiscripts/run_onchange_after_sync-claude-plugins.sh.tmpl:78`, `chezmoi/lib/claude-plugin-reconcile.sh:116`.

## Populate the cache by hand

Nothing in dotfiles clones a `git:` plugin. The retired profile compiler did that. On a new machine, or after a cache loss, clone each `git:` entry before `dots sync`:

```bash
git clone --branch main https://github.com/paulnsorensen/milknado ~/.cache/ap/plugins/milknado
```

Use the entry key as the directory name and the `branch` of the entry. While the checkout is absent, the settings overlay writes `enabledPlugins` and `extraKnownMarketplaces` without that plugin, so Claude does not load it. The reconciler warns, keeps the ownership record of the plugin, and defers its prune.[^cache-manual]

A clone that you make after that sync needs one more step. The next `dots sync` restores the settings entries. But the reconcile script runs again only when the registry or the live plugin state changes, and a new checkout changes neither. Prime the plugin by hand with the two commands that the reconciler runs:

```bash
claude plugin marketplace add ~/.cache/ap/plugins/<key>
claude plugin install <key>@<marketplace name>
```

The marketplace name is the `name` field of `.claude-plugin/marketplace.json` in the checkout. To refresh a checkout, run `git -C ~/.cache/ap/plugins/<key> pull`.[^cache-late]

[^cache-manual]: `agents/plugins/registry.yaml:8-10`, `chezmoi/dot_claude/modify_settings.json:206-210,256-257`, `chezmoi/lib/claude-plugin-reconcile.sh:65-70`.
[^cache-late]: `chezmoi/.chezmoiscripts/run_onchange_after_sync-claude-plugins.sh.tmpl:12-26`, `chezmoi/lib/claude-plugin-reconcile.sh:80,103`.

## Historical design

The profile compiler, plugin decomposition, and command examples below describe the retired system. They are not installation instructions. See [[agent-profile]] for the retirement decision and [[operations/claude-dotfiles-ownership]] for current behavior.

## Path model: marketplace root vs payload root

**Critical distinction** — the `path:` or git-cloned cache in `registry.yaml` resolves to the **marketplace
root**, not the plugin payload root.

```
marketplace root:  ~/Dev/milknado/
  .claude-plugin/
    marketplace.json          ← {name: "milknado", plugins: [{source: "./plugins/milknado"}]}

payload root:      ~/Dev/milknado/plugins/milknado/
  .mcp.json                   ← {command: uvx, args: [milknado-mcp]}
  skills/
    harvest/SKILL.md
    load-roadmap/SKILL.md
    milknado-config/
      SKILL.md
      references/flavor-presets.md  ← NOT a skill
```

**What each path is used for:**

- `marketplace root` → registry `path:` field; `extraKnownMarketplaces` path;
  `claude plugin marketplace add` argument
- `payload root` → resolved from `marketplace.json plugins[].source` relative
  to marketplace root; `_source_dir` on all emitted items; `.mcp.json`,
  `skills/`, `agents/`, and `.claude-plugin/plugin.json` hooks are read here

**Why this matters:** `claude plugin marketplace add` and `extraKnownMarketplaces`
both require the directory containing `.claude-plugin/marketplace.json`. Pointing
them at the payload root fails silently with "Marketplace file not found".

---

## The decomposer seam: `ingest._expand_plugins`

The retired `ap` package's `expand_registries()` wired in
`_expand_plugins()` after the other four readers. Per plugin entry, the
decomposer:

1. Resolves the **marketplace root** (`path:` in the registry; supports
   `~/`, absolute, or repo-relative) — the dir holding
   `.claude-plugin/marketplace.json`.
2. Reads `marketplace.json`, picks the `plugins[]` entry whose `name` matches
   the registry key, and resolves its `source` to the **payload root** —
   relative to the marketplace root, or to
   `marketplace-root/<metadata.pluginRoot>` when that optional field is set
   (milknado inlines the full path in `source`; hallouminate uses
   `pluginRoot: "./plugins"` + `source: "./hallouminate"`). Both `source` and
   `pluginRoot` are rejected if absolute or containing `..`.
3. Reads `<payload>/.mcp.json` → MCP item(s), carrying the entry's `harnesses`
   and `gate_unless`.
4. Walks `<payload>/skills/<n>/SKILL.md` → `path:` skill items (one per named
   skill dir, skipping any subdir that lacks `SKILL.md` — e.g. `references/`).
5. Walks `<payload>/agents/*.md` → agent items, parsing leading YAML
   frontmatter for metadata while preserving the original body file.
6. Reads `<payload>/.claude-plugin/plugin.json` hooks → registry-style hook
   items; script hooks and literal command hooks can reach Claude and Codex.
7. Ignores `commands/`; there is no decomposed command primitive.
8. Stamps every emitted item's `_source_dir` **at the payload root**.

### C-var: env var validation for plugin MCPs

Mirrors `_expand_mcps`: a non-optional plugin MCP with an unset `${VAR}` raises
`EnvResolutionError`; an optional server with an unset var is silently dropped.
Env values are carried through as literals (not substituted at ingest).

### The canonical marketplace name rule

`marketplace_name` comes from `marketplace.json["name"]`, not the registry YAML
key. When they differ (which they can), the marketplace.json name is authoritative:

- `extraKnownMarketplaces` key = `marketplace_name`
- `enabledPlugins` key = `<name>@<marketplace_name>`
- `clean()` un-merges using `marketplace_name`

### The critical `_source_dir` rule

Every renderer resolves payload files via:

```python
Path(item["_source_dir"]) / item["path"]
```

`_source_dir` MUST be the plugin payload root, not the dotfiles repo root.
Mis-stamping silently copies from the wrong tree. This is the single most
common failure mode and is unit-tested explicitly:
`test_ingest_plugins.py::test_source_dir_is_payload_root_not_repo_root` proves
it fails under repo-root stamping.

---

## Registry schema (`agents/plugins/registry.yaml`)

Each entry requires exactly one source field — `git:` or `path:` (both or neither is a `ParseError`):

```yaml
plugins:
  <name>:
    # Source: exactly one required
    git: https://github.com/org/repo   # clone URL; cached in ~/.cache/ap/plugins/<name>
    branch: main                        # optional; default: main. Only with git:
    subdir: nested/subdir               # optional; only if marketplace root is nested in repo
    # -or-
    path: ~/Dev/myplugin               # local checkout marketplace root

    harnesses: [claude, codex]
    native: true              # native install on every drivable harness here
                              # ({claude, codex}); or false / [list]
    gate_unless: MY_ENV_VAR   # optional gate
    description: Human-readable description
```

**`git:` vs `path:` mutual exclusivity** — exactly one is required per entry. `git:` is the
portable form. The retired compiler shallow-cloned the repo into `~/.cache/ap/plugins/<KEY>` on
first use and refreshed it on later runs. Nothing does that now; see
[Populate the cache by hand](#populate-the-cache-by-hand). `path:` is the dev-machine
form for local checkouts. The two are mutually exclusive so the resolution is never ambiguous.

**`subdir:`** — optional; only needed when `marketplace.json` lives inside a subdirectory of
the cloned repo rather than the repo root. Relative paths only; `..` is rejected loud.

**`harnesses`** — explicit primitive membership list. For MCPs this remains
especially deliberate: blanket-wide membership taxes every per-request MCP-schema
token budget. For non-MCP plugin primitives, omitted `harnesses` defaults to all
harnesses that support that primitive. See [[architecture/mcp-secret-handling]]
for the token-cost tradeoff and [[architecture/agent-profile]] for how harnesses
membership flows.

**`native:`** — the unified native-install field. Resolves (via
`resolved_native_harnesses` in `ingest.py`) to the set of harnesses that get the
native marketplace install instead of decomposed primitives:

- `true` → every **drivable** harness in this entry’s `harnesses`. `DRIVABLE = {claude, codex}`.
- `false` / absent → decomposed everywhere (default).
- `[claude, ...]` → only the listed harnesses. Validated **fail-loud**: a member that is not in `DRIVABLE`, or not in this entry's `harnesses`, raises `ParseError` (a silent no-op is the failure this guards).

Legacy `claude_native` / `codex_native` booleans still parse — each `true` OR's
its harness into the resolved set.

The decomposer emits one `native_plugins` record per entry with a non-empty set.
It carries `claude_native` and `codex_native`, the MCP `servers` list, and the
marketplace root/name. Each renderer consumes only its own flag.

For every harness `h` in the set: DEDUP removes `h` from the decomposed MCP /
skill / agent / hook harness lists, and skills/agents are stamped with a
**per-harness** marker — `_from_native_plugin` (claude), `_from_codex_native_plugin`
(codex) — so each renderer skips only the items its own marketplace supplies.

Native install (per drivable harness):

- **claude** → registers the marketplace + enables the plugin in `settings.json`, primes via `claude plugin marketplace add`.
- **codex** → `codex plugin marketplace add` + `codex plugin add` (CLI-driven).

### Native re-namespacing + the renderer-side rewrite (Phase 4)

A native install re-namespaces plugin MCP tools to
`mcp__plugin_<plugin>_<server>__*` on that harness. Decomposed targets keep
their native bare-server naming (for example `mcp__<server>__*`), so
canonical permission references cannot assume the plugin namespace.

Resolution (**design A — renderer-side rewrite, canonical source untouched**):
`permissions.native_mcp_server_plugins(native_plugins, harness)` builds a
`server → plugin` map for plugins native on that harness, and
`rewrite_native_mcp_rules` rewrites `mcp__<server>__*` → `mcp__plugin_<plugin>_<server>__*`
before Claude merges its settings. This is a **no-op on decomposed harnesses** (empty map).
`rewrite_skill_allowed_tools` does the same for a skill's `allowed-tools`
frontmatter, but **only in the claude renderer's own `.claude/skills/` copy** —
`allowed-tools` is a Claude-enforced field and codex's skills live in a shared
`.agents/skills/` dir that cannot be safely per-harness rewritten. Codex tool
scopes are **not** rewritten: they apply to config.toml-managed (decomposed)
servers keyed by bare name; a native plugin's server is never in `[mcp_servers]`.

`hallouminate` is native on Claude and Codex. Claude rewrites the
`mcp__hallouminate__*` reference to `mcp__plugin_hallouminate_hallouminate__*`.
Canonical permission and skill sources do not change.

**`gate_unless`** — propagates to the decomposed MCP's `gate_unless` field,
using the same semantics as the MCP registry gate (see [[agents-dir]]). It
gates only the decomposed MCP items, not the native install paths.

---

## Per-harness reach

| Harness | Receives | Loses |
|---|---|---|
| claude | native marketplace install when `claude_native`; else MCP + skills + agents + hooks | custom `/commands` on decomposed path |
| codex | native marketplace install when `codex_native`; else MCP + skills + agents + hooks | custom `/commands` on decomposed path |

---

## The hybrid decision: native where available, decompose the rest

Claude and Codex have native plugin install paths.

Each drivable native harness gets an atomic marketplace install when included
in the plugin's resolved `native` set. Otherwise its renderer receives the
decomposed primitives. The three native decisions are independent.

---

## DEDUP: preventing double-registration for native installs

When a harness gets the plugin via its native install, adding the same MCP
server to that harness's decomposed config too would cause tool-name collision
and double token cost. DEDUP removes the natively-served harness from the
decomposed MCP's `harnesses` list:

- `claude_native` removes `claude` (native tools are `mcp__plugin_<name>_<server>__*`).
- `codex_native` removes `codex` (codex's MCP filter `mcps_for(..., "codex")`
  then naturally excludes the server from `config.toml`).
- Both flags strip both harnesses; if the result is empty, an empty `harnesses`
  list is emitted so the renderers' membership filter skips the item.

Skills and agents carry per-path skip flags so a natively-served harness's
renderer does not also copy them:

- `_from_native_plugin=True` → claude's `_write_skills` / `_write_agents` skip
  the item. Hook DEDUP removes `claude` from hook `harnesses` instead.
- `_from_codex_native_plugin=True` → codex's `_write_skills` / `_write_agents`
  skip the item. Hook DEDUP removes `codex` from hook `harnesses` instead.

The two flags are **independent on purpose**. A codex-only-native plugin stamps
only `_from_codex_native_plugin`, so claude (decomposed) still gets its skills
and agents; reusing `_from_native_plugin` would wrongly hide them from claude.

---

## Native renderer passes

**Claude** — `_render_native_plugins()` in `claude.py` consumes descriptors with
`claude_native: True`:

1. Reads `entry["marketplace_root"]` and `entry["marketplace_name"]`.
2. Writes `extraKnownMarketplaces[marketplace_name] = {source: {source: "directory", path: <marketplace_root>}}`.
3. Writes `enabledPlugins[f"{name}@{marketplace_name}"] = True`.
4. Calls `claude plugin marketplace add <marketplace_root>` to prime the CLI's
   resolution cache (writing settings.json alone is not sufficient).

`clean()` un-merges by `marketplace_name` (not registry YAML key).

> **Global vs isolated (post-#366).** `_render_native_plugins()` in `claude.py`
> now returns early unless `manifest.isolated` — `ap` no longer writes the
> global `~/.claude/settings.json`, so the renderer pass above only fires for
> **isolated** profiles. The **global** native-claude path is the
> chezmoi-authoritative pipeline instead: `chezmoi/dot_claude/modify_settings.json`
> overlays `enabledPlugins` / `extraKnownMarketplaces` from
> `agents/plugins/registry.yaml` (steps 2–3, keyed by each marketplace.json
> `.name`), and `chezmoi/.chezmoiscripts/run_onchange_after_sync-claude-plugins.sh.tmpl`
> plus `chezmoi/lib/claude-plugin-reconcile.sh` do the CLI prime (step 4:
> `claude plugin marketplace add`, `claude plugin install`) and a
> manifest-owned-only prune. See [[operations/claude-dotfiles-ownership]] §
> Settings merge policy.

**Codex** — `_render_native_plugins()` in `codex.py` consumes descriptors with
`codex_native: True`, hooked into `render()` right after `_write_mcps`:

1. `codex plugin marketplace add <marketplace_root>` — the codex CLI accepts a
   local path (the git cache dir or local checkout) as a marketplace source.
2. `codex plugin add <name>@<marketplace_name>` — installs from that marketplace.

Both calls go through `_codex_cli()`, which runs `subprocess.run(check=False)`:
idempotent on re-sync (a repeated add/remove does not hard-fail), a missing
`codex` binary is a silent no-op (nothing was decomposed, so nothing is left
inconsistent), and a nonzero exit warns loud rather than swallowing. `clean()`
un-registers via `codex plugin remove <name>@<marketplace_name>` +
`codex plugin marketplace remove <marketplace_name>`.

Unlike claude, codex stores no native-plugin state in a renderer-owned settings
file — the codex CLI owns `~/.codex/config.toml`'s plugin tables. Codex clone-
cache pruning is not handled in `clean()` (tracked as a possible follow-up).

---

## Relationship to `sync.sh` (narrowed, not retired)

`claude/plugins/sync.sh` is **narrowed, not removed**. `claude/.sync` still
invokes it (`bash "$SOURCE_DIR/plugins/sync.sh" --force`) on every claude sync to
register the Claude-only official-marketplace plugins (playwright,
claude-md-management, etc.) listed in `claude/plugins/registry.yaml` — plugins
with no cross-harness payload. Do not delete that invocation: nothing else
registers those marketplaces.

What changed: any plugin that should *also* reach non-Claude harnesses now lives
in the cross-harness registry (`agents/plugins/registry.yaml`). The chezmoi settings
overlay registers its marketplace + `enabledPlugins`, and the reconciler primes the
CLI. milknado moved out of `claude/plugins/registry.yaml`
into the cross-harness registry for exactly this reason. The two registries are
**disjoint** — no plugin appears in both, so nothing is registered twice. The
`plugin-sync` alias runs `claude/.sync`; `plugin-edit` opens
`agents/plugins/registry.yaml`.[^plugin-aliases]

[^plugin-aliases]: `zsh/claude.zsh:248-250`.

---

### Removal ownership handoff

The Claude-only sync does not parse `agents/plugins/registry.yaml`. After it
computes its install/removal diff, it excludes removal candidates whose
marketplace suffix appears in `~/.claude/.chezmoi-plugin-manifest`; that manifest
is the cross-harness reconciler's canonical marketplace-ownership boundary.[^sync-removal-ownership]
Matching the full marketplace suffix, rather than only the plugin name, keeps
`widget@acme` distinct from an unrelated `widget@other`.[^canonical-plugin-id]

A missing or unreadable ownership manifest fails closed: Claude-only plugin
installs continue, but the destructive removal set is cleared with a warning.
The reconciler writes the manifest to a same-directory temporary file and
atomically renames it, so an interrupted rewrite exposes either the old complete
ownership set or the new one, never a truncated intermediate.[^ownership-atomic]
The run-onchange template projects `missing`, `present-empty`, or
`present-nonempty` plus the owned names, so deletion or content drift schedules
the reconciler to rebuild the manifest.[^ownership-self-heal]

[^sync-removal-ownership]: claude/plugins/sync.sh:31-33,130-160; chezmoi/lib/claude-plugin-reconcile.sh:15-24
[^canonical-plugin-id]: chezmoi/lib/claude-plugin-reconcile.sh:61-79,134-150; tests/plugin-sync.bats:109-125
[^ownership-atomic]: chezmoi/lib/claude-plugin-reconcile.sh:178-203; tests/claude-plugin-reconcile.bats:298-316
[^ownership-self-heal]: chezmoi/.chezmoiscripts/run_onchange_after_sync-claude-plugins.sh.tmpl:18-26; tests/plugin-sync.bats:127-141; tests/chezmoi-wiring.bats:456-463

## Membership and the per-request MCP token tax

Every MCP in a harness's config is loaded at startup and its schema is
fetched per request. Blanket-wide membership (all harnesses for every plugin)
would tax every request with the plugin's tool schemas even when the user
is not using the plugin. Explicit `harnesses:` lists in the registry keep
this deliberate. See [[architecture/mcp-secret-handling]] for how schema
loading interacts with secret passthrough.

---

## Gotchas

- **Source must resolve to marketplace root, not payload** — the `path:` value
  (or the git-cloned cache dir + `subdir:` if set) must point at the directory
  containing `.claude-plugin/marketplace.json`. Pointing at the payload
  subdirectory (which has `.mcp.json` but no `marketplace.json`) raises
  `ParseError` at ingest.
- **`_source_dir` mis-stamping** — must be the payload root (where `.mcp.json`
  and `skills/` live). The unit test explicitly proves the failure mode. If you
  see a renderer failing to find a skill file, check `_source_dir` on the item first.
- **Canonical marketplace name from marketplace.json** — the `name` field in
  `marketplace.json` is authoritative for `extraKnownMarketplaces` key and
  `<plugin>@<marketplace_name>` enabledPlugins entry. The registry YAML key
  can differ.
- **Dev-path `.mcp.json`** — plugin payloads under development often use
  `--from /path/to/dev/repo` in their `.mcp.json`. This must be replaced
  with the portable `uvx <package>` form before the plugin can be used on
  other machines. The milknado migration (`fix/mcp-portable-uvx`) is the
  reference example.
- **Primitive-name collisions** — `expand_registries` raises `ParseError` if a
  plugin skill, agent, hook, or MCP name collides with an existing registry item
  or another plugin's item. Silent overwrite of shared trees/config is Rule 9.
- **Commands are not decomposed** — a payload `commands/` directory is ignored.
  Native installs may expose commands inside Claude/Codex, but the decomposed
  path emits no command items and there is no commands registry.
- **`clean`/uninstall ref-counting** — decomposed items land in shared/merged
  files (for example `.copilot/mcp-config.json`) and shared skill trees. `clean()`
  must attribute items to the plugin so uninstalling one plugin doesn't strip
  another's contributions. The renderers handle this via their existing
  surgical-removal logic.
- **marketplace-add CLI prime** — for `claude_native` entries, writing
  `extraKnownMarketplaces` alone is not enough. The `claude plugin marketplace
  add <marketplace_root>` CLI call primes the resolution cache (handled by
  `_render_native_plugins`). Without it, a freshly-added local plugin fails
  to install on first sync.
- **codex native install is CLI-only** — `codex_native` entries write no
  renderer-owned config; install is entirely via `codex plugin marketplace add`
  - `codex plugin add` (the codex CLI owns `~/.codex/config.toml`'s plugin
  tables). On a machine without the `codex` binary the pass is a silent no-op,
  so a render never hard-fails merely because codex is absent.
- **marketplace-add IS fatal on failure (codex)** — unlike `plugin add` (which
  warns on nonzero, tolerating "already installed" on re-sync), the codex
  `marketplace add` step (`_codex_cli_strict`) raises `RuntimeError` on a
  nonzero exit. Rationale: DEDUP has already stripped `codex` from the decomposed
  MCP, so a failed marketplace add would leave the plugin in NEITHER the native
  install NOR the decomposed render — it silently vanishes from codex. Failing
  loud turns that silent strip into a visible render failure. Idempotency is
  preserved by probing `codex plugin marketplace list` first and skipping the
  add when the marketplace is already registered.
- **two independent native flags** — `_from_native_plugin` (claude) and
  `_from_codex_native_plugin` (codex) must not be conflated. A codex-only-native
  plugin must NOT stamp the claude flag, or claude (which decomposes it) would
  lose its skills and agents.

---

## Worked example: milknado

**Marketplace root** (git-cloned cache): `~/.cache/ap/plugins/milknado/`
(cloned from `https://github.com/paulnsorensen/milknado`, branch `main`)

**Payload root** (from `marketplace.json` `source: ./plugins/milknado`):
`~/.cache/ap/plugins/milknado/plugins/milknado`

**Layout:**

```
~/.cache/ap/plugins/milknado/          ← marketplace root (git clone cache)
  .claude-plugin/marketplace.json      ← {plugins: [{name: milknado, source: ./plugins/milknado}]}
  plugins/milknado/                    ← payload root (the _source_dir stamp)
    .mcp.json                          ← {command: uvx, args: [milknado-mcp]}
    skills/
      harvest/SKILL.md
      load-roadmap/SKILL.md
      milknado-config/
        SKILL.md
        references/flavor-presets.md   ← subfile; NOT a skill itself
```

**Registry entry:**

```yaml
milknado:
  git: https://github.com/paulnsorensen/milknado
  branch: main
  harnesses: [claude, codex]
  claude_native: true
  # codex_native: DISABLED on main. milknado's upstream
  # .agents/plugins/marketplace.json (the manifest codex's `plugin marketplace
  # add` parses) has only interface.displayName, no top-level `name`, so
  # `codex plugin marketplace add` exits 1. With the flag set, DEDUP would strip
  # codex from the decomposed MCP AND the native add would fail -> milknado
  # absent from codex entirely. Re-enable once upstream adds `"name": "milknado"`
  # to that manifest. The renderer machinery is landed + tested regardless.
  description: Mikado execution engine — goal decomposition, batch planning, detached ralph-loop runs
```

**What `_expand_plugins` emits:**

- 1 MCP item: `{name: milknado, command: uvx, args: [milknado-mcp], harnesses: [...], _source_dir: <payload>}`
- 3 skill items: `harvest`, `load-roadmap`, `milknado-config` each with `_source_dir: <payload>`, `path: skills/<name>`, and effective non-native harnesses
- no agent or hook items today because the milknado payload currently has no `agents/*.md` or `.claude-plugin/plugin.json` hooks to decompose
- 1 native_plugins descriptor carrying `claude_native: true` + `codex_native: false`
  (the claude renderer registers the marketplace; the codex renderer ignores the
  descriptor since its flag is off). With only `claude_native`, DEDUP strips
  `claude` from MCP/skill/agent/hook harnesses; `codex` stays, so decomposed
  primitives still reach Codex where supported. When
  `codex_native` is re-enabled upstream, DEDUP would
  additionally strip `codex` and the codex renderer would install via the codex
  CLI instead.

**PyPI dependency:** `uvx milknado-mcp` requires milknado to be published to
PyPI. Until then, the rendered config references the portable form but the MCP
will not launch. Publishing is a separate milknado release step.

---

## Cross-links

- [[architecture/agents-dir]] — `agents/plugins/` as the 5th registry
- [[architecture/agent-profile]] — decomposer in the ingest layer
- [[architecture/mcp-secret-handling]] — MCP membership token cost
- [[operations/dev-environment]] — Claude marketplace section (sync.sh narrowed)
