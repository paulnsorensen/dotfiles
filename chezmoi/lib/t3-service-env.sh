# shellcheck shell=sh
# Merge managed KEY=VALUE lines into the T3 service environment file
# (~/.t3/service.env). Sourced by chezmoi/dot_t3/modify_private_service.env.
#
# T3 also writes this file (`t3 up --lan` sets T3CODE_LAN), and the operator
# can add secrets to it. The merge therefore changes only the managed keys and
# keeps every other line in place.

# t3_service_env_merge MANAGED
# Read the live file on stdin. MANAGED holds one KEY=VALUE line per managed
# key. Print the live lines with each managed key set to its managed value at
# its first position, later duplicates removed, and missing managed keys
# appended in MANAGED order.
t3_service_env_merge() {
    T3_MANAGED_ENV=$1 awk '
        BEGIN {
            n = split(ENVIRON["T3_MANAGED_ENV"], lines, "\n")
            for (i = 1; i <= n; i++) {
                if (lines[i] == "") continue
                k = lines[i]
                sub(/=.*/, "", k)
                want[k] = lines[i]
                order[++m] = k
            }
        }
        $0 ~ /^[A-Za-z_][A-Za-z0-9_]*=/ {
            k = $0
            sub(/=.*/, "", k)
            if (k in want) {
                if (!(k in done)) print want[k]
                done[k] = 1
                next
            }
        }
        { print }
        END {
            for (i = 1; i <= m; i++)
                if (!(order[i] in done)) print want[order[i]]
        }
    '
}
