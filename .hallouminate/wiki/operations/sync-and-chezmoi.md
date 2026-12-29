# Sync System + Chezmoi

`dots sync` combines the existing symlink and `.sync` scripts with chezmoi deployment. The native assemblers stage the agent configuration.

## The symlink + `.sync` system

`.sync` walks the repo and symlinks dotfiles into `$HOME`, dispatching per-directory `.sync` scripts for custom setup (fonts, iterm2, chezmoi).

- **Skip list** — dirs never symlinked to `$HOME`. Canonical source is `SYNC_SKIP_LIST` in `.sync-lib.sh`: `.git`, `.local`, `.worktrees`, `reference`, `packages`, `brew`, `apt`, `agents`, `agent-profile`, `codex`, `cursor`. `agent-profile` remains excluded to protect personal state left by old installs. `cursor` stays in the list after the repo removed Cursor (2026-12-11). The main checkout can still hold old Cursor runtime data, and the generic `ln -s "$dir/$file" ~/.$file` would make `~/.cursor` a whole-dir symlink into the repo. `/cursor/` is also gitignored. See [[../harnesses/cursor]].
- **Hidden-directory dispatch** — visible dirs are iterated by `for file in *`; hidden dirs (leading `.`) by `sync_hidden_dirs`. Both share one rule: if `$dir/.sync` exists, run it. `chezmoi/` is a visible dir that owns its `.sync` and short-circuits before symlinking.
- **Dead links** — `prune_dead_home_links` (2026-12-28) removes a dead `~/.<name>` link when its target is the missing top-level entry `<name>` of this clone. `sync_entry` visits only entries that exist, so a deleted directory left its link behind and `dots doctor` reported it (`~/.profiles` after #1835). Other dead links stay. A linked worktree removes nothing.
- **`bin/` is special** — it is **never** copied or symlinked into `$HOME`. It runs live from the clone via `export PATH="$DOTFILES_DIR/bin:$PATH"` in `zsh/core.zsh`. There is no `dot_bin` chezmoi source. This is deliberate (PATH-from-clone, not copy-and-apply): edits to `dots`/`gh-*` helpers are live immediately, preserving the in-repo dev loop for the repo's own tooling.

### Backup/rollback subsystem — retired

The custom backup/restore/rollback subsystem has been **deleted** (chezmoi-consolidation, Stage 1). `dots rollback` no longer snapshots — it prints the git-backed undo path (`git revert` + `dots sync`). `dots backups` / `dots clean` are gone (`tests/dots.bats` asserts the retirement). The manifest/backup scaffolding in `.sync` has been removed; only `last_sync` (timestamp) remains. The file has been renamed from `.sync-with-rollback` to `.sync`.

### Sync history log (2026-10-09)

A successful sync appends `<unix epoch> <40-hex dotfiles HEAD sha>` to `$DOTFILES_STATE_DIR/sync-history.log` through `record_sync_history` (`.sync-lib.sh`). `.sync` calls it only after the `SYNC_FAILURES` check, so a failed sync appends nothing. The function never fails the sync: it warns and skips the line when git cannot read HEAD. When the clone has uncommitted changes, the line ends with the word `dirty`, because HEAD does not describe the deployed tree. The field gate ignores dirty lines. `.sync` honors an exported `DOTFILES_STATE_DIR`, the same default that `bin/dots` and `hc_git.default_history_path` use. `last_sync` holds one overwritten timestamp, so it cannot anchor a measurement window. The `harness-climb` field gate reads this log to find the first sync that deployed a merge commit. See [[architecture/harness-climb]].

A second log, `tilth-history.log`, sits beside it (2026-11-29). `record_tilth_history` (`.sync-lib.sh`) appends `<unix epoch> <short tilth commit>` from `tilth --version`, which prints `0.0.0-experimental+<sha>`. `.sync` calls it before the `SYNC_FAILURES` exit, because the chezmoi `run_after` installer can replace the tilth nightly in a sync that later fails. A version without a commit suffix writes no line and gives one warning. The `harness-climb` field gate of a tilth round reads this log to find the first sync whose tilth build contains the merge commit. See [[architecture/harness-climb]].

## Phase ordering: prepare → package-sync → final

`dots sync` applies chezmoi **twice**, with package convergence in between, because the two have a circular dependency: packages are pinned by a chezmoi-managed manifest, and some chezmoi templates need the converged binaries.

`dots sync` has no dry run. It rejects `--dry-run` and other unsupported arguments before it makes changes. Older versions ignored unknown arguments and could run a full upgrade instead.
Use `chezmoi --source "$DOTFILES_DIR/chezmoi" diff` for managed files and `mise -C "$HOME" prune --dry-run` for cleanup. To inspect eligible mise bumps, use `mise -C "$HOME" upgrade --bump --dry-run --exclude aqua:codeberg.org/mergiraf/mergiraf --exclude aqua:mikefarah/yq`. None previews the whole sync.

`dots sync` upgrades packages by default before it applies settings.
`--no-upgrade` skips upgrades, not deployment. It still applies files, checks harness versions and can install packages or run `mise prune -y`.
Combine it with `refresh` to bypass the package cache without enabling upgrade mode.
`dots up` retains its Git pull and then uses the same sync path.
`dots sync` does not pull Git changes.[^upgrade-first]

`dots sync`, `dots up`, `dots update` and `.sync` validate all arguments before making changes. They recognize `help`, `-h` or `--help` in any position.
An unsupported option, including the retired `--accept-agent-drift`, stops the command even with help. This prevents an obsolete option from starting a deployment.[^sync-help]

`run_sync` uses this order:

1. **Prepare:** Bootstrap chezmoi if necessary, then apply only the tracked mise manifest.
2. **Packages:** Run package convergence with the tracked manifest and the selected upgrade mode.
3. **Configuration:** Run the remaining directory scripts and symlink steps after package convergence succeeds.
4. **Final apply:** Check harness versions, apply the full chezmoi source, then check versions again.

The prepare exception prevents stale live mise pins from blocking their own replacement.
See [[mise-manifest-precedence]].
Upgrades preserve existing package exclusions.
Brew, cargo, npm, uv, and gh-extension pins never float to arbitrary latest releases.
mise pins are the exception since 2026-09-28: upgrade mode bumps them through `bump_mise_manifest` and writes the result back into the tracked manifest (see Update vectors).

A package process failure stops configuration dispatch.
A failed final apply retains installed packages and records a sync failure.
Remaining post-apply steps still run before the failure summary.[^upgrade-first]

[^upgrade-first]: `.sync:125-180`, `.sync-lib.sh:200-221`, `bin/dots` upgrade dispatch, and `tests/sync-orchestrator.bats`. The shared upgrade mode removes the need for a separate package-upgrade command before settings deployment.

Two consequences worth internalizing:

- **`verify_harness_versions` reads each pin from its installer source** (`.sync-lib.sh`, `harness_pin_*`): OMP from `OMP_PIN` in `packages/sync.sh`, Codex from the `aqua:openai/codex` pin in `chezmoi/dot_config/mise/config.toml`, and Pi from the `pi` entry in `packages/packages.yaml`. A pin that cannot be read fails the gate loudly. `HARNESS_PIN_ROOT` (the directory of `.sync`) selects the root.
- **The final apply is the only step that refreshes most live config**, so anything the package phase reads from a live file must be applied during *prepare* instead. That is exactly the trap in [[mise-manifest-precedence]], and the reason `apply_mise_manifest` exists in the prepare branch.

### Decision: one copy of each harness pin (2026-09-24)

Until 2026-09-24, `.sync` held a second literal copy of each harness pin. Renovate
had to rewrite both copies in one grouped PR (OMP, Pi). Codex had no manager, so its
guard literal moved by hand. The copies drifted anyway: a session-analytics pass found
repeated `omp version mismatch: expected omp/17.2.12, got omp/17.2.15` sync failures
(#754), and the Codex manifest outran its guard in #818.

The gate now reads the installer pins directly, so there is no second copy to drift.
The `.sync` Renovate managers and the `oh-my-pi` / `pi-coding-agent` group rules are
gone. `tests/packages.bats` checks that each reader returns its installer pin and that
`.sync` holds no version literal. `tests/sync-orchestrator.bats` derives `OMP_VER`,
`CODEX_VER`, and `PI_VER` from the same sources.

## Package installation (`packages/sync.sh`)

`.sync` forks to `packages/sync.sh`, which installs everything declared in `packages/packages.yaml` (SHA-256-cached to skip when the file is unchanged).

- **Homebrew is the installer on both macOS and Linux.** The old Linux path (`sync_apt`, advisory-only — it *reported* missing apt packages but never installed) is gone; Linux now runs `sync_brew` like macOS. On a fresh Linux box the install script bootstraps Homebrew to `/home/linuxbrew/.linuxbrew` and `sync_brew` evals `brew shellenv` to get it on PATH for the rest of the run; `zsh/core.zsh` does the same eval for new shells.
- **Build deps are front-loaded on Linux.** `bootstrap_brew_deps_linux` (first thing in `sync_brew`) installs Homebrew's prerequisite toolchain (`build-essential procps curl file git`, or the dnf/yum/pacman/zypper equivalent) via the system package manager *before* the brew install, so the one sudo password prompt lands at the very start of the sync. It no-ops when `gcc`/`make`/`git`/`curl`/`file` are all present (no prompt on a warm box) and runs without `sudo` when already root (containers).
- **Casks are macOS-only** — `brew install --cask` errors on Linux, so the cask passes (and the greedy-cask upgrade) are Darwin-guarded.
- **Package names are always the brew formula key** (`.key`) on both platforms. There is no per-OS name override anymore (the dropped `apt:` field). `platform: mac` / `platform: linux` still gate which entries install where.
- **Pre-brew bootstraps on Linux** (brew isn't on PATH yet when these run): yq is downloaded as the Mike Farah Go binary into `~/.local/bin` (Ubuntu's apt `yq` is the wrong kislyuk/yq), and `uv` via the astral installer.
- Other sources (`cargo`, `npm`, `uv`, `gh-extension`) run cross-platform unconditionally. On Linux, npm comes from the brew `node` formula (which bundles it).

### Gotcha: omp is installed from the pinned release asset, not the upstream installer

**History**: `converge_omp_native` used to pipe `https://omp.sh/install`. That script resolves the tag through unauthenticated `api.github.com` (60 requests per hour per IP) and reads no `GH_TOKEN`. A spent budget returned 403, which the script misreported as `Release tag not found: v18.x.y`, and `dots up` failed with `omp` in `FAILED` while `gh release view` showed the tag present. The first response was "wait for the reset window"; the recurrence made that untenable.

**Now**: `converge_omp_native` downloads `https://github.com/can1357/oh-my-pi/releases/download/$OMP_PIN/omp-<os>[-musl]-<arch>` with `curl` directly (`packages/sync.sh`). Release downloads carry no API budget, so the pinned URL needs no API call and no token. `omp_release_asset` maps the host onto the asset name: `uname` for the OS, `sysctl -in hw.optional.arm64` for Darwin (NOT `uname -m`, which reports x86_64 under Rosetta and would pin an Apple Silicon Mac to the translated build), `uname -m` on Linux, plus musl detection.

Download OMP into a private, unique staging directory under `~/.local/bin`. Check the asset against the SHA-256 pin in `packages/lib-pinned-assets.sh` **before** `chmod`, ad-hoc signing on Darwin, the `--version` probe and the final rename. Signing must precede the probe on Darwin. A failed check leaves the installed binary intact.

Update the OMP and Linux yq pins manually. Renovate skips both because a version-only update cannot pass the digest check.[^manual-digest-pins] Verify the publisher's SHA-256 digests. Update `OMP_PIN` in `packages/sync.sh` with all six OMP digests, or update `aqua:mikefarah/yq` in `chezmoi/dot_config/mise/config.toml` with both Linux yq digests. Change the version and matching entries in `packages/lib-pinned-assets.sh` in the same change. Do not fetch checksums at install time. The Linux yq bootstrap can fall back to a pinned Go install on download failure, not on a checksum mismatch.

[^manual-digest-pins]: `renovate.json5:104-108`; `tests/mise-config.bats:90-95`; `packages/lib-pinned-assets.sh:3-14`.

## Update vectors (2026-09-28)

`dots sync` runs in upgrade mode by default (`parse_sync_args` in `.sync-lib.sh`). `dots update` and `dots up` add a Git pull in front of the same sync. Renovate updates eligible pins; Git delivers both automatic and manual pin changes. The table names each channel, whether one sync moves it, and the mechanism.

| Channel | Moves on `dots sync` | Mechanism |
|---|---|---|
| Brew formulae in `packages/packages.yaml` (including `mise`) | yes | `brew update`, then `brew upgrade --formula` only for declared, outdated formulae. Include development formulae only in dev mode. |
| Brew formulae not declared | no | by design; declare a formula to upgrade it |
| Casks | yes | `upgrade_casks_greedy`; `greedy: false` casks self-update |
| mise tools, claude, codex (`chezmoi/dot_config/mise/config.toml`) | yes | `mise install` to the pin, then `mise upgrade --bump` (except Mergiraf, which uses manual releases, and yq, which needs matching Linux bootstrap digests) on the live file, mirrored into the tracked manifest; the bump ships as an auto-merge PR on the fixed `chore/mise-pins` branch (`publish_mise_pin_bump`, `packages/lib-mise-pins.sh`); the next `dots sync` after the merge fast-forwards main (`settle_mise_pin_bump`) |
| omp (`OMP_PIN`), pi (npm pin) | to the pin | `converge_omp_native`, `sync_npm` |
| cargo, npm, gh-extension entries | to the pin | unpinned entries install once and never float |
| uv tools | to the pin | `float: true` moves every sync; unpinned entries move in upgrade mode |
| tilth, hallouminate | yes | `run_after_install-*.sh.tmpl` nightly channel |
| Claude skills (`~/.claude/skills`) | yes | chezmoi vendoring; unpinned sources float to the default branch |
| Codex skills (`~/.agents/skills`) | yes | `install-external.sh --force` (`npx skills add --copy`) |
| Claude MCP entries, plugin membership | yes | `reconcile_claude_mcps`; plugin reconcile on registry change |
| Claude plugin versions | no | `claude plugin update <name>`; the CLI owns this |
| OMP plugins, Pi extensions | yes | `sync_omp_plugins`, `pi update --extensions` |
| tmux plugins | yes | `install_plugins`, then `update_plugins all` in upgrade mode |
| Homebrew itself | yes | `brew update` |
| macOS, App Store apps, Tailscale | no | `softwareupdate`, `mas upgrade`, and the app; outside `dots` |

### Gotcha: a mise pin bump must go through the live file

`mise upgrade --bump` rewrites the config that defines each tool. Under the proximity rule in [[mise-manifest-precedence]] that is the live `~/.config/mise/config.toml`, never `MISE_GLOBAL_CONFIG_FILE`. `bump_mise_manifest` (`packages/sync.sh`) therefore requires live and source to be byte-identical, bumps the live file from `$HOME` without `MISE_GLOBAL_CONFIG_FILE`, and copies the result into `chezmoi/dot_config/mise/config.toml`. `publish_mise_pin_bump` commits the manifest to the fixed `chore/mise-pins` branch off `origin/main` and force-pushes it. It opens a PR only when no open PR exists for that branch; otherwise the push updates the open PR. A divergence guard compares the manifest blob from before the bump with `origin/main`. When they differ, the sync keeps the local bump and publishes nothing, so unpushed local edits never reach a public branch. The local manifest stays dirty until the PR merges, because the live file must match it. Renovate closes the PRs it had open for the same bumps. mise rewrites each value with the version it resolved; the first bump (2026-09-28) kept the `v` tag prefixes and moved 9 pins, including two majors (node 24->26, tokei 14->15) that Renovate would have held for manual review. `sync_npm` and the nightly `run_after` installers then reinstalled the declared npm globals under the new node in the same sync; undeclared globals (`ccusage`, `@govcraft/agent-skills`) did not carry over. Decision 2026-09-28: chosen over report-only drift output.

**Auto-merge and settle (2026-10-07).** After the push, `gh pr merge --auto --squash` enables auto-merge; `main` requires the CI checks and allows squash only. The divergence guard also accepts a manifest equal to the `chore/mise-pins` tip, so a second sync before the merge still publishes. That match counts only while the tip's parent holds the `origin/main` manifest. The commit replaces the whole manifest, so a stale branch would revert manifest edits that reached `main` after the PR opened (Renovate pins land there often), and auto-merge would land the revert.

`dots sync` (`do_sync` in `bin/dots`) calls `settle_mise_pin_bump` before it starts `.sync`. It acts only on `main` and never when the user staged the manifest. When `main` is behind `origin/main`, three cases fast-forward with `git merge --ff-only origin/main`:

- The PR merged: the dirty manifest equals the `origin/main` manifest. Settle stages it first. Git refuses a fast-forward over a dirty file even when the file already holds the incoming content, but a staged file that matches the incoming tree passes.
- `main` changed the manifest while the PR was open: the dirty manifest equals the stale pin branch tip. That bump is public, so settle drops it and fast-forwards. The same sync bumps again and force-pushes a fresh commit on top of `origin/main`, which clears the PR conflict.
- The PR merged, then `origin/main` edited the manifest again (`history`): the pin branch is gone, but the dirty manifest equals the manifest at an incoming commit whose subject starts with `chore(mise): bump pins`. Settle drops it and fast-forwards. A dirty manifest that matches only a non-pin commit stays, with a warning, so a local revert is not lost. The same sync bumps again.

Other local edits that overlap the incoming commits make git refuse; settle then puts the dirty manifest back, unstaged, and warns. It runs in `bin/dots`, not `.sync`, so the fast-forward never rewrites a script that is running. The fast-forward also brings in every other commit on `origin/main`, the same as `dots up`. Closing a pin PR does not stop the bump: the next sync opens a new one. Hold a pin through the manifest or Renovate config instead. Decision 2026-10-07: chosen so the user needs only `dots sync`; the old flow left the tree dirty until a manual `dots up`.

**Own-bump state file (2026-12-06).** Several machines publish to the same `chore/mise-pins` branch, so one machine's bump can replace another's. The replaced bump then matches no public pin bump, and settle used to keep it dirty. That blocked every later fast-forward. `bump_mise_manifest` now records each bump blob in `$DOTFILES_STATE_DIR/mise-pin-own-bumps` before it publishes (last 20 ids). When settle finds no public match but the blob is in that file (`own`), it drops the bump and fast-forwards, also on an up-to-date `main`. The same sync then bumps again. An unrecorded hand edit keeps the old behavior. Publish also skips the push when the current pin branch tip already holds the same manifest blob, so a second machine with the same bump causes no new CI run.

### Gotcha: the mise binary was never declared

`sync_mise` bootstrapped `mise` with `brew install`, but `brew upgrade --formula <declared>` only moves declared formulae. `mise` is now a declared formula in `packages/packages.yaml`.

### Gotcha: stale native skill copies shadow `~/.agents/skills`

Older `skills` CLI releases copied Cursor skills into `~/.cursor/skills` (Cursor removed 2026-12-11), and a retired leg copied a tree into `~/.pi/agent/skills`. Both harnesses read `~/.agents/skills` now, so those copies froze in June and August while the shared tree kept moving. `install-external.sh` evicts a copy when the same name exists in `~/.agents/skills` and no `.dotfiles-managed*` manifest in that root owns it. Manifest-owned and harness-only skills stay.

## Chezmoi-managed subset

chezmoi renders the files that need per-machine templating (work vs. personal git email), per-OS branching, or secret injection — things plain symlinks can't do. Everything else stays on the symlink system.

**Source:** the `chezmoi/` subdir. Currently manages, among others:

- `~/.gitconfig` — `chezmoi/private_dot_gitconfig.tmpl` (templated `{{ .email }}`; includes an `[http "https://gopkg.in"] followRedirects = true` block — an HTTP-redirect setting, **not** a `[url] insteadOf` rewrite).
- `~/.zprofile` — `chezmoi/dot_zprofile` (plain, not templated). A **static** equivalent of `eval "$(brew shellenv zsh)"` (the eval costs ~40ms per login shell) guarded by `[[ -d /opt/homebrew ]]`, plus the multiplier-dots overlay block (markers must stay byte-identical — multiplier-dots greps for them). **nvm is deliberately NOT initialized here**: the overlay's `profile.sh` owns nvm entirely (it has a `MULTIPLIER_PROFILE_SOURCED` re-source guard; `nvm.sh` itself has none, so a standalone nvm block double-sources it, ~50ms wasted — that was the pre-chezmoi state). Regenerate the static block with `brew shellenv zsh` if Homebrew relocates.
- `~/.claude/settings.json` — `dot_claude/modify_settings.json` authors the file WHOLESALE on every apply from `chezmoi/lib/claude-settings-authoritative.json` (static keys) + `chezmoi/.chezmoidata/claude.yaml` (registry-authored `hooks`, `enabledPlugins`, `extraKnownMarketplaces`, `permissions.*`). Live drift on managed keys is wiped; an unknown live key-path HALTS apply (fold it into a source, then re-sync) — unless it prefix-matches `chezmoi/lib/claude-settings-ignore.txt` (newline dot-paths, seeded `tui` + `env.SSL_CERT_FILE`): ignored paths are a third disposition (issue #355) — exempt from the halt AND their live value is preserved through the merge, except where the desired doc already owns the leaf (repo intent wins). The convention is per-guard by file naming (`lib/<guard>-ignore.txt`), no shared loader. (An earlier revision of this page wrongly named the file `create_settings.json` — it has been `modify_settings.json` since the modify_ rewrite.)
- Claude and Codex defaults converge through chezmoi.
- `~/.claude/{skills,agents,commands,hooks,lib,reference,workflows}` — deployed as chezmoi **`exact_` dirs**, assembled at sync time by `sync_claude_chezmoi_sources` (`.sync-lib.sh`, called from `chezmoi/.sync` before apply): registry-selected local skills (`claude.yaml skills:`), vendored external skills (`skills/_registry.yaml` → offline-tolerant clone cache under `~/.cache/dotfiles/claude-skill-sources`), agents rendered with frontmatter from `agents/registry.yaml`, and the `claude/` + `agents/{hooks,lib,reference}` asset dirs. `exact_` semantics = **deletions propagate**. The assembled trees are derived, gitignored state; repo dirs stay the source of truth. After a successful apply, `bin/dots:do_sync` forces `chezmoi/lib/install-external.sh` for non-Claude `skills`-CLI harnesses. It sets `SKILL_EXCLUDE_AGENTS=claude-code`. The installer targets every other agent in `chezmoi/lib/skill_agents.txt`. There is no per-machine agent setting. The `.env` setting `SKILL_HARNESSES` was removed on 2026-12-23: a stale value named no usable agent, so each sync skipped `~/.agents/skills` and still succeeded. The installer compares the source checkout with the global `skills list --json` output. It removes source-owned names that disappeared upstream. OMP also discovers `~/.agents/skills`, so this cleanup prevents retired cross-harness skills from leaking into OMP.
  Claude Code can [download account skills](https://code.claude.com/docs/en/skills#where-synced-skills-load) into `~/.claude/skills/synced/` at startup and while a session runs.
  Keep this account-owned directory and its contents out of exact cleanup. A blanket `!.claude/**` exception overrides the more specific ignore rules. Limit the exception to Markdown and text files so chezmoi skips the `synced` directory but still removes stale sibling skills.

  *Source: `chezmoi/.chezmoiignore`, `tests/sync-claude-sources.bats` · Updated: 2026-12-11 · Supersedes: repeated removal of account skills.*
- `~/.claude.json` user-scope `mcpServers` — reconciled against `claude.yaml mcps:` by `run_onchange_after_sync-claude-mcps.sh.tmpl` → `chezmoi/lib/claude-mcp-reconcile.sh` via the `claude mcp` CLI + a manifest at `~/.claude/.chezmoi-mcp-manifest`: registry adds/updates/removes its own entries, adopts matching live entries on first run, and never touches hand-added live MCPs (flagged in output instead).
- `~/.omp/agent/config.yml` — `dot_omp/private_agent/modify_config.yml` authors the file WHOLESALE on every apply from `chezmoi/.chezmoidata/omp.yaml` (`omp.config`), mirroring the [[architecture/adr-chezmoi-authoritative-claude]] recipe. Live drift on managed keys is wiped; an unknown live key-path HALTS apply. `setupVersion` is exempt (machine state — preserved from live, never authored). NOT an `exact_` tree: `~/.omp/agent/` holds live sqlite DBs (agent.db, history.db, models.db) that must survive apply. Payload: `disabledProviders: [claude]` stops omp reading `~/.claude`; note this array *replaces* (not merges) across omp config layers, so a project-level `.omp/config.yml` can silently re-enable `claude`. New oh-my-pi discovery providers ship enabled-by-default: v17.2.11 added the `agent-plugins` provider (Agent Plugins 1.0.0 standard) as a *separate* id from the pre-existing `claude-plugins`/`omp-plugins` legacy providers, so it silently bypassed the shut-off-external-discovery intent until added to `disabledProviders` by name (issue #653). A bare version bump does not audit for this; check each release's new provider ids against the list before reconciling doc-drift's manifest. That manifest is no longer in this repo — since 2026-08-23 it lives at `routines/doc-drift/sources.yaml` in the private `paulnsorensen/routines` repo (see [[cloud-routines-location]]).
- `~/.pi/agent/` — `pi.yaml` and `dot_pi/` own settings, models, MCP configuration, package policy, extensions, and theme. Pi keeps auth, trust, sessions, caches, and package stores. Pi discovers shared skills from `~/.agents/skills`; chezmoi does not copy them.
- `~/.config/opencode/` — `opencode.yaml` and `dot_config/opencode/` own `opencode.json` (through a drift-gated modify script), `tui.json`, and the theme. OpenCode keeps auth, sessions, state, and the plugin install files it writes beside the config, so the directory is not an `exact_` target. See [[../harnesses/opencode]].
- Global instructions for Claude, Codex, Pi, and OpenCode, plus the Codex and OpenCode preamble copies, are installed by the `run_onchange_*` helpers.

**First-init (interactive):** `dots sync` dispatches to `chezmoi/.sync`, which runs `chezmoi init --source $DOTFILES/chezmoi` if `~/.config/chezmoi/chezmoi.toml` is missing. `.chezmoi.toml.tmpl` prompts for `email` (and the `localLLM` flag); answers persist and aren't re-prompted. **Subsequent runs:** `chezmoi apply --force`, non-interactive. **Non-TTY fallback:** writes a `sourceDir`-only stub; a later apply fails loud on any template reading `[data]` (run from a TTY to populate it).

### Hard rules

1. Never commit plaintext secrets to `chezmoi/`. Use `encrypted_` or `{{ env }}` / `{{ onepasswordRead }}`.
2. Never edit a chezmoi-managed source via the target path. Use `chezmoi edit ~/.gitconfig` so templating round-trips.
3. Always `chezmoi --source $DOTFILES/chezmoi diff` before applying when you've changed templates.
4. `prompt*` template funcs (`promptStringOnce`, …) belong **only** in `.chezmoi.toml.tmpl`. A `prompt*` call in a regular dotfile template re-prompts on every `apply`/`diff`/`status`, breaking `dots sync`. Pull the value through `[data]` instead.

### Adding a chezmoi file

Drop a templated source under `chezmoi/` using the [source-state attributes](https://chezmoi.io/reference/source-state-attributes/) (`private_`, `dot_`, `executable_`, `encrypted_`, `create_`, `modify_`, `.tmpl`). Prefix order is rigid and target-type-dependent — check the reference before `encrypted_private_dot_…`-style names. Add a test to `tests/chezmoi-wiring.bats`.

**Inspect/debug:** `chezmoi --source $DOTFILES/chezmoi diff` (what would change) · `data` (rendered namespace) · `execute-template < FILE.tmpl` · `chezmoi doctor`.

### Gotcha: `case` inside `$(…)` breaks macOS `/bin/bash` (3.2.57)

A `run_onchange`/`.chezmoiscripts` shell script (or any repo `.sh`) that nests a `case … esac` **inside a `$(…)` command substitution** must parenthesize every pattern — `(git) … ;;`, not `git) … ;;`. macOS ships GNU bash 3.2.57 (the GPLv2 freeze), whose parser naively counts parens while scanning for the end of `$(…)` and treats the pattern's closing `)` as closing the substitution → `syntax error near unexpected token ';;'` **at parse time** (so it fails even on machines where the code path never executes). Linux/Homebrew bash 5.x parses both forms fine, which is why it survives CI/review and only bites on a real macOS `dots sync`.

Two safe forms: parenthesize the patterns (`(git)`), or define the `case` in a named function and call it via `$(fn)` — the `case` is then not textually inside the substitution. `chezmoi/dot_claude/modify_settings.json` uses the function form deliberately; `run_onchange_after_sync-claude-plugins.sh.tmpl` (added #378) hit the bug and was fixed to the parenthesized form.

### Gotcha: chezmoi runs scripts in name order (fixed 2026-12-28)

A script that reads the output of another script needs a name that sorts after it. `install-prompts.sh` ran before `install-tilth.sh`, but it builds the Codex and OpenCode preambles from `tilth preamble --append`. A sync that upgraded tilth therefore installed the preamble of the old build and still reported success. The next sync repaired it.

The script is now `run_onchange_after_render-prompts.sh.tmpl`. chezmoi also stops at the first script that fails, so the name sorts before `sync-claude-*`: a Claude-only failure must not block the Codex and OpenCode preambles. `tests/install-prompts.bats` runs a real `chezmoi apply` twice with the real script names and checks both rules.

To find this fault, run `chezmoi --source "$DOTFILES_DIR/chezmoi" status` after a successful sync. An `R` line for a `run_onchange` script then means that its input changed after it ran. After a failed sync, it can also mean that the script did not run. `R` lines for `run_after` scripts are normal, because those scripts run on every apply.

### Gotcha: startup caches that never refresh

Two zsh-startup caching patterns in this repo looked correct but silently degraded; both are fixed, remember the *why*:

- **`compinit` never touches an unchanged `.zcompdump`** — a "-C when the dump is <24h old" gate therefore stops firing ~24h after the dump is first written (mtime goes stale forever, every shell pays the full compaudit sweep again). `zsh/completion.zsh` explicitly `touch`es the dump in the full-`compinit` branch to reset the window. Verified empirically: backdating the dump and running full `compinit` leaves the mtime unchanged.
- **Caching `eval "$(<tool> init zsh)"` output makes transient failures permanent** — the uncached eval self-heals next shell; a cache written with a bare `> $cache` persists partial output from a failed init and sources it forever. `_init_cache` in `zsh/tools.zsh` writes to a temp file, checks the exit code, and atomically swaps — a failed init leaves the old cache intact (or none), never a poisoned one. Caches live in `~/.cache/zsh-init/`, keyed on binary mtime via zsh's fork-free `$commands[tool]`.

Every assembled `exact_` tree also needs an `ignores:` entry in
`.markdownlint-cli2.yaml`. The tree is gitignored but still on disk, and
`just check` globs `**/*.md`, so vendored external skills fail `lint-markdown`
on rules their upstream repos never enforced. The OMP tree was missed until
2026-09-06 (PR #893); Claude and Codex were already listed.

## Shell functions need tests

Every shell function that does real work needs a bats test. `.sync` (and any orchestrator) forks to tested functions instead of nesting untestable logic inline — `.sync` runs on every `dots sync`, so a regression there breaks the whole environment, and inline logic can't be exercised without running the full destructive sync against a real `$HOME`.

- New shell logic goes into a named function in a sourced library (`.sync-lib.sh`, `chezmoi/lib/*.sh`, `claude/lib/sync-common.sh`), taking inputs as arguments (no hidden globals).
- A `tests/<area>.bats` file exercises every branch; mock externals (`gh`, `claude`, `yq`, `jq`, `chezmoi`) by putting fakes earlier on `$PATH` (see `tests/chezmoi-wiring.bats`, `tests/skills-external.bats`).
- `.sync` scripts stay thin: parse args, source lib, dispatch. Add new test files to `tests/run-tests.sh` so `dots test` runs them.

### Parser tests must use persistent environment setup

Set `UPGRADE_MODE` with a separate `export UPGRADE_MODE=true` statement before calling `parse_sync_args --no-upgrade`.
A function-prefix assignment creates a temporary binding that Bash restores after the function returns.
The old test therefore observed `true` after the parser correctly exported `false`.
The separate export matches the persistent environment used by the real sync caller.[^parser-test-environment]

[^parser-test-environment]: `tests/dots.bats:298-302`; `.sync:83-86`; `.sync-lib.sh:199-221`. Reproduction on Bash 5.3.15: prefix assignment restores `true`; separate export and inherited child-process environment both retain `false`.

*Source: sync parser regression diagnosis · Updated: 2026-09-08 · Supersedes: none*

## Gotcha: private skill sources need a git credential helper (self-healed since 2026-08-28)

**Symptom (historical):** `dots up`/`dots sync` hung on `Username for 'https://github.com'` mid-sync. Cause: `_cz_vendor_external_skills` (.sync-lib.sh) clones external skill sources over plain HTTPS, and `skills/_registry.yaml` includes the PRIVATE repo `paulnsorensen/routines` — on a box where `gh` was authed but `gh auth setup-git` had never run, git had no credential helper and fell back to an interactive prompt. (A typed GitHub password would not have worked anyway — git password auth is dead; only the helper-supplied token works.)

**Fix (in code):**

- All network git calls in the vendoring loop (clone / pin fetch / float pull) and the `npx skills add` leg (chezmoi/lib/install-external.sh) run with `GIT_TERMINAL_PROMPT=0` — a missing helper now fails loud with a pointer to `gh auth setup-git` instead of prompting.
- `_cz_ensure_github_credential_helper` (.sync-lib.sh) self-heals before vendoring: gh present + authed + no `credential.https://github.com.helper` configured → runs `gh auth setup-git` automatically; otherwise warns once and never fails the sync.

**Rationale:** the registry comment always claimed a helper-less clone "fails and reports the source unavailable" — the code never enforced it until this change. Fresh Linux/macOS boxes now converge without manual `gh auth setup-git`.

## Gotcha: removing a skill `pin` must re-attach the cache to the default branch (fixed 2026-09-04)

**Symptom:** `skills/_registry.yaml` dropped `pin: next` for `paulnsorensen/easy-cheese`, but every `dots sync` still vendored the frozen `next` commit. No error, one warning: `pull failed, using cached checkout`.

**Cause:** the pinned path in `_cz_vendor_external_skills` (`.sync-lib.sh`) leaves the cache on a **detached HEAD** at `FETCH_HEAD`, with a single-branch fetch refspec. The unpinned path runs `git pull --ff-only`, which refuses on a detached HEAD. The warning was written for the offline case, so the stale pin looked like a network blip forever.

**Fix:** the unpinned path now detects a leftover `.dotfiles-pin` marker or a detached HEAD. It reads the remote default branch with `git ls-remote --symref origin HEAD`, widens the refspec with `git remote set-branches`, fetches it, checks out a tracking branch, and deletes the marker. A pin removal is a pin change, so a failure here is a hard error like the pinned path — not a warning. Bats: `tests/chezmoi-wiring.bats` "re-attaches to the default branch when a pin is removed".

**Context:** easy-cheese retired its `next` soak channel upstream (`c4bdcb3`, #558). The registry then tracked `main` unpinned. Since 2026-10-18 it pins `dist` (next section).

## Gotcha: easy-cheese ships helper scripts only on its `dist` branch (fixed 2026-10-18)

**Symptom:** `~/.claude/skills/<name>/` lacked `scripts/` for 12 of 13 easy-cheese skills. `/affinage` could not find `skills/affinage/scripts/affinage.pyz`. `~/.agents/skills` had every `scripts/` folder.

**Cause:** easy-cheese changed its GitHub default branch from `main` to `dist`. `main` gitignores `skills/*/scripts/*.pyz`; `dist` carries the built archives. `npx skills add` clones fresh, so it got `dist`. The Claude vendor cache in `_cz_vendor_external_skills` (`.sync-lib.sh`) was a single-branch clone of `main`, and the unpinned path only ran `git pull --ff-only`. It never saw the new default branch.

**Fix:** `skills/_registry.yaml` pins `paulnsorensen/easy-cheese` to `dist`. Every harness now installs the built branch, whatever the GitHub default is. The pinned path fetches the pin on every sync, so a cache left on `main` moves to `dist`. Bats: `tests/chezmoi-wiring.bats` "installs scripts/ from a pinned dist branch over a main cache" and "skill registry pins easy-cheese to its built dist branch".

**Gap closed (2026-10-30, #1489):** an unpinned source now follows a changed remote default branch. See the next section.

**Check:** after `dots sync`, `ls ~/.claude/skills/*/scripts` must match the `scripts/` folders on the source branch.

## Gotcha: unpinned skill caches must follow a remote default-branch change (fixed 2026-10-30)

**Symptom:** `~/.claude/skills/skillz` had no `scripts/` directory, so every `/skillz` command that runs `scripts/*.pyz` failed. `~/.agents/skills/skillz` (from `npx skills add`) had all four archives.

**Cause:** skillz-that-grillz#518 made `dist` the default branch and gitignored `skills/*/scripts/*.pyz` on `main`. The cache was a single-branch shallow clone of `main`. The unpinned path ran only `git pull --ff-only`, which follows the clone-time branch forever.

**Fix:** `_cz_vendor_external_skills` (`.sync-lib.sh`) runs `git ls-remote --symref origin HEAD` on every sync for an unpinned source. It re-attaches when the remote HEAD differs from the current branch or a `.dotfiles-pin` marker exists. The re-attach is the pin-removal code: `remote set-branches`, a shallow fetch, and `checkout -B --track`. A known but unreachable new branch is a hard error. An offline `ls-remote` keeps the cached branch with the usual pull warning.

**Why not `git remote set-head origin --auto`:** git docs say it works only when `refs/remotes/origin/<new>` already exists. A single-branch cache never fetched `dist`, so `set-head` cannot detect the move. Nothing in the sync reads `origin/HEAD`, so the fix does not maintain it.

**Guard:** `_cz_check_skill_archives` fails the sync when a vendored skill's `wedge.toml` names a target (top-level `name` or `[[target]] name`) and the skill lacks `scripts/<name>.pyz`. This catches any future source-only branch loudly instead of shipping broken helpers.

**No skillz pin:** the default-branch follow makes a `pin: dist` for skillz-that-grillz redundant. The easy-cheese `pin: dist` stays as an explicit choice.

Bats: `tests/chezmoi-wiring.bats` "follows an unpinned source's default-branch move", "keeps the cached branch when the remote is unreachable", and "fails when a wedge.toml target has no scripts/<name>.pyz".

[^sync-help]: `bin/dots:106-119,174-186`, `.sync-lib.sh:235-255`, `.sync:179-184`, `tests/dots.bats:166-175,259-274,326-344`.

*Source: Sync help dispatch and its regression test · Updated: 2026-12-12 · Supersedes: none*
