# T3 server settings in the registry

`chezmoi/.chezmoidata/t3.yaml` owns the T3 server-behavior keys in `~/.t3/userdata/settings.json`.
The decisions date from 2026-11-29, against T3 0.1.13 on the Mac and crabbot.
The launch arguments and the guard mechanics are in [[architecture/t3-code-launch]].

## Ownership model

- **Sparse, per environment.** Each T3 server keeps its own `settings.json`.
  T3 strips values equal to its defaults, so the registry pins only values that differ.
  A pinned default churns: T3 deletes it, and chezmoi writes it back.[^sparse]
- **Every OS.** The registry pins `defaultRuntimeMode: auto`, `defaultAutoPull`, and `sidebarAutoSettleOnMerge: false`.
  It pins idle compaction with `idleCompaction` and `compactIdleThreads`, because T3 writes both keys.
  It pins five `storageCleanup` leaves.
  `worktreeKeepWhen`, `worktreeAfterDays`, and `worktreeOnMerge` stay T3-owned (`lib/t3-settings-ignore.txt`).
- **Client settings** (the local storage of the desktop app) stay out of scope.
  In T3 0.1.15, `githubStarPromptDismissed` mirrors a client preference and `providerDisplayNamesMigrated` records a one-time provider rename.
  Both keys stay T3-owned. The guard preserves them without a warning and still reports new unknown keys.
- **Local privacy.** The `private_userdata` source makes `~/.t3/userdata` owner-only (0700) on fresh and existing installations. This prevents other accounts from reading the databases through a traversable home directory. The directory is not `exact_`, so runtime data remains in place.

## OS split

`t3.settings_by_os.<os>` merges over `t3.settings`.
A `null` value deletes the key from the live file, so T3 applies its default.

- The shared settings pin `workflowsEnabled: true`, so macOS and Linux can run workflows without a manual Labs change. Sync restores the pin if the UI turns it off.
- Linux (crabbot, headless) pins `backgroundActivityProfile` and `backgroundActivity` to `performance`.
  It pins `automaticGitFetchInterval` to 15000 and `providerHealthRefreshInterval` to 60000.
- macOS sets the same four background keys to `null` and gets the `balanced` defaults.
- Each OS entry must name the same top-level keys.
  A key that one OS pins and another OS omits stays in the live file, and each sync warns.[^overlay]
- Use `null` only for a top-level key.
  `delpaths` fails on a nested path when the live parent is not an object.

## Models

- **Fallback model.** `fallbackModelSelection` equals `defaultModelSelection`.
  It gives no cross-provider failover.
- **Favorites.** The registry pins the newest frontier models as `{provider, model}` entries.
  The families are Claude opus, fable, sonnet, and haiku; Codex sol, terra, luna, and astra; and Antigravity `gemini-4-neon`.
  The registry list replaces the live list.
  A model that is not in the registry leaves the T3 favorites at the next sync.
  Check the live provider catalogs when a new model ships and replace the old favorite in its family.
  Model releases do not update the registry automatically. The registry keeps the same list on each machine until the next update.
- **Model source.** Read model IDs from the live provider catalogs, not from `~/.t3/userdata/model-manifest.json`.
  The manifest is a dated subset.
  The first favorites list trusted it and pinned three older Codex models.[^models]
  For Codex, read `~/.codex/models_cache.json` (see the `t3.yaml` header).
  T3 uses the Antigravity base slug; `agy models` adds an effort suffix.

## Memory protection (Linux)

`sync_t3_protect` in `packages/lib-t3-service.sh` runs `t3 service protect --yes`.
It runs when `t3 service status` reports `Memory protection: off`.
The command asks for sudo and also protects SSH and Tailscale.
The protection applies after `t3 service restart`. A failure only warns.
These guards apply:

- **Host slice.** The step skips when the unit runs outside `app.slice`.
  On crabbot, `cluster/oom-protection.sh` in the crabbot repository moves the unit to `agents.slice`.
  That script owns the memory policy of the service there.
  <speculative>The T3 protection covers only the `app.slice` chain, so the status stays off on crabbot.</speculative>[^slice]
- **Once for each T3 version.** `$DOTFILES_STATE_DIR/t3-protect-attempted` records the version of the last attempt.
  Without this file, a status that stays off makes each sync ask for sudo.
- **Terminal.** Without a terminal, the step prints the command and does not run sudo.
  The six-hour `dots-sync.timer` on crabbot has no terminal.

## Rejected: a chezmoi-managed `service.env`

The first version set `T3CODE_TELEMETRY_ENABLED=false` in `~/.t3/service.env`.
The channel was removed before merge, for three reasons:

- The systemd drop-in `telemetry.conf` already sets the key for the same service.
- T3 reads `service.env` with Node `util.parseEnv`.
  A line merge corrupts a quoted multiline value and misses an `export KEY=` line.[^parseenv]
- The operator can keep secrets in that file, and `chezmoi diff` prints the lines near a change.

A `service.env` value overrides the systemd `Environment=` value for the same key.
Keep that file T3-owned and operator-owned.

_Source: T3 0.1.15, `chezmoi/lib/t3-settings-ignore.txt`, and `tests/t3-config.bats` · Updated: 2026-12-11 · Supersedes: app-state warnings for the two verified flags_

[^sparse]: PR #1715 research on T3 0.1.13; live `~/.t3/userdata/settings.json` on crabbot held only non-default values on 2026-11-29. `tests/t3-config.bats` test "t3 server settings are stable and hold no T3 default values" checks the guard fixed point.
[^overlay]: PR #1715 review, 2026-11-29: the guard with `CHEZMOI_OS=darwin` kept a live `workflowsEnabled: true` and printed the unknown-key warning. `tests/t3-config.bats` test "t3 OS overlays name the same top-level keys and null only top-level keys" rejects the drift.
[^models]: `~/.codex/models_cache.json` fetched 2026-11-29 by codex-cli 0.166.0 lists `gpt-6.2-sol`, `gpt-6.2-astra`, and `gpt-6.1-terra`. It gives `gpt-5.6-terra` an `upgrade.model` of `gpt-6.1-terra` and a retirement date of 2026-12-23. The manifest `updatedAt` was 2026-11-20.
[^slice]: crabbot, 2026-11-29: `systemctl --user show t3code.service -p Slice` printed `agents.slice`, from `/etc/systemd/user/t3code.service.d/50-containment.conf`. `t3 service status` printed `Memory protection: off, user.slice grants none`. Source of the drop-in: crabbot `cluster/oom-protection.sh` Tier 6. The `app.slice` claim comes from strings in the T3 0.1.13 binary, not from a `protect` run.
[^parseenv]: 2026-11-29 probe with Node v26.13.1 `util.parseEnv` and the removed `t3_service_env_merge`. The unit has no `EnvironmentFile=`; its `ExecStart` is `t3 __service-launcher`, which reads the file.
