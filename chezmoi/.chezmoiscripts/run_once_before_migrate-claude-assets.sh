#!/bin/bash
# Back up Claude settings before the first authoritative apply.
# Remove legacy installer manifests and links into the checkout before
# chezmoi manages the asset directories with exact_. Never follow those
# links or touch Claude's plugin directories.

set -euo pipefail

ts=$(date +%Y%m%d-%H%M%S)

for f in "$HOME/.claude/settings.json" "$HOME/.claude.json"; do
    if [[ -f "$f" ]]; then
        cp "$f" "$f.pre-chezmoi-authoritative.$ts.bak"
        echo "  Backed up $f -> $f.pre-chezmoi-authoritative.$ts.bak"
    fi
done

# Legacy per-dir asset-installer manifests (retired install-claude-assets.sh).
for d in commands hooks reference workflows; do
    m="$HOME/.claude/$d/.dotfiles-managed-claude-assets"
    if [[ ! -L "$HOME/.claude/$d" && -e "$m" ]]; then
        rm -f "$m"
        echo "  Removed legacy claude-assets manifest: ~/.claude/$d"
    fi
done

for item in hooks reference agents mcp; do
    if [[ -L "$HOME/.claude/$item" ]]; then
        rm "$HOME/.claude/$item"
        echo "  Unlinked legacy write-through symlink: ~/.claude/$item"
    fi
done
