# bin-doctor — one install path per binary

`bin/bin-doctor` enforces the install contract from [[adr/manifest-pinned-packages]]. mise pins every tool it can install, `packages/packages.yaml` owns the remainder, and `packages/bin-doctor.allow` lists accepted exceptions with a reason. The `/bin-doctor` skill does the triage and asks before any uninstall. `dots doctor` runs `bin-doctor check`.

## Why a detector exists

`sync_brew`, `sync_cargo`, and the other installers only install and upgrade. They never remove a copy that another manager also provides. On 2026-09-27 the Linux box had 51 commands with two or more installed copies. The worst was the brew `rust` formula: brew's bin sat ahead of the rustup proxies. `cargo` ran 1.97.1 (Homebrew) while the mise `rust` pin said 1.98.1. No maintained tool detects shadowing across managers (researched 2026-09-27; `mise doctor` and `brew doctor` check only their own domain).

## Decisions

- **Linux uses brew's rustup proxies too.** `zshenv` and `zsh/core.zsh` put `$HOMEBREW_PREFIX/opt/rustup/bin` ahead of brew's bin on both platforms. `bin-doctor` reports a brew `rust` formula beside rustup as a `conflict`.
- **aqua before cargo.** A crate with release binaries in the aqua registry is a mise pin (cargo-deny, cargo-dist, mdbook, cargo-nextest). `packages.yaml` `source: cargo` is only for source-only crates (cargo-update, cargo-cache, bws).
- **Weekly `bin-doctor clean`.** A systemd user timer (Linux) or a launchd agent (macOS), both deployed by chezmoi and enabled by `run_onchange_after_install-bin-doctor-clean.sh.tmpl`. It runs only prompt-free cleanups that delete re-downloadable data.
- **`dots sync` runs `bin-doctor clean --sync`** (2026-10-29). The devbox container has no systemd user bus, so the weekly timer never ran there and `/home` reached 99%. `--sync` adds `mise prune -y`, `docker image prune -f`, and `docker builder prune --filter unused-for=168h`. The user starts a sync, so it may uninstall unpinned mise versions; the weekly job still must not (`tests/bin-doctor.bats` locks this). Docker keeps tagged images because `-a` deletes the 10 GB devbox image.
- **rustup owns the Rust toolchains; mise has no `rust` entry** (2026-11-21). The mise `rust` core plugin exports `RUSTUP_TOOLCHAIN`, which rustup ranks above `rust-toolchain.toml`. The global pin forced 1.100.0 into every checkout, and its `rustc`/`cargo` shims did the same in non-interactive shells. Without it, the rustup proxies read each repository's pin and fall back to the rustup default elsewhere.
- **`--sync` unlinks unused mise rust installs before `mise prune -y`.** mise removes an unused rust version with `rustup toolchain uninstall` (`uninstall_version_impl` in mise `src/plugins/core/rust.rs`), although the install is only a symlink to `~/.cargo/bin`. `bd_unlink_mise_rust` removes each symlink that no config selects, so prune never deletes a rustup toolchain. The `mise prune -y` step runs it first (`bd_mise_prune`). If the unlink fails, the step skips the prune and fails.
- **`--sync` moves agent servers off old versions before `mise prune -y`** (2026-12-18). mise keeps a version while a process that it started runs. On the devbox, the Remote Control server (`claude remote-control --spawn worktree`, started by `/opt/devbox/rc-loop`) ran for days, so prune kept every old Claude Code. `bd_refresh_stale_agents` reads the `is kept: still running as pid N` lines from `mise prune --dry-run --tools` (mise has no JSON form for them). It stops only a `claude remote-control` process whose parent is `rc-loop`. rc-loop starts it again through the mise shims on the pinned version, and session-salvage resumes its hosted sessions. An interactive Claude, Codex, or T3 session has no supervisor, and a stop would end its turn. So the step only names it, with its tmux pane and `claude --resume <id>` from `~/.claude/sessions/<pid>.json`. The T3 systemd service is not a mise process; `sync_t3_service` updates it.
- **No cargo cache step** (2026-11-21). `cargo cache --autoclean` deleted all of `~/.cargo/registry/src` on every `dots sync` and every six-hour timer run. Cargo compiles each registry crate with its source directory as the working directory, so concurrent agent builds failed. See the gotcha below. Cargo 1.88+ runs its own automatic GC, which deletes only sources unused for a month.
- **Rejected:** topgrade and brew autoupdate (in-place upgrades defeat the Renovate pins), cargo-sweep (unmaintained), `brew bundle cleanup` (needs a Brewfile and `--force`). The research report is `research/binary-manager-cleanup-hygiene` in the cheese corpus.

## Gotchas

- **mise shims for cargo binaries are not duplicates.** Until 2026-11-21, mise's `rust` entry was a symlink to `~/.cargo/bin`, so mise made a shim for every `cargo install` binary. Old dotfiles worktrees can still select a mise rust version. `bd_check_shadows` counts a shim only when a non-cargo mise bin dir holds that command.
- **A shim stands for the file it forwards to.** npm globals live in mise's node bin dir, which is also on PATH. Before 2026-10-12, `bd_check_shadows` reported each such shim as `mise` beside the `npm` copy, which gave 9 false findings. It now classifies a shim by the first mise bin dir file that holds the command, so the shim and the npm copy collapse into one.
- **`brew uninstall` autoremoves orphans.** Removing brew `node` on 2026-10-12 also removed `usage`, which `brew leaves` listed but brew had recorded as a dependency. Check `brew leaves` after any uninstall.
- **Deleting rustup's proxies from `~/.cargo/bin` is safe only with brew rustup on PATH.** A rustup proxy in `~/.cargo/bin` and brew's rustup proxy select the same toolchain: the `rust-toolchain.toml` pin, else the rustup default.
- **A cargo cache clean during a build looks like a missing binary.** On 2026-11-21, hallouminate `just verify` runs failed with `could not parse/generate dep info at: .../lance-*.d` and with ``could not execute process `<sccache path> rustc ...` `` and `No such file or directory (os error 2)`. Both files existed. The cause was `cargo cache --autoclean`: every directory in `~/.cargo/registry/src` had a birth time from that day, in waves after each sync. Cargo spawns rustc (or the wrapper) with the crate's deleted source directory as its working directory, so the spawn fails with ENOENT. In an isolated `CARGO_HOME`, builds that raced the autoclean failed 5/6 with sccache and 6/6 without it; without the autoclean, 0/6. sccache was a bystander.
- **`cargo uninstall` refuses a crate whose binary is already gone** ("corrupt metadata"). Remove its entries from `~/.cargo/.crates.toml` and `~/.cargo/.crates2.json`.
- **Check both PATHs.** Interactive zsh (`mise activate`) and non-interactive shells (mise shims from `zshenv`) resolve differently; agents and timers use the non-interactive one.
- **`mise prune` leaves stale PATH in running processes.** A shell or agent started before the prune keeps install dirs of pruned versions on PATH. Interactive zsh recomputes PATH on the next prompt. Non-interactive processes fall back to the shims, but sandboxed bats tests (own `MISE_DATA_DIR`) fail with "is not a valid shim". Run `eval "$(mise env -s zsh)"` first.
- **`uv cache prune` cannot get the cache lock while any `uv run` or `uvx` process runs.** Each one holds a shared lock for its whole life, and prune needs an exclusive lock. On 2026-11-02 every holder came from an open agent session: the vaudeville plugin's `uv run ... vaudeville.server`, one `milknado-mcp` uvx per Claude session (15–17 days old), and a `uv run milknado web` started from a Claude shell, so prune never ran and the cache reached 32 GB. Both `clean` and `clean --sync` set `UV_LOCK_TIMEOUT=10` for each cache. `bd_uv_cache_prune` reports a lock timeout as `↷ skipped`, not a failure. `--force` is unsafe: the uvx environments of running servers live in the cache (`archive-v0/`), and the uv docs allow `--force` only when no uv process runs.
- **`bun pm cache rm` needs a `package.json` in the working directory** (bun 1.3.14), although it clears the global cache. `-g` fails too. `bd_bun_cache_rm` runs it from a temporary directory that holds a `{}` stub.
- **systemd user timers need a session.** Without `loginctl enable-linger`, the timer runs only while the user is logged in; `Persistent=true` catches up a missed week.

## Safe uv cache cleanup

`bin-doctor clean` uses the installed global mise pin for uv, not a repository pin or an older binary on `PATH`.
It prunes the existing ordinary and agent caches separately. A busy cache does not prevent work on the other.
An explicit `UV_CACHE_DIR` selects only that directory. A nondefault `XDG_CACHE_HOME` selects only its `uv` directory. Invalid overrides never select a fallback.
An empty or relative `XDG_CACHE_HOME` counts as unset, as it does for uv, so the two default caches apply.[^uv-prune]

Do not use `uv cache prune` to check whether a directory is a cache. It can remove unrelated files even when a regular `.lock` exists.
Reject projects (including `uv.lock` or `setup.py`), linked paths and any top-level symlink. Do not walk links inside package buckets. Outside the two standard locations, require an owned cache under the home directory with a regular lock, the `CACHEDIR.TAG` signature and a versioned uv bucket.
Such a custom root may hold only entries that uv creates: `.lock`, `CACHEDIR.TAG`, `.gitignore`, `.tmp*` entries and owned versioned bucket directories. Any other top-level entry makes `bin-doctor` skip the root, because prune would delete it.
`bd_run_step` fails on any `uv cache` step that `run_steps` does not route to `bd_uv_cache_prune`, so a changed step text cannot run an unchecked prune. Other uv steps, such as the `outdated` report, run as usual.[^uv-prune]

[^uv-prune]: `bin/lib/bin-doctor.sh:395-530`; `bin/lib/managed-uv.sh:1-47`; `tests/bin-doctor.bats:443-800`.

Related: [[operations/brew-machine-prune]] (the macOS prune and the accepted-unmanaged list the allowlist copies), [[operations/mise-manifest-precedence]].

_Source: bin-doctor cleanup tests · Updated: 2026-12-14 · Supersedes: the sync-only lock timeout_
