# Dev Environment

The local developer-experience tooling that isn't agent config: git diff/merge tooling, pre-commit hooks, and Claude marketplace plugins.

## Cargo and sccache

Cargo disables incremental Rust builds by default because sccache cannot cache them.
`cargo/.sync` adds `build.jobs = 6` only on Linux to bound memory when several agents compile at once.
macOS keeps its own job default. These settings belong in Cargo, not interactive zsh, so direct and noninteractive launches use the same policy.[^cargo-cache]
On Linux, `~/.cargo/config.toml` is a rendered copy, not a symlink. Edit `cargo/config.toml` and run `dots sync`. The next sync replaces local edits to the copy. The sync fails when the source has no exact `[build]` line.[^cargo-cache]

Keep target directories private. Use `CARGO_BUILD_JOBS`, `--jobs` or `CARGO_INCREMENTAL` for deliberate overrides.
A sandbox can still deny socket creation on cold sccache startup. A successful config render does not prove a cache hit.[^cargo-cache]

[^cargo-cache]: `cargo/config.toml:4-7`; `cargo/lib.sh:27-42`; `tests/cargo-config.bats:28-75`.

## Git tooling

- **Default email** is templated via chezmoi (`{{ .email }}`); override per-repo with `git config user.email` (the `cpersonal` alias is a shortcut).
- **difftastic** — AST-aware structural diff (Tree-sitter, 700+ languages). The `gds` alias is `GIT_EXTERNAL_DIFF=difft git diff` (inline structural output, *not* `difftool`). For side-by-side, use `git difftool -t difftastic` (the registered `[difftool "difftastic"]` entry).
- **Pager:** git uses its default `less` pager. The repository removed git-delta on 2026-11-30. Agents read git output through a pipe, so git never started the pager for them. The Delta desktop app also installs an unrelated `delta` command at `~/.local/bin/delta`. A `command -v delta` guard can then select the wrong binary.
- **mergiraf** — AST-aware merge driver, registered globally via `gitattributes` for all supported languages. Auto-resolves structural conflicts (import reorders, independent additions) and falls back to standard merge otherwise. Works transparently with merge/rebase/cherry-pick.
- **Conflict-resolution chain:** mergiraf (auto-resolve structural) → rerere (replay remembered manual resolutions) → kdiff3 (manual). The `/melt` skill drives this cascade.
- `grb` rebases from `main` (not `master`).

## Pre-commit hooks (prek)

Managed by [prek](https://prek.j178.dev/) via `prek.toml`. Hooks run on commit: trailing-whitespace, secret detection, shellcheck, large-file checks, and a **claude-config-sync check**.

In a linked worktree, prek 0.6.1 normally installs a worktree-only hook. Git versions before 2.54 do not support it. When prek reports that specific error, `install_prek_hooks` retries once with `prek install --scope repo`. This uses the same shared hook as the main checkout. All other installation errors still stop sync.[^prek-scope]

[^prek-scope]: [prek 0.6.1 release notes](https://prek.j178.dev/0.6.1/changelog/), `.sync-lib.sh` and `tests/sync-orchestrator.bats`, verified 2026-12-11.

**Always `dots sync` before committing** — the sync check blocks the commit if `~/.claude/` (settings, agents, commands, hooks, skills) is out of sync with the repo. `git commit --no-verify` overrides, but only for rare temporary cases; fix the underlying issue (e.g. a detected secret) instead. Run `prek install` after cloning to set up the hooks.

### CI ruff pin and local ruff drift (2026-10-09)

The CI lint job pins ruff in `.github/workflows/test.yml` (`version:` on `astral-sh/ruff-action`, tracked by a Renovate custom manager). Without a pin, the action installs the latest ruff, and a ruff release turned lint red with no code change (PR #1224, ruff 0.17.0). `packages/packages.yaml` pins the local ruff separately, so the two versions can differ. Ruff 0.16 and 0.17 sort `tomllib` differently, so `soak_check.py` imports it inside `_pin_values`. Ruff 0.17 PLR0402 rejects `import unittest.mock as mock`; use `import unittest.mock` or from-imports.

*Source: PR #1224 lint failure and cure · Updated: 2026-10-09*

### Health-check test isolation

The `dots doctor` drift-count test compares two real health checks.
Host broker processes can change between checks, even when the test isolates `HOME`.
A test-local `ps` stub fixes the broker inventory and preserves the exact two-issue drift assertion.
A controlled process fixture reproduces this failure mode.
The original failing host process is not captured.

*Source: tests/dots.bats:236-263; bin/dots:340-372; controlled fixture and parallel Bats verification · Updated: 2026-10-10*

## Claude marketplace plugins

Third-party plugins are managed declaratively via `claude/plugins/registry.yaml`. See [[architecture/agents-dir]] for shared content.

- Marketplaces must be added first: `claude plugin marketplace add <owner/repo>`.
- Workflow: `plugin-edit` → `plugin-sync` (apply) → restart Claude Code.
- An LSP server is just a plugin entry with `load: true` (servers start lazily).
- Unlike MCP, the plugins directory is **not** symlinked to `~/.claude` — Claude Code uses that location for plugin cache storage.
- If a plugin provides MCP tools, add `mcp__plugin_<name>__*` to `permissions.allow`.
- **A local/unpublished plugin's bundled MCP must run from its source, not PyPI.** When a `path:` entry points at an out-of-repo clone (e.g. `milknado@milknado` → `~/Dev/milknado`), the plugin's own `.mcp.json` cannot use a bare `uvx <pkg>` — that resolves against PyPI and fails to connect for an unpublished package (`× <pkg> was not found in the package registry`). Point it at the clone: `uvx --from <abs-path> <script>` (or `uv run --project <abs-path> <script>`). Verify with `claude mcp list` (look for `✗ Failed to connect`). Tradeoff: the absolute path is machine-specific, so the marketplace isn't portable until the package is published — then revert to bare `uvx <pkg>`.
- **A local marketplace must be registered with the CLI, not just jq-written into settings.** `claude/plugins/sync.sh`'s `sync_local_marketplaces` keeps `extraKnownMarketplaces` in the **live `~/.claude/settings.json`** (the committed `claude/settings.json` is retired — see `claude/.sync`; the `CLAUDE_SETTINGS_FILE` env var is the test seam for that hardcoded path). But writing that JSON entry is **not sufficient** — `claude plugin install <name>@<mp>` can only resolve a marketplace the CLI has actually fetched/registered. The entry won't show in `claude plugin marketplace list` and has no `~/.claude/plugins/marketplaces/<name>/` cache dir until you run `claude plugin marketplace add <abs-path>` (idempotent: fetches when missing, "already on disk" no-op when present). So sync runs `marketplace add` per auto-managed local marketplace. An entry owns its marketplace when `mp_name == plugin_name`, or when `<path>/.claude-plugin/marketplace.json` `.name` equals `mp_name` (for example `vaudeville@paulnsorensen`, because vaudeville's manifest names its marketplace `paulnsorensen`). `modify_settings.json` applies the same rule. A shared name such as `@local` has no manifest that names it, so sync skips it. The old `sync_vaudeville_cache` symlink hack built an unregistered `local` marketplace with no `marketplace.json`, so `vaudeville@local` always failed to install; without it a freshly-added local plugin like milknado fails to install on first sync, and the failure is swallowed by the install step's `2>/dev/null`. Symptom: sync prints `Installing <plugin>... failed` but the plugin never lands in `claude plugin list`.

## skhd (removed 2026-08)

skhd is removed from this repo and this machine. The `skhdrc` was an empty skeleton after the yabai removal, so nothing used it. A stray `asmvik/formulae` tap also shipped `skhd`, which made the bare name ambiguous and broke the `dots up` brew-upgrade leg. The removal deleted `skhd/`, `zsh/skhd.zsh`, the `packages.yaml` entry, and the `koekeishiya/formulae` tap entry. If skhd returns, install it with the fully-qualified name `koekeishiya/formulae/skhd` and grant Accessibility access manually.

## CodeRabbit configuration review

Use the `config-review-bot` skill for repository configuration audits and requested setup changes.
`paulnsorensen/git-gouda` ships it; the local `coderabbit` skill is retired (2026-11-29).[^coderabbit-gouda]
The official CodeRabbit skills cover CLI code reviews and bot-thread fixes, not this configuration-audit workflow.[^coderabbit-skills]
The skill keeps audit mode read-only and confirms defaults in current product documentation.[^coderabbit-gouda]

`dots sync` vendors the skill for Claude and OMP through chezmoi assembly.
The same sync refreshes the Skills CLI copy under `~/.agents/skills` for the other harnesses; chezmoi intentionally excludes that cache.[^coderabbit-deploy]
No manual `npx skills add` step is necessary.

CodeRabbit uses the review rules in `.coderabbit.yaml` and the repository guidance in `AGENTS.md`.[^coderabbit-guidelines]
The repository no longer ships separate GitHub coding-agent instructions.

A successful CodeRabbit status does not alone prove that a review completes.
PR 967 has a successful status while its bot comment reports a review-capacity limit.[^coderabbit-limit]
Check completed-review evidence for the exact commit before relying on a replacement reviewer.

[^coderabbit-skills]: <https://github.com/coderabbitai/skills/tree/main/skills>
[^coderabbit-gouda]: `skills/_registry.yaml`, `paulnsorensen/git-gouda` source; the `config-review-bot` skill definition in that repository.
[^coderabbit-guidelines]: `.coderabbit.yaml:33-75`; `tests/config-validation.bats` checks the shell and repeated-defect guidance.
[^coderabbit-limit]: <https://github.com/paulnsorensen/dotfiles/pull/967#issuecomment-5644530712>
[^coderabbit-deploy]: `skills/_registry.yaml:1-5`; `.sync-lib.sh`, `_cz_vendor_external_skills`; `chezmoi/lib/install-external.sh`; `chezmoi/.chezmoiignore:19-24`.

*Source: Cargo installer and isolated Linux builds · Updated: 2026-12-14 · Supersedes: interactive-only zsh defaults*
