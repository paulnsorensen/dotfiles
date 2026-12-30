#!/usr/bin/env bash
# Sourced by the policy and verification recipes in Bash or Zsh.

land_find_policy() {
    local url target ssh_url candidate direction landing_commit root
    if [[ -z ${PR_URL:-} || -z ${LANDING_BRANCH:-} ]]; then
        printf '%s\n' 'Set PR_URL and LANDING_BRANCH from the pinned policy' >&2
        return 2
    fi
    url=${PR_URL%/pull/*}
    target=${url#https://}
    ssh_url="git@${target%%/*}:${target#*/}"

    # Retain SSH access for private repositories, but never trust a remote name.
    while read -r _ candidate direction; do
        [[ $direction == '(fetch)' ]] || continue
        case "$candidate" in
            "$ssh_url"|"$ssh_url.git"|"ssh://git@$target"|"ssh://git@$target.git")
                url=$candidate
                break
                ;;
        esac
    done < <(git remote -v)

    git fetch "$url" "refs/heads/$LANDING_BRANCH" || return 2
    landing_commit=$(git rev-parse --verify FETCH_HEAD) || return 2
    root=$(git rev-parse --show-toplevel) || return 2
    printf 'landing commit: %s\n' "$landing_commit"
    git -C "$root" grep -liE \
        'merge queue|enqueue|auto-?merge|merge polic|land(ing)? (a|the) (pr|pull request)' "$landing_commit" -- \
        '*AGENTS.md' '*CLAUDE.md' '*CONTRIBUTING.md' '*REVIEW.md' .github docs
}

land_verify_merge() {
    local target repo base comparison
    : "${PR_URL:?set the canonical PR URL}" "${LANDING_BRANCH:?set the pinned landing_branch}" "${MERGE_SHA:?set mergeCommit.oid}"
    target=${PR_URL#https://}
    repo=${target%/pull/*}
    if ! base=$(gh pr view "$PR_URL" --json baseRefName --jq .baseRefName); then
        printf '%s\n' 'API error while checking the PR base' >&2
        return 1
    fi
    if [[ $base != "$LANDING_BRANCH" ]]; then
        printf 'PR base is %s; expected %s\n' "$base" "$LANDING_BRANCH" >&2
        return 1
    fi
    if ! comparison=$(gh api "repos/${repo#*/}/compare/$MERGE_SHA...$LANDING_BRANCH" --hostname "${repo%%/*}" --jq .status); then
        printf '%s\n' 'API error while checking ancestry' >&2
        return 1
    fi
    case "$comparison" in
        identical|ahead) printf 'merged into %s\n' "$LANDING_BRANCH" ;;
        *) printf 'merge commit not in %s: %s\n' "$LANDING_BRANCH" "$comparison" >&2; return 1 ;;
    esac
}
