# Binary findings

Read when `bin-doctor` reports a finding, or before you propose an uninstall.

## Install contract

- `chezmoi/dot_config/mise/config.toml` pins every tool that mise can install.
- `packages/packages.yaml` owns the brew, cask, npm, uv, cargo, and gh-extension remainder.
- `packages/bin-doctor.allow` lists the accepted exceptions, each with a reason.

Any other copy of a binary is a finding, even when the right copy wins PATH today.
Edit these files at their source, never the rendered `~/.config/mise/config.toml`.

## Fixes

| Finding | Default fix |
|---|---|
| `shadow` | Keep the copy that the manifest owns and uninstall the others. With no owner, declare one first. |
| `conflict` (brew `rust`) | `brew uninstall rust`. rustup owns the toolchains, and mise has no `rust` entry. |
| `cargo-stray`, `uv-stray`, `npm-stray`, `brew-stray` | Uninstall it if unused. Otherwise declare it: in mise when `mise ls-remote aqua:<owner>/<repo>` lists it, else in `packages.yaml`. |
| `cargo-stale` | Delete the crate's entries from `~/.cargo/.crates.toml` and `~/.cargo/.crates2.json`. `cargo uninstall` refuses with "corrupt metadata". |
| `cargo-untracked` | Delete the file when another manager owns the tool. Otherwise reinstall it through the manifest. |
| `unmanaged` (pipx, go, bun) | Move the tool to mise or uv, then uninstall the old copy. |
| Accepted exception | Add `<kind>:<name>  # reason` to `packages/bin-doctor.allow`. |

## Limits

- Keep brew `mise` and brew `rustup`. They are the bootstrap trust roots.
- Do not run `brew bundle cleanup --force`, `topgrade`, or `uv python uninstall`. They remove or upgrade tools outside the manifests.
- Check `brew leaves` after a brew uninstall, because brew also removes orphaned dependencies.

## Gotchas

- `brew leaves` lists a tap formula by its full name (`owner/tap/name`). Declare the short name.
- A second npm global prefix, such as brew node beside mise node, can hide a stale copy. `bin/lib/npm-nightly.sh` prunes the own-authored nightlies.
- mise keeps an old version while a process still runs it. `mise prune --dry-run` names the pid.
- The weekly cleanup job is `bin-doctor-clean.timer` on Linux (`systemctl --user list-timers`) and `com.dotfiles.bin-doctor-clean` on macOS (`launchctl print gui/$(id -u)/<label>`).
