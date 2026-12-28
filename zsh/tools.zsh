# tools.zsh — zoxide, atuin, yazi integration
# Source order: AFTER fzf.zsh (atuin takes Ctrl+R from fzf)

# Cache `<tool> init` output; regenerate when the tool binary is newer than the cache.
# Keyed on the binary mtime only — changing the init *flags* here won't invalidate a
# cache built with the old flags, so `rm ~/.cache/zsh-init/<tool>.zsh` after editing them.
_init_cache() {
  local bin=$commands[$1] cache=$HOME/.cache/zsh-init/$1.zsh
  shift
  if [[ ! -s $cache || $bin -nt $cache ]]; then
    mkdir -p $HOME/.cache/zsh-init
    # Write-temp + atomic swap: a failed init must not poison (or truncate) a good cache.
    # `>|` overrides noclobber (not set here, but states the overwrite intent explicitly).
    if "$@" >| $cache.tmp; then
      mv $cache.tmp $cache
    else
      rm -f $cache.tmp
    fi
  fi
  [[ -s $cache ]] && source $cache
}

# ─── zoxide (smarter cd with frecency) ──────────────────────────────────────
if command -v zoxide &>/dev/null; then
    _init_cache zoxide zoxide init zsh
fi

# ─── atuin (shell history search) ───────────────────────────────────────────
if command -v atuin &>/dev/null; then
    _init_cache atuin atuin init zsh --disable-up-arrow
fi

# ─── yazi (terminal file manager, cd-on-exit) ──────────────────────────────
if command -v yazi &>/dev/null; then
    y() {
        local tmp
        tmp="$(mktemp "${TMPDIR:-/tmp}/yazi-cwd.XXXXXX")"
        yazi "$@" --cwd-file="$tmp"
        if [[ -f "$tmp" ]]; then
            local cwd
            cwd="$(<"$tmp")"
            rm -f "$tmp"
            [[ -n "$cwd" && "$cwd" != "$PWD" ]] && cd "$cwd"
        fi
    }
fi

# ─── bun (JS/TS runtime) ─────────────────────────────────────────────────
if [[ -d "$HOME/.bun" ]]; then
    export BUN_INSTALL="$HOME/.bun"
    # Append: mise is already active, and its pins must win over `bun add -g`.
    export PATH="$PATH:$BUN_INSTALL/bin"
    [[ -s "$BUN_INSTALL/_bun" ]] && source "$BUN_INSTALL/_bun"
fi

# ─── vaudeville (SLM hook enforcement for Claude Code) ───────────────────
export VAUDEVILLE_DEBUG="${VAUDEVILLE_DEBUG:-0}"

# ─── disk-guard (devbox disk watcher) ────────────────────────────────────
# ensure starts a detached daemon only where no systemd user bus runs the
# bin-doctor timer; check prints nothing below 85% use of /home.
# Linux only: on macOS /home is autofs and ensure does nothing, so the two
# bash startups only added ~170ms to every new shell.
if [[ -o interactive && $DOTFILES_OS == linux ]] && command -v disk-guard >/dev/null 2>&1; then disk-guard ensure; disk-guard check; fi
