#!/usr/bin/env bash
# Greedy longest-processing-time bin packing for splitting the bats suite
# across CI shards. Weights come from tests/shard-weights.tsv; see that
# file's header for what the numbers mean and how stale entries are handled.

# shard_files INDEX TOTAL WEIGHTS_FILE FILE...
# Prints, one per line, the files assigned to shard INDEX (1-based) of
# TOTAL, using descending-weight bin packing (files sorted heaviest first,
# each assigned to the currently lightest bin; ties broken by name then by
# lowest bin index).
shard_files() {
    local index="$1" total="$2" weights_file="$3"
    shift 3

    if ! [[ "$total" =~ ^[0-9]+$ ]] || (( total < 1 )); then
        echo "shard_files: total must be an integer >= 1, got '$total'" >&2
        return 1
    fi
    if ! [[ "$index" =~ ^[0-9]+$ ]] || (( index < 1 || index > total )); then
        echo "shard_files: index must be an integer in 1..$total, got '$index'" >&2
        return 1
    fi

    # Indexed arrays work on the macOS Bash 3.2 shipped with the host.
    local -a weight_names=() all_weights=() pairs=()
    if [[ -f "$weights_file" ]]; then
        local name weight
        while IFS=$'\t' read -r name weight; do
            [[ -z "$name" || "$name" == \#* ]] && continue
            weight_names+=("$name")
            all_weights+=("$weight")
        done < "$weights_file"
    fi

    local median
    median="$(_shard_median ${all_weights[@]+"${all_weights[@]}"})"

    local f base w j
    for f in "$@"; do
        base="${f##*/}"
        w="$median"
        for ((j = 0; j < ${#weight_names[@]}; j++)); do
            if [[ "${weight_names[j]}" == "$base" && -n "${all_weights[j]}" ]]; then
                w="${all_weights[j]}"
            fi
        done
        pairs+=("$w"$'\t'"$f")
    done

    # Keep all bin totals in one awk process. Preserve decimal ties rather
    # than comparing the floating-point residues of different addition orders.
    (( ${#pairs[@]} )) || return 0
    printf '%s\n' "${pairs[@]}" | sort -t $'\t' -k1,1rn -k2,2 |
        awk -F '\t' -v wanted="$index" -v total="$total" '
            {
                target = 1
                for (i = 2; i <= total; i++)
                    if (sum[i] + 0 < sum[target] + 0) target = i
                sum[target] = sprintf("%.10g", sum[target] + $1)
                if (target == wanted) print $2
            }'
}

# _shard_median W...  -> prints the median of the given numeric weights,
# or 0 when none are given.
_shard_median() {
    if (( $# == 0 )); then
        printf '0'
        return
    fi
    printf '%s\n' "$@" | sort -n | awk '
        { a[NR] = $1 }
        END {
            if (NR % 2 == 1) print a[(NR + 1) / 2]
            else print (a[NR / 2] + a[NR / 2 + 1]) / 2
        }'
}
