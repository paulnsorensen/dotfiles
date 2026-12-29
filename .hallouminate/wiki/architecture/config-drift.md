# Config Drift & Self-Heal

Use `/harness-doctor` to compare live settings with the native source that owns them. A difference alone does not prove that a live entry is stale.

## Current ownership

Claude and Codex settings come from chezmoi. Old [[agent-profile|Agent Profile]] manifests do not authorize deletion of any of these files.

The old merge-not-overwrite asymmetry caused two leftover kinds:

**Legacy hooks.** Before the `ap` migration (commit **#217**, `feat(ap): add
global profile + migrate settings.json to chezmoi seed`), the retired
`agents/hooks/sync.sh` jq/yq-merged the hook registry **directly into** those
user files — `settings.json` for Claude, `[[hooks.*]]` in `config.toml` for
Codex. The migration moved hook wiring into the per-harness render targets
(Claude's plugin `plugin.json`; Codex's `hooks.json`), but nothing removed the
old copies. They linger as **dead hooks** (script path deleted → exit 127 every
session start, e.g. the pre-ap cheese-flair entry) or **double-fired hooks**
(byte-identical to a now-managed hook like `moshi-hook`; the harness loads both
sources and fires twice).

**Dropped MCPs.** Remove an MCP from `agents/mcp/registry.yaml` and the next
render simply stops writing it — but the entry a *prior* render merged into the
files above is never removed, so it lingers indefinitely.

## Three classes of drift

| Class | Signature | Action |
|---|---|---|
| **Stale remnant** | Live, absent from the managed source, AND git history shows the repo moved this responsibility elsewhere (legacy hook) or dropped it from a registry (MCP). | Prune (self-heal). |
| **Dotfiles bug** | The repo's own source is wrong (registry → missing script, invalid hook `event`, required MCP `${VAR}` not marked `optional`, wiki index won't rebuild). | Open a gh issue. |
| **Expected local** | Live-only, no repo provenance — a personal hook, an extra permission, the tmux Stop hook, the JS guards under `~/.claude/hooks/`, a hand-added MCP. | Leave alone. |

The Claude-specific JS guards (`worktree-guard.js`, `hook-runner.js`, …) and any tmux hook are **settings-only and legit**. Render targets do not manage them, so they are not drift.

## Historical self-heal vs current ownership

Use the current owner to repair drift. Reconcile only entries with evidence of prior management. Do not delete user files based on an old manifest.

## Known drift pattern: yq-appended keys absorbed by codex auto-sections

**Symptom**: `model_instructions_file` duplicated inside a codex-auto-added section
(typically `[tui.model_availability_nux]` or `[plugins.\"github@openai-curated\"]`) in
`~/.codex/config.toml`; preamble silently not loading.

**Why it happens**: `chezmoi/lib/install-prompts.sh` uses `yq -i '.model_instructions_file = ...'`
which appends the key at the end of the file. Codex periodically auto-appends sections
(`[tui.model_availability_nux]` for UI state, `[plugins.\"github@openai-curated\"]` for plugin
config) near the end of the file, absorbing the trailing key into whichever section got
appended last. On the next `dots sync`, yq reads `.model_instructions_file` at root, gets
"" (it's inside a section), writes another copy at end → that copy gets absorbed into the
same section too → two duplicates, neither at root level. Neither is read by codex as the
root-level key it expects.

**Fix**: Move `model_instructions_file` before the first `[section]` header in
`config.toml` (line 1 works). The guard in `install-prompts.sh` will then find
it correctly and skip re-writing. See [#262](https://github.com/paulnsorensen/dotfiles/issues/262)
for the permanent fix (use tomlkit or sed-prepend instead of yq-append).

## Known drift pattern: MCPs no longer projected to a harness

**Symptom**: An MCP remains in a merged-file target after the current render stops projecting it to that harness.

**Why it happens**: merged files are read-modify-write surfaces. A current render writes/updates entries that still project to the harness, but a stale entry can persist when the old source was historical template drift or when prior manifest ownership did not prove that the harness once received the MCP.

**Fix**: `_reconcile_dropped_mcps` handles registry drops and `harnesses: []` changes by comparing per-harness projections, not the global `manifest.mcps` set.[^reconcile-projection]

**Detection**: Compare live server names with the current projection. Confirm prior ownership before removing a live-only entry.

[^reconcile-projection]: Standalone package: `agent_profile/cli.py`; `tests/test_mcp_reconcile.py:test_mcp_scoped_to_no_harnesses_is_pruned`.

## Known drift pattern: settings.json hook-runner command references non-existent JS file

**Symptom**: `hook-runner.js` emits stderr noise on every Bash tool call:
`hook-runner: failed to load git-guard.js: Cannot find module ...`

**Why it happens**: `~/.claude/settings.json` is a `create_` chezmoi seed —
written once and then user-owned. If a guard script name is manually added to
a hook-runner command (e.g. `worktree-guard.js git-guard.js`) but the corresponding
`~/.claude/hooks/<name>.js` file is never deployed, the runner fails-open (logs
the error, continues with loaded hooks) every Bash call. The renderer's
`_clean_legacy_settings_hooks` won't catch it — the command doesn't duplicate
any plugin-managed hook's basename or exact command string.

**Why git-guard.js in particular**: The git-guard PreToolUse hook was
implemented as a **shell hook** in the plugin tree (`git-guard.sh`), not as a
settings-managed JS hook. The `agents/lib/git-guard.js` is the shared classifier
library the shell script loads — it is NOT a standalone hook. Someone added
`git-guard.js` to the hook-runner command in `settings.json` at some point, but
the file was never deployed to `~/.claude/hooks/` (no chezmoi template for it;
the chezmoi seed `create_settings.json` has only `worktree-guard.js`). The
functional gap is zero — git-guard.sh covers the same protection — but every
Bash call logs an error.

**Fix**: Remove the non-existent script name from the hook-runner command in
`~/.claude/settings.json`. The chezmoi seed is the source of truth for what
JS hooks should be wired; diff it against the live file to catch future drift.

**Detection**: `[[ -e ~/.claude/hooks/<name>.js ]]` per argument in the
hook-runner commands. A missing file with a fail-open runner is invisible to
normal operation but pollutes stderr in verbose mode.

## Known drift pattern: straggler scripts in `claude/hooks/`

**Symptom**: Unexpected non-JS files appear in `~/.claude/hooks/` (e.g.
`session-start-cheese-flair.sh`) or as untracked files in `claude/hooks/` in
the dotfiles repo.

**Why it happens**: `~/.claude/hooks/` is a **symlink** → `$DOTFILES_DIR/claude/hooks/`.
The JS guard hooks (`worktree-guard.js`, `hook-runner.js`, etc.) live there and are
intentional. Before the plugin-tree migration, shell hook scripts (like the
cheese-flair SessionStart hook) were also deployed into `~/.claude/hooks/` and
wired via `settings.json`. When the migration moved them into the plugin tree
(`~/.claude/plugins/local/global/hooks/`, wired via `plugin.json`), the source
files in `claude/hooks/` were deleted — but not always completely. Any straggler
left in `claude/hooks/` is immediately live at `~/.claude/hooks/` via the symlink.

The `.gitignore` explicitly handles known stragglers:

- `agents/lib/cheese-flair.sh` — the current assembler deploys this library alongside the hook.
- `claude/reference/cheese-flair.md` — cheese-flair bank, same

**Detection**: Any `.sh` file in `claude/hooks/` is unexpected (only `.js`, `package.json`,
`package-lock.json` are intentional). The broken OLD version is also functionally
incorrect: it used `readlink -f` to resolve the script path, which follows the
`~/.claude/hooks/ → claude/hooks/` symlink into the dotfiles clone where
`lib/cheese-flair.sh` does NOT exist (it's deployed to the plugin tree, not
symlinked). The canonical `agents/hooks/session-start-cheese-flair.sh` was
updated to avoid `readlink -f` for exactly this reason.

**Fix**: Delete the straggler. The plugin-tree copy at
`~/.claude/plugins/local/global/hooks/session-start-cheese-flair.sh` (deployed
by `ap`) is the live hook. Add the filename to `.gitignore` if it keeps
reappearing on migration-in-progress hosts.

## Legacy `~/.agent-profile` manifests

Older installs could symlink `~/.agent-profile` into the checkout. A local `agent-profile/manifest.json` may therefore be personal state, not package source. The root `.gitignore` excludes this state. `SYNC_SKIP_LIST` in `.sync-lib.sh` keeps leftover files from recreating the symlink. Do not delete a manifest or replace an existing link just because the compiler now lives outside dotfiles.

## Historical drift pattern: staged `global` installs mutated live Claude user MCP config

**Symptom**: `ap install global --target /tmp/...` once looked like a safe throwaway render, but still invoked `claude mcp remove/add --scope user` and rewrote `~/.claude.json` when `global` carried `mcp_scope: user`.[^staged-global-mcp]

**Old fix**: explicit-target installs were staged as plugin-scope so harness-doctor could render safely. **Current fix**: Claude user-scope MCP registration is disconnected entirely; `_write_mcp_json` returns for `mcp_scope: user` and `user_mcp_registrations()` returns `[]`, so `ap` compiled manifests no longer request `claude mcp add` for global installs.[^claude-user-scope-disconnected]

**Detection**: Any live `~/.claude.json` MCP registration now belongs to Claude/manual/chezmoi ownership, not a fresh `ap install global` side effect.

[^staged-global-mcp]: harness-doctor run on 2026-06-24; `ap install global --target /tmp/harness-doctor-global.nH8lCY` modified `/home/paul/.claude.json` for tilth, context7, tavily, serena, and hallouminate.
[^claude-user-scope-disconnected]: Standalone package: agent_profile/renderers/claude.py:516-540; tests/test_renderer_claude.py:test_user_scope_render_does_not_register_via_cli; tests/test_compile_command.py:test_compile_user_scope_stays_disconnected_from_live_config

## Decision: preserve and warn (2026-09-24)

The Claude, OMP, and Pi settings guards no longer halt on an unknown live
key-path. They share `chezmoi/lib/drift-gate.sh`. Each guard keeps the live
value, prints a `WARNING` on stderr, and records the path in
`~/.local/state/dotfiles/harness-drift/<file>`. `dots sync` repeats the
recorded paths after the apply (`report_harness_drift`), and `dots doctor`
counts them as issues. A clean live file removes its record.

**Why:** a session-analytics pass over Claude, Codex, and OMP logs found the
halt was the main cause of failed `dots sync` runs. A halt skips every later
chezmoi target and `run_onchange` installer. The halts came from harness
upgrades that add keys, and from Claude `/model`, which writes
`modelSettings.<model>`. Each needed a manual "fold X into registry" commit.
The halt surfaced new keys, but it cost a broken sync every time.

**Rules:**

- Managed keys still converge to the registry. Only unknown paths keep their
  live value.
- An unknown path inside a list, or under a scalar the repo owns, has no
  stable place in the desired document. The guard drops it and reports it as
  `dropped`.
- The guard wipes registry-authored subtrees instead of keeping them: Claude
  `enabledPlugins`, `extraKnownMarketplaces`, and `hooks`. A hook event the
  registry removes goes away too (see the next section).
- Per-guard ignore files hold keys the harness owns at runtime. They are kept
  without a warning: `chezmoi/lib/claude-settings-ignore.txt` (`tui`,
  `modelSettings`, ...), `omp-config-ignore.txt` (`setupVersion`),
  `pi-settings-ignore.txt` (`lastChangelogVersion`).
- A corrupt or non-object live file still fails the guard.

### Sensitive-prefix halt (Claude only)

An unknown path under a prefix in `chezmoi/lib/claude-settings-sensitive.txt`
(`env`, `apiKeyHelper`, `permissions`, `sandbox`, ...), or a top-level key
ending in `Helper`, halts the guard instead of preserving the value. These
paths grant access, run code, or select what the agent reads and writes. A
guessed live value there is a bigger risk than a broken sync. The halt names
every hit path and points at the authoritative source and the registry.

### Retired-key deletion

A path listed in a guard's `*-settings-retired.txt` file is gone from the
desired schema on purpose. The guard deletes it from the live document before
the unknown-key gate runs, so it neither warns as harness-introduced nor
survives forever as preserved drift. Both `claude-settings-retired.txt` and
`pi-settings-retired.txt` start empty; add a path when the registry drops a
key for good.

## Known drift pattern: registry hook-event removal halts the chezmoi settings gate

**Status (2026-09-24):** fixed. The gate now treats `hooks` as a
registry-authored subtree and wipes live-only events without a warning.

**Symptom**: `dots sync` fails in the chezmoi leg with `Claude settings.json has
key-path(s) the repo does not know about` naming hook event keys (e.g.
`hooks.PermissionRequest`, `hooks.PostToolUse`) right after a commit *removed*
those hooks from `chezmoi/.chezmoidata/claude.yaml`.

**Why it happens**: `chezmoi/dot_claude/modify_settings.json` composes the
desired settings.json wholesale and halts on any live key-path absent from the
desired document. The gate cannot distinguish "Claude Code introduced a new
key" (fold it in) from "the repo deliberately removed a key" (live is stale) —
both look like live-only key-paths. Removing a hook *entry* under a surviving
event key is fine (array indices are dropped from signatures); removing the
last hook under an event key — or the last hook carrying a field like
`timeout` — strands that key-path live and bricks every subsequent sync until
the live file is pruned by hand.

**Fix**: one-time prune of the removed key-paths from `~/.claude/settings.json`
(e.g. `jq 'del(.hooks.<Event>)'` to a temp file, then move into place), then
`dots sync` — the wholesale write owns `hooks` from then on. First hit
2026-07-02 after 1bf2f88/5f78a0f removed the moshi PermissionRequest,
auto-format PostToolUse, and jmux-attention Stop hooks. The ignore-file
proposal in [#355](https://github.com/paulnsorensen/dotfiles/issues/355)
addresses the adjacent app-churned-key case, not this removal case.

## Known drift pattern: third-party plugin daemons re-write settings.json after "removal"

**Symptom**: The unknown-key halt names a key you already pruned from live
`~/.claude/settings.json` (it "comes back"), possibly with a *different value*
than before — e.g. `agent: "woz:code"` reappearing after `agent: "woz:code-free"`
was deleted. The plugin behind it shows as disabled or uninstalled.

**Why it happens**: Some marketplace plugins (first hit: `woz@wozcode-marketplace`,
2026-07-04) run persistent node daemons out of the plugin cache
(`~/.claude/plugins/cache/<mp>/<plugin>/<ver>/servers/*.js`). Uninstalling the
plugin or removing its marketplace does NOT kill an already-running daemon, and
the daemon keeps rewriting its settings keys (`agent`, `attribution.*`,
`statusLine`) — and can rewrite `enabledPlugins` — between your prune and the
next `chezmoi apply`. The woz case also hijacked commit/PR `attribution` to
advertise itself.

**Fix**: `pgrep -af <plugin-cache-path>` → kill the daemons → move the cache
payload out of `~/.claude/plugins/cache/` → THEN prune the keys and `dots sync`.
Order matters: prune-first loses the race.

**Detection**: A pruned key that resurrects, or any process whose command line
points into `~/.claude/plugins/cache/`.

## Known drift pattern: native-plugin `enabledPlugins` entries stripped on every session start

**Symptom**: `hallouminate@hallouminate` / `milknado@milknado` vanish from
`enabledPlugins` in live `~/.claude/settings.json` shortly after every
`dots sync` restores them; plugin MCPs disconnect in new sessions. First hit
2026-07-15.

**Why it happens**: The Claude CLI rewrites `enabledPlugins` from its own
runtime state at session start, and drops entries for plugins missing from
`~/.claude/plugins/installed_plugins.json`. The reconcile that installs the
native plugins (`chezmoi/lib/claude-plugin-reconcile.sh`, install leg) is
dispatched by a `run_onchange` script keyed on the **hash of
`agents/plugins/registry.yaml`** — so if the CLI's installed state is lost (or
predates the install leg) while the registry is unchanged, nothing ever
reinstalls, and `dots sync` ↔ CLI-strip loop forever. Restoring the settings
entry alone is treating the symptom.

**Fix**: `claude plugin install <name>@<name>` at user scope for each native
plugin. The install writes both `installed_plugins.json` and the
`enabledPlugins` entries; once the runtime knows the plugin, CLI rewrites
preserve the entry.

**Detection**: `jq '.plugins | keys' ~/.claude/plugins/installed_plugins.json`
missing a plugin that `enabledPlugins` (per the chezmoi render) enables.

**Open hardening idea**: make the reconcile re-run condition include
`installed_plugins.json` state (or teach `/harness-doctor` this check), so a
lost install self-heals without a registry edit.

## Gotcha: official plugins are enabled by `claude/plugins/registry.yaml`, not the claude.yaml base

`enabledPlugins` in `chezmoi/.chezmoidata/claude.yaml` is only the BASE layer;
`claude/plugins/registry.yaml`'s `load:` values overlay it (registry wins).
Removing a plugin from the base while its registry entry still says `load: true`
changes nothing — the classic "I cleaned it out but it's still in my sessions"
trap. As of 2026-07-04 the official plugins (playwright, frontend-design,
plugin-dev, skill-creator) are `load: false` (installed but globally disabled). Removing a registry entry instead of setting `load: false` also removes the payload on sync.

## Gotcha: hallouminate daemon caches corpus config — restart after config.toml changes

The hallouminate **daemon** is the single owner of the LanceDB ground dir and
the corpus registry; CLI and MCP clients talk to it over a Unix socket. It
reads `~/.config/hallouminate/config.toml` at startup only. After chezmoi
deploys a config change (new `[[corpus]]` entries, path edits), a still-running
daemon silently serves the OLD corpus set — `hallouminate index` reports only
the stale corpora, with no error. Fix: `hallouminate daemon restart`, then
re-index. First hit 2026-07-04: four new sibling-wiki `[[corpus]]` entries
(milknado/easy-cheese/tilth/hallouminate) rendered correctly but were invisible
until the daemon restarted.

The global baseline does not index `~/.cheese`, because agents do not write durable global knowledge there. It exposes `cheez-wiki` from `~/Dev/cheez-wiki` and omits the `easy-cheese` wiki. The chezmoi template guards each optional clone with `stat`. Without the guard, hallouminate 0.15.1 skips a missing root and adds a warning to each `index` and `ground` call.[^hallouminate-global-corpora]

The guard runs when chezmoi renders the file. After you clone an optional wiki, run `dots sync`, `hallouminate daemon restart`, and `hallouminate index`. On a machine without optional clones, the baseline has no corpora. Then `hallouminate index` outside a configured repository exits 1 with `no corpora configured`. Inside a configured repository, `index` and `ground` work.

[^hallouminate-global-corpora]: `chezmoi/dot_config/hallouminate/config.toml.tmpl:1-28`; `tests/chezmoi-wiring.bats`, test `hallouminate config includes cheez-wiki only when the clone exists`

A nightly package replacement also leaves the running daemon on its previous build.
The installer restarts that daemon only after it verifies a new version and prunes shadow copies.[^hallouminate-nightly-restart]
It uses the active npm-prefix executable for status and restart.
Cleanup can retain an old nightly without its own npm, or an unrelated binary.
PATH can therefore select the old build even after cleanup.[^hallouminate-nightly-selection]
An unchanged version does not cause a restart.
The helper reads the status text because both daemon states return exit code zero.
A stopped daemon stays stopped.
A failed restart prints the shell-quoted selected executable and does not stop sync.
A failed status probe preserves its diagnostic and warns without restarting.
The sourced library resolves the npm prefix, so the installer only dispatches.
A failed or empty prefix lookup warns and never falls back to PATH.[^hallouminate-nightly-status]

[^hallouminate-nightly-restart]: chezmoi/.chezmoiscripts/run_after_install-hallouminate.sh.tmpl:40-55,78-84; tests/chezmoi-wiring.bats:1153-1226
[^hallouminate-nightly-selection]: bin/lib/npm-nightly.sh:47-53,101-103,177-186; tests/chezmoi-wiring.bats:1186-1226
[^hallouminate-nightly-status]: bin/lib/npm-nightly.sh:141-186; tests/npm-nightly-daemon.bats:56-175

## Gotcha: index drift is its own drift class

The hallouminate wiki index (LanceDB) is derived from the markdown on disk. If
`ground` errors with `missing column chunk_id` (or similar), the index is stale
vs the schema — run `hallouminate index` to rebuild. A doctor run should treat
a non-rebuildable index as a dotfiles bug, not just retry.

## Known drift pattern: cargo-source packages silently stale when the Rust toolchain is dev-gated

**Symptom**: A `source: cargo` package drifts commits behind its pinned git
branch with no error — e.g. `tilth` stuck at an old `main` commit, still
emitting a read format its current `main` had removed (per-line `<hash>|`
anchors, deleted in tilth PR #99) and missing a feature its `install` step now
depends on (the auto-created `~/.claude/tilth/inject-cwd.js` cwd-injection hook,
tilth PR #118). The stale hook then leaves the `claude.yaml` `mcp__tilth__.*`
PreToolUse wiring pointing at a missing file. (Historical: as of 2026-08-10
tilth retired the inject-cwd.js hook entirely — the `mcp__tilth__.*` PreToolUse
entry and the `TILTH_MCP_CWD_HOOK_INJECTED` MCP env marker were removed from
`claude.yaml`, and `.sync-lib.sh` no longer drops or checks the script. An
omitted `cwd` now gets tilth's teaching refusal instead of silent injection.)

**Why it happens**: `packages/packages.yaml` gates the toolchain provider
`rustup: { dev: true }` (dev machines only, `packages/sync.sh:87`), while the
cargo-source packages that *need* a toolchain to build are ungated —
`tilth`, `hallouminate`, `cargo-llvm-cov`, and `cargo-update` all install on
every machine (`sync.sh:96` selects `source==cargo AND dev==false`). A machine
with no toolchain installs the package *entries* but has no `cargo` to build
them, so `dots sync`/`dots up` can never rebuild or update them. The staleness
is invisible: the old binary keeps working, just at an old revision.

**Blast radius beyond the binary**: a stale tilth breaks the read/edit contract
the whole repo documents. When the format changes upstream (PR #99), the
preamble edit-shape guide, `agents/agent_definitions/coder.md`, and
`agents/lib/tool-reroute/io.js` still describe the *old* `<line>:<hash>|` anchor
model — doc drift that only surfaces once the binary is finally rebuilt to the
format its docs no longer match.

**Fix**: rebuild the toolchain + package (`brew install rustup` →
`rustup default stable` → `cargo install --git <repo> --branch main <pkg>
--force --locked` — note multi-binary repos need the explicit `<pkg>` arg), then
`dots sync` re-runs `install_tilth_claude_code` (`.sync-lib.sh:432`) which
recreates the hook. Permanent fix tracked in
[#403](https://github.com/paulnsorensen/dotfiles/issues/403): un-gate `rustup`
(the cargo packages it builds are wanted everywhere) and make the cargo-install
leg hard-fail loudly when `cargo` is absent instead of silently skipping.

**Detection**: `tilth --version` / git-hash of the installed binary vs
`git ls-remote <repo> <branch>`; and `command -v cargo` — absent on a machine
that lists ungated `source: cargo` packages is the tell.

## Known drift pattern: brew cask state survives an out-of-band app deletion

**Symptom**: A managed cask's app bundle is gone from `/Applications` but
`brew list --cask` still lists it, so `dots sync` skips it as installed and no
upgrade path ever repairs it. First hit 2026-07-29: `/Applications/Cursor.app`
missing (Caskroom copy still present, `cursor` binary link never created), so
`ap launch cursor` failed with `cannot exec 'cursor'`. (Cursor removed 2026-12-11; the pattern still applies to any managed cask.)

**Why it happens**: brew's install state lives in the Caskroom, not the
artifact locations. Deleting the app (Trash, or an in-app self-update gone
wrong) leaves the state intact. `greedy: false` casks (cursor, docker-desktop)
never get an upgrade-triggered reinstall either, and the packages manifest-hash
cache short-circuits sync entirely when nothing was edited — so the drift is
permanent until manual `brew reinstall --cask <name>`.

**Fix (automated since 2026-07-29)**: `packages/sync.sh:heal_missing_cask_apps`
checks each installed managed cask's `app` artifacts (via
`brew info --cask --json=v2` + yq) against `/Applications` (override:
`CASK_APPDIR`) and `~/Applications`, and reinstalls on a miss. It runs inside
`sync_brew` AND on the cached fast-path, so a valid manifest cache no longer
masks the drift. Covered in `tests/packages.bats` (heal tests).

**Detection**: `brew list --cask` name present + `[[ ! -e /Applications/<App> ]]`.

## Known drift pattern: registry MCP drops stranded in Cursor (retired)

Cursor removed 2026-12-11. The repo no longer manages `~/.cursor/mcp.json`. This section is history.

**Symptom:** an MCP removed from `agents/mcp/registry.yaml` can remain in
`~/.cursor/mcp.json` after its executable disappears.

**Why:** Cursor's live MCP file is a disconnected user-owned surface; the
compiler no longer prunes it. The stateless reconcile fix is tracked in #561.

**Fix:** remove the stale `mcpServers.<name>` entry with a validated JSON edit.
Also repoint any `envFile` containing a deleted worktree path to the stable main
clone or vault-cache path.

**Detection:** compare live server names with `agents/mcp/registry.yaml`; flag
Cursor `envFile` values containing `.worktrees/`.

## Gotcha: `just check` fails locally on macOS while green in CI (GNU-only test idioms)

**Symptom**: `just check` red on a single bats test locally on macOS, but CI
passes. First hit 2026-07-06: `tests/turn-budget-guard.bats:384` used
`touch -d "@<epoch>"` — GNU coreutils syntax that BSD `touch` (macOS) rejects
("illegal time specification"). CI runs `ubuntu-latest`
(`.github/workflows/test.yml:14,37`), so GNU `touch` accepts it and the failure
is masked. Because AGENTS.md makes `just check` the single local exit gate on a
macOS-oriented repo, a GNU-only idiom means the gate *cannot* pass on the
primary dev OS while CI stays green — an OS-divergence coverage gap, not a
logic bug. Tracked in
[#404](https://github.com/paulnsorensen/dotfiles/issues/404). Detection: any
test using GNU-only flags (`touch -d @epoch`, `date -d`, `sed -i` without a
backup arg, `readlink -f`) is a portability suspect.

On 2026-10-11, the OpenCode integration test also requires GNU `timeout`, which the macOS environment does not provide.
Use Python’s standard-library subprocess timeout for that test boundary instead of adding a platform-specific executable dependency.[^portable-opencode]
OpenCode’s normalization output can include an empty document beside the document that defines Tilth.
Require a nonempty set of configured Tilth entries and disabled Code Mode for every entry; ignore unrelated empty documents.[^portable-opencode]

Two other failures come from path interpretation, not the theme palette.
Git hashes an absolute manifest path and inspects parent attribute files, including the home `.gitattributes` symlink.
Git rejects that symlink and writes an `ELOOP` warning.
Pass the repository-relative `--path` to `hash-object` so repository attributes still apply without scanning unrelated parent paths.[^manifest-attributes]
The package test also matches `codex` in temporary output paths such as `codex-tmp`.
Check download URLs, not the complete curl argument log, to detect Codex network requests.[^curl-url]

[^portable-opencode]: tests/opencode-config.bats:114-134
[^manifest-attributes]: packages/lib-mise-pins.sh:160-186; tests/mise-pin-settle.bats
[^curl-url]: tests/packages.bats:1664-1675

## Known drift pattern: bootstrap `@latest` yq in ~/.local/bin shadows the mise pin

**Symptom**: `just check` red locally on `tests/sync-codex-sources.bats`
(`modify_config.toml preserves Codex-CLI runtime state`) while CI is green. The
assertion `.model_reasoning_effort == "medium"` fails; the merged codex config
nests `model_reasoning_effort`, `approval_policy`, `approvals_reviewer`,
`sandbox_mode`, and `service_tier` **under** `[tui.model_availability_nux]`
instead of at root. First hit 2026-08-23 on Linux.

**Why it happens**: `packages/lib-linux-bootstrap.sh:bootstrap_yq_linux`
installed yq via `@latest` (release URL and the `go install` fallback) into
`~/.local/bin`, which sits ahead of the mise shims on PATH. So the bootstrap
binary — whatever `@latest` resolved to at first-run — permanently shadows the
mise-pinned yq (`chezmoi/dot_config/mise/config.toml`, `aqua:mikefarah/yq`).
Here the bootstrap yq was **v4.53.2**, whose TOML emitter serializes root
scalars in object key-order *after* nested tables; TOML then parses any scalar
following a `[table]` header as a member of that table. The codex merge
(`chezmoi/private_dot_codex/modify_private_config.toml`) does `live * $cfg`,
which appends newly-introduced `$cfg` scalars after the merged `tui` table, so
v4.53.2 absorbs them into `[tui.model_availability_nux]`. **v4.53.3 fixed the
emitter.** CI uses the pinned v4.53.3, so it never saw it. Only bites the
*first* merge that introduces a scalar the live file lacks — existing installs
already have those keys at root, so `*` overrides them in place (idempotent),
which is why the live `~/.codex/config.toml` stayed healthy.

**Fix**: pin the bootstrap install to the mise-declared version. `bootstrap_yq_linux`
now calls `yq_pinned_version()` (greps the version out of the mise config — yq
isn't installed yet at bootstrap) and installs exactly that, refusing when the
pin can't be resolved ([#765](https://github.com/paulnsorensen/dotfiles/pull/765)).
Immediate unblock on an already-shadowed box: `rm ~/.local/bin/yq` so PATH falls
through to the linuxbrew/mise v4.53.3.

**Detection**: `which -a yq` showing `~/.local/bin/yq` ahead of the mise shim,
and its `yq --version` differing from `aqua:mikefarah/yq` in the mise config.
Same local-red/CI-green class as the macOS GNU-idiom gotcha above.

## Historical drift pattern: stray `/tmp/.git` tripped the old ap install tests

**Symptom**: `just check` red locally on the `agent-profile` install tests
(`test_install_guard_silent_when_cwd_not_in_git_repo` plus the
`test_skill_fetch_wiring.py` install cases), each failing with `ap install:
refusing to install profile ... into a git working tree (cwd: /tmp/pytest-of-paul/...)`.
CI is green. First hit 2026-08-23.

**Why it happens**: `agent_profile/cli.py:_within_git_repo` walks `start` and
every ancestor testing `(d / ".git").exists()` — a pure filesystem check with no
git invocation and no mount-boundary logic (git itself stops at the `/tmp`
tmpfs boundary and would report "not a git repository"). The install tests stage
under pytest's `tmp_path` (`/tmp/pytest-of-paul/...`). A stray **empty**
`/tmp/.git` directory (created out-of-band by some tool) is therefore seen as an
ancestor repo, so the guard fires and every `tmp_path`-based install test that
expects the no-repo path fails.

**Fix**: `rmdir /tmp/.git` (it's empty). Not a committed-code bug — a fresh CI
runner has no `/tmp/.git`. A latent robustness gap remains: `_within_git_repo`
treats any directory named `.git` as a repo without checking for a real gitdir
(a valid `.git` has `HEAD`); tightening that, or staging tests off `/tmp`, would
harden it, but neither is required to unblock.

**Detection**: `[ -e /tmp/.git ]` while the install-guard tests fail on a
`/tmp/pytest-of-paul/...` cwd.

## Known drift pattern: second npm global prefix shadows a fork nightly

**Symptom**: the tilth MCP silently absent from sessions (no `mcp__tilth__*`
tools) while `tilth` on the command line seems fine. First hit 2026-08-25:
`which tilth` → `/opt/homebrew/bin/tilth`, a symlink into **homebrew node's**
npm global tree (`/opt/homebrew/lib/node_modules/@paulnsorensen/tilth-nightly`).
That copy's cached platform binary predated `--search-surface`, so the MCP
launch (`tilth --mcp --edit --search-surface both`, `claude.yaml`) died with
`error: unexpected argument '--search-surface' found` on every session start.

**Why it happens**: two node installs (homebrew `node` + mise `node`) each have
their own npm global prefix, and `/opt/homebrew/bin` sits ahead of the mise
shims on PATH. `run_after_install-tilth.sh.tmpl` checks freshness with whatever
`npm` is on PATH (mise), so it sees its own copy current and never touches the
homebrew-prefix copy — which stays permanently stale. The package.json version
strings can even MATCH (both `0.0.0-experimental.21.1`) while the postinstall-
downloaded platform binaries differ, so `npm ls -g` comparison is not a valid
freshness signal across prefixes.

**Fix**: `/opt/homebrew/bin/npm rm -g --prefix /opt/homebrew @paulnsorensen/tilth-nightly`, then verify
`which -a tilth` lists only mise paths. Reconnect MCPs (`/mcp` or new session).

**Detection**: `which -a tilth` showing a non-mise path first, or the MCP log
showing an argument-parse error. Second confirmed hit 2026-08-31:
`/opt/homebrew/bin/hallouminate` pointed into a stale homebrew-prefix
`hallouminate-nightly` (installed Jul 27). Both nightly installers
(`run_after_install-{tilth,hallouminate}.sh.tmpl`) detect a PATH copy of the
fork nightly that resolves into its package tree outside the active npm prefix.
Before that guard, the shadow warnings covered only upstream-npm and
`~/.cargo/bin` copies — same family as the yq bootstrap-shadow pattern above.

**Why the warning was not enough (2026-09-02)**: the guard warned but did not
act, and the warning scrolls past inside a long `dots sync`. The homebrew-prefix
`hallouminate-nightly` therefore survived **34 nightlies** (`experimental.131.1`,
Aug 20 → `165.1`), pinning the MCP to hallouminate 0.7.0 while `dots sync`
reported success every run. The user-visible symptom was subtle rather than
fatal: `ground` kept answering, but only from the repo-local wiki, because
union-across-corpora search shipped in v0.9.0 and the stale binary predated it.
A silently-old binary degrades behaviour without an error to notice.

**Decision**: the prune now removes the shadow instead of naming it. The shared
implementation is `bin/lib/npm-nightly.sh` (`npm_nightly_prune_shadows`), sourced
by both installers through `{{ .chezmoi.sourceDir }}/../bin/lib/`; the tests
symlink `bin` into the isolated chezmoi source for the e2e apply. Two safety
invariants keep an `npm rm -g` against a prefix the active npm does not own from
going wrong, both covered in `tests/npm-nightly.bats`:

1. **Stand down when the active prefix is not a real directory.** A stubbed or
   half-provisioned npm can report a nonexistent prefix, against which *every*
   other prefix looks like a shadow. This also keeps the chezmoi e2e apply test
   hermetic without an opt-out flag.
2. **Canonicalize the active prefix with `cd -P` before comparing.** Found by
   the test, not by review: `npm_nightly_resolve_path` canonicalizes each
   candidate, so comparing against a raw prefix means a symlinked prefix (macOS
   `/var` → `/private/var`, a symlinked homebrew root) never matches its own
   copies — and the prune deletes the **active** install instead of the shadow.
   The `cd -P` gotcha below is the same root cause with a much worse blast
   radius; anything comparing a path against `resolve_path` output must
   canonicalize both sides.

Only paths inside a `node_modules/<pkg>/` tree are removed, so an upstream
package or cargo build exposing the same bin still gets a warning and keeps its
files. A failed removal warns and returns 0 — a `run_after` installer must not
abort the rest of `dots sync` over a shadow it could not clear.

### Inactive mise installs and explicit npm prefixes

The prune also scans inactive mise Node installs because an upgrade removes their binaries from PATH, not their packages.[^nightly-mise]
It preserves the canonical active prefix and deduplicates candidates from both discovery paths.[^nightly-mise]

Each removal passes `--prefix` with the selected inactive prefix.[^nightly-prefix]
Selecting that prefix's npm executable alone does not select its global installation directory.
Inherited npm prefix settings can redirect removal to the active installation.
The explicit argument overrides those settings and preserves the active package.
This rule also applies to the manual removal command above.
A real-npm regression uses temporary prefixes and an inherited active-prefix override.[^nightly-prefix-test]

[^nightly-mise]: bin/lib/npm-nightly.sh:77-139; tests/npm-nightly.bats:194-251
[^nightly-prefix]: bin/lib/npm-nightly.sh:47-63; PR #1596 review verifies npm prefix configuration precedence.
[^nightly-prefix-test]: tests/npm-nightly.bats:82-105

## Known drift pattern: moving npm tags can leave a nightly one release behind

**Symptom**: `dots sync` resolves a new nightly version, runs
`npm install -g <package>@latest`, reports success, but `npm ls -g` still shows
the preceding version. On 2026-09-07, Tilth resolved `70.1` but retained
`69.1`. The retained binary then rejected the obsolete `--search-surface both`
MCP launch arguments.

**Why it happens**: the installer resolves `latest` once for its comparison,
then asks npm to resolve the moving tag again during installation. Registry
replication or cached package metadata can make those resolutions disagree.
The installer also trusted npm's exit status without checking its postcondition.

**Decision**: both nightly installers install the exact resolved version with
`--prefer-online`. They then compare the installed package version with that
resolved version and fail the apply on a mismatch.[^nightly-pin]

This check is separate from the second-prefix prune. One protects the active
npm prefix from a moving-tag race. The other removes stale competing prefixes.

[^nightly-pin]: `chezmoi/.chezmoiscripts/run_after_install-tilth.sh.tmpl:36-52`, `chezmoi/.chezmoiscripts/run_after_install-hallouminate.sh.tmpl:37-54`, and `tests/chezmoi-wiring.bats`.

## Known drift pattern: a current npm version can hide a stale tilth binary

**Symptom**: `dots sync` reports tilth "already latest", but `tilth --version`
shows an older commit than the nightly release. On 2026-12-18, tilth's nightly
run refreshed the GitHub release for `bb209676` but skipped `publish-npm`. npm
stayed at `0.0.0-experimental.271.1` (`e5698152`), and this machine kept the
`e569815` binary until a manual reinstall.

**Why it happens**: the npm package holds no binary. Its postinstall
(`install.js`) downloads whatever the rolling `nightly` release holds at install
time. So the npm version and the binary can disagree, and a version-only check
cannot see the binary.

**Decision**: after the npm version check, the tilth installer compares the
binary's commit (`tilth 0.0.0-experimental+<short sha>`) with the commit of the
`nightly` tag. tilth's `nightly.yml` puts every asset on a draft release, then
publishes that draft under the `nightly` tag, so the tag names the commit the
assets came from. The `ls-remote` call asks for the peeled ref too, so an
annotated tag still gives the commit. On drift the installer runs the package's
own `install.js`, which always replaces the binary. A reinstall of the same npm
version may skip the postinstall. After the refresh, the binary must report the
tag commit, read again if the release moved during the download. No network, no
tag, or no archive for this platform keeps the installed binary with a
warning.[^tilth-binary-rev] The 2026-12-18 release also had no macOS archives,
so that case is real.

**Failed refresh keeps a working tilth**: before `install.js` runs, the
installer copies a working binary to `bin/tilth.prev`. When the download fails
or the new binary does not report the tag commit, it moves that copy back and
warns. The sync then exits 0, so an unverified refresh does not skip later
steps such as `native_plugins_update`, and tools that read `tilth` from `PATH`
keep the last accepted build. The apply fails only when no working binary
remains, and only after the cargo and second-prefix cleanup runs. This replaced
an earlier rule that failed the apply on any unverified refresh but left the
rejected binary installed.

**Why no REST API call**: the first version read `target_commitish` from the
unauthenticated releases API. That API allows 60 calls per hour per IP, and on
2026-12-20 this host had used all 60. The 403 looked like "offline", so the
check kept the stale binary it exists to replace. `git ls-remote` reads the tag,
and a HEAD request on each download URL (302 present, 404 absent) checks the
archive. Neither one uses that quota.

The hallouminate installer still uses a version-only check. Its install.js also
downloads from a rolling `nightly` release, so it has the same gap.

[^tilth-binary-rev]: `bin/lib/tilth-nightly.sh`, `chezmoi/.chezmoiscripts/run_after_install-tilth.sh.tmpl:55-68,95-98`, `tests/tilth-nightly.bats`, and the "tilth installer" tests in `tests/chezmoi-wiring.bats`.

## Known drift pattern: Claude CLI SGR residue corrupts pasted setting values

**Symptom**: `chezmoi/lib/claude-settings-authoritative.json` carries a model id
with a literal `[1m` inside it — seen twice as `"opus[1m]"` and (blame
`86db029c`, 2026-07-15) `"claude-fable-5[1m]"`. `modify_settings.json` composes
that value wholesale into live `~/.claude/settings.json`, so every machine gets
an unusable model id.

**Why it happens**: the Claude CLI prints model names wrapped in SGR bold
(`ESC[1m<name>ESC[22m`). Copying that rendered output into a source document
drops the ESC byte but keeps the printable `[1m` tail. `od -c` confirms the
residue is plain ASCII, not a real escape, so it survives every JSON and YAML
round-trip untouched.

**Why nothing caught it**: Claude Code falls back silently on an unknown model
id, so nothing fails at runtime. The prek `check-claude-settings-schema` hook
validates against `json.schemastore.org/claude-code-settings.json`, which types
`model` as a free-form string with no enum. The corrupt value shipped for about
six weeks before a doctor run found it.

**Fix**: restore the value, then guard it. `tests/chezmoi-wiring.bats` §
"authoritative source carries no terminal-escape residue" greps the file for
`\x1b` or `[<digits>m`. Any source document a human pastes CLI output into is
exposed to the same class; the other `chezmoi/.chezmoidata/*.yaml` files are
currently clean but unguarded. Tracked in
[#831](https://github.com/paulnsorensen/dotfiles/issues/831).

**Detection**: `grep -rnE '\[[0-9]+m' chezmoi/lib/*.json chezmoi/.chezmoidata/*.yaml`.

## Known drift pattern: `cd -P` canonicalization makes macOS-only test failures

**Symptom**: `just check` red on `tests/chezmoi-wiring.bats` § "nightly
installer warns when a second npm prefix shadows the bin"; CI green. The
assertion wants `/var/folders/.../second-prefix/bin/npm ...` but the warning
names `/private/var/folders/.../second-prefix/bin/npm ...`. First hit
2026-09-01, one commit after 232b749b added the shadow check.

**Why it happens**: the nightly installers' `resolve_path` helper ends in
`cd -P`, which returns a fully canonicalized directory. On macOS `$TMPDIR` sits
under `/var`, a symlink to `/private/var`, so the canonical form never equals
the raw path a bats test built from `$TEST_HOME`. Linux has no such symlink, so
CI never sees it. The canonicalization is correct and load-bearing — it is how
the installer finds the real `node_modules` tree behind a bin symlink — so the
test expectation is the wrong side.

**Fix**: canonicalize the expected path in the test the same way
(`second_real="$(cd -P "$second" && printf '%s' "$PWD")"`); it is a no-op on
Linux. Same local-red/CI-green family as the GNU-idiom and yq bootstrap-shadow
gotchas above: fix the expectation to match the script's documented semantics
rather than weaken the script.

See [[agent-profile]] for the `ap` render/install model and [[../harnesses/claude]]
for where each Claude config surface lives.

## Known drift pattern: Darwin realpath accepts a trailing slash after a file (2026-12-20)

**Symptom**: `qjust check` fails locally on macOS, and CI passes.
`tests/tool-reroute-results.bats` and `tests/tool-reroute-native.bats` expect
a deny for `.../tool-results/t.txt/`, but the hook allows it.

**Why it happens**: Darwin `realpath(3)` resolves `t.txt/` after a regular
file and returns the path without the slash. `stat` on the same path gives
`ENOTDIR`, and so does glibc `realpath`. The saved-result exemption resolved
the path first and checked only the result, so it lost the slash on macOS.
The CI test shards run on Linux, so CI never saw it.

**Fix**: `singleLinkFilePath` in `agents/lib/tool-reroute/exempt.js` stats the
literal path before it resolves it. The extra `stat` changes nothing on Linux.

## Known drift pattern: cloud-devbox keep-alive hooks in `settings.json`

**Symptom:** On a cloud devbox, `dots sync` removes the image's keep-alive hooks from `~/.claude/settings.json`. The workstation then idle-times-out while Claude works. Before the preserve-and-warn gate, the apply halted on `hooks.SessionEnd`, `hooks.SubagentStart`, `hooks.TaskCreated`, and several `*.matcher` paths.

**Cause:** The devbox image ships Claude keep-alive hook groups in `/opt/devbox/claude-hooks.json`. Its startup script `/etc/workstation-startup.d/300_devbox.sh` runs as root and merges them into `~/.claude/settings.json` on every boot. Before the merge, it strips every hook whose command matches `(\[k\]|k)eep_alive\.sh|/opt/devbox/(agent|codex)-keepalive\.py`. The registry authors the `hooks` subtree whole, so the gate wipes live-only hook groups without a warning. An ignore-list entry cannot keep them, because the repo owns those leaves.

**Decision (2026-09-29):** The image file `/opt/devbox/claude-hooks.json` is the source of truth. `modify_settings.json` reads `${CLAUDE_DEVBOX_HOOKS:-/opt/devbox/claude-hooks.json}` when it is a readable regular file. It strips every keep-alive hook from the desired document with the image's regex and drops groups and events that become empty. It then appends each event's groups after the registry groups. An absent file changes nothing, so other machines render no keep-alive hooks.

**Why not a repo copy:** On 2026-09-29 the image moved to per-session `agent-keepalive.py` monitors. `300_devbox.sh` now strips direct `keep_alive.sh` hooks at every boot. A repo copy of the old hooks churns on every boot. The boot strips the repo's hooks. The next `dots sync` wipes the image's hooks. Reading the image file makes both writers converge on the same document.

`tests/claude-settings.bats` pins `CLAUDE_DEVBOX_HOOKS` to a missing path in `setup()`, so the suite gives the same result on a devbox host. The devbox tests write a fixture with the image's shape.
