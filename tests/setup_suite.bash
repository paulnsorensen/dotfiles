#!/usr/bin/env bash
# Bats sources this once before it starts the file and test workers.
setup_suite() {
    # Bats owns this directory. A different run cannot reap our test homes.
    export TMPDIR="$BATS_SUITE_TMPDIR"

    # Resolve the shim before tests change HOME and MISE_DATA_DIR. Expose
    # only chezmoi, not every executable next to it.
    local shim real
    shim="$(command -v chezmoi 2>/dev/null || true)"
    if [[ "$shim" == */mise/shims/* ]] &&
        real="$("$(readlink -f "$shim")" which chezmoi 2>/dev/null)" && [[ -x "$real" ]]; then
        mkdir "$BATS_SUITE_TMPDIR/bin"
        ln -s "$real" "$BATS_SUITE_TMPDIR/bin/chezmoi"
        export PATH="$BATS_SUITE_TMPDIR/bin:$PATH"
    fi
}
