#!/bin/bash
# SHA-256 digests from the publishers' release asset metadata. Update with pins.
pinned_asset_sha256() {
    case "$1/$2" in
        v19.5.1/omp-darwin-arm64)      printf '%s\n' 1aed978fbff8fe8e735f0be59574be14ed9731037dfce09c16c9470ca974401f ;;
        v19.5.1/omp-darwin-x64)        printf '%s\n' 8e1867dadaf86c2249ef1cf42455726f505d9208ca051396da17418013ac4298 ;;
        v19.5.1/omp-linux-arm64)       printf '%s\n' 0ef2dd64f3e450be8bd8afaec574779296d7c38abff2cb43c393d434d6332dda ;;
        v19.5.1/omp-linux-musl-arm64)  printf '%s\n' 43e52750f87a877a10b1de1a61e0c4ac4654caa643bd23be5d30e717b764bfca ;;
        v19.5.1/omp-linux-musl-x64)    printf '%s\n' eedf4e827fe7baaecb1e7f06445b6ed2a02f0269fdbbd04d721542dd528443e1 ;;
        v19.5.1/omp-linux-x64)         printf '%s\n' c87d455208e2bb0787f5ede29384272aff0b1be833fe303cc53c0d494a893148 ;;
        v4.54.3/yq_linux_amd64)        printf '%s\n' 129534601871538efe0ba4c5e62a34fb1d5f469bcb975c4fddeb467d82974973 ;;
        v4.54.3/yq_linux_arm64)        printf '%s\n' 89f69310b61b68d1245065a1241d1fc843f7a36cd6103ffd77ad987613bd1b67 ;;
        *) return 1 ;;
    esac
}

verify_sha256_file() {
    local file="$1" expected="$2" actual
    [[ "$expected" =~ ^[a-f0-9]{64}$ ]] || return 1
    [[ -f "$file" ]] || return 1
    if command -v sha256sum >/dev/null 2>&1; then
        actual="$(sha256sum "$file")" || return 1
    elif command -v shasum >/dev/null 2>&1; then
        actual="$(shasum -a 256 "$file")" || return 1
    else
        return 1
    fi
    [[ "${actual%% *}" == "$expected" ]]
}
