# gh recipes for /land

Every command uses `gh` as transport. Replace `{o}/{r}` with the `repo` field that `scripts/merge_policy.py` prints.
`gh repo view` can name a fork instead of the repository of the pull request.
Use the host GitHub primitive when available. Keep JSON extraction in `--jq`.

## Resolve and inventory

```bash
gh pr view <n> --json number,url,state,mergedAt,mergeCommit,isDraft,headRefName,baseRefName,headRefOid,mergeStateStatus,reviewDecision
gh pr view --json number --jq .number
gh pr checkout <n>
```

Fetch complete bodies and every page, from people and bots. `type` names a bot; some integrations expose only a `[bot]` login.
`association` of `OWNER`, `MEMBER`, or `COLLABORATOR` means a trusted author.
Do not let a CodeRabbit zero-comment summary suppress another bot's findings.

```bash
# TEST: feedback-inventory
if ! issue_comments="$(gh api "repos/{o}/{r}/issues/<n>/comments" --paginate \
    --jq '.[] | {id, updated_at, html_url, login: .user.login, type: .user.type, association: .author_association, body}')"; then
  printf '%s\n' 'API error while fetching issue comments' >&2
  exit 1
fi
if ! reviews="$(gh api "repos/{o}/{r}/pulls/<n>/reviews" --paginate \
    --jq '.[] | {id, submitted_at, commit_id, html_url, login: .user.login, type: .user.type, association: .author_association, body}')"; then
  printf '%s\n' 'API error while fetching reviews' >&2
  exit 1
fi
printf '%s\n' "$issue_comments" "$reviews"
```

GraphQL threads can contain comments from several authors. Inspect every comment, not only the first author.
`gh api graphql --paginate` follows `pageInfo.endCursor` through all threads. Keep the comments of people and bots.

```bash
# TEST: review-thread-pagination
thread_query='query($o:String!,$r:String!,$n:Int!,$endCursor:String){ repository(owner:$o,name:$r){ pullRequest(number:$n){ reviewThreads(first:100,after:$endCursor){ nodes{ id isResolved isOutdated path line comments(first:100){ nodes{ id databaseId url updatedAt author{ __typename login } body } pageInfo{ hasNextPage endCursor } } } pageInfo{ hasNextPage endCursor } } } } }'
if ! gh api graphql --paginate -f query="$thread_query" -f o={o} -f r={r} -F n=<n> \
    --jq '.data.repository.pullRequest.reviewThreads.nodes[]'; then
  printf '%s\n' 'API error while fetching review threads' >&2
  exit 1
fi
```

For a thread whose comments have `hasNextPage == true`, fetch its remaining comments before triage.
Repeat for every such thread. Never treat the first 100 comments as the full thread.

```bash
thread_comments='query($id:ID!,$endCursor:String){ node(id:$id){ ... on PullRequestReviewThread { comments(first:100,after:$endCursor){ nodes{ id databaseId url updatedAt author{ __typename login } body } pageInfo{ hasNextPage endCursor } } } } }'
gh api graphql --paginate -f query="$thread_comments" -f id=<thread-id> \
  --jq '.data.node.comments.nodes[]'
```

Skip outdated threads by default, but record their IDs. Include them with `--include-outdated`.
Record source ID, body, updated time, and disposition. Check existing agent replies before posting.
Notices and duplicates need a recorded reason, not another PR comment.

## Find the repository policy

Run this in a checkout of the repository. Read the base branch, because a pull request can change its own copy.
`origin` can be a fork, so the recipe reads the repository of the pull request.
Exit 1 means that nothing matches. Halt on a higher exit code, because the policy is then unknown.
Read each match with `git show <base commit>:<path>`.

```bash
# TEST: policy-discovery
remote="$(git remote -v | grep -iE '[/:]{o}/{r}(\.git)?[[:space:]]+\(fetch\)' | cut -f1 | head -1)"
git fetch "${remote:-https://github.com/{o}/{r}}" 'refs/heads/<base>' || exit 2
base_commit="$(git rev-parse FETCH_HEAD)"
printf 'base commit: %s\n' "$base_commit"
git -C "$(git rev-parse --show-toplevel)" grep -liE \
  'merge queue|enqueue|auto-?merge|merge polic|land(ing)? (a|the) (pr|pull request)' "$base_commit" -- \
  '*AGENTS.md' '*CLAUDE.md' '*CONTRIBUTING.md' '*REVIEW.md' .github docs
```

Also read the root `AGENTS.md`, `CLAUDE.md`, and `CONTRIBUTING.md`, and each merge document that they name.

## Conditional review

Read CodeRabbit signals only when CodeRabbit participates. Its `Review rate limited` check is not a review.
A paused or rate-limited CodeRabbit may need a request. No other bot has a universal review command.

```bash
gh api "repos/{o}/{r}/commits/<sha>/check-runs" --jq '.check_runs[] | {name, status, conclusion}'
gh pr comment <n> --body "@coderabbitai review"
gh pr comment <n> --body "@coderabbitai full review"
gh pr comment <n> --body "@coderabbitai rate limit"
```

CodeRabbit signals in its newest comment: `rate limit` means wait; `paused`, `Review skipped`, or `auto-pause` means request a review.
Parse `([0-9]+) minutes?` and `([0-9]+) seconds?` for the wait. If absent, use five minutes; cap at 60 minutes.
Set `REQUESTED_AT` just before posting. Wait for a review on the validated SHA.
A newer summary is a signal to refetch reviews, not proof of SHA coverage.

```bash
# TEST: review-completion-poll
REQUESTED_AT="${REQUESTED_AT:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
HEAD_SHA="${HEAD_SHA:?set validated head SHA}"
for ((poll=1; poll<=40; poll++)); do
  if ! reviews="$(gh api "repos/{o}/{r}/pulls/<n>/reviews" --paginate \
      --jq '.[] | select(.user.type=="Bot" or (.user.login | endswith("[bot]"))) | select(.user.login=="coderabbitai[bot]") | "\(.submitted_at) \(.commit_id)"')"; then
    printf '%s\n' 'API error while polling reviews' >&2
    exit 1
  fi
  while read -r submitted_at reviewed_sha; do
    if [[ "$submitted_at" > "$REQUESTED_AT" && "$reviewed_sha" == "$HEAD_SHA" ]]; then
      printf '%s\n' 'review completed for validated head'
      exit 0
    fi
  done <<< "$reviews"
  if (( poll == 40 )); then
    printf '%s\n' 'review timed out or covered another SHA' >&2
    exit 1
  fi
  sleep 30
done
```

## Reply and resolve

These are the default formats. A repository policy can replace them; see § Repository policy in `SKILL.md`.
Reply to actionable inline findings in the thread. Use a linked PR comment for issue comments or review bodies.
Both accepted and rejected findings get a response. By default, resolve only accepted, fixed threads.

```bash
gh api "repos/{o}/{r}/pulls/<n>/comments/<comment-id>/replies" -f body="Fixed in <sha> — <what>.

agent on behalf of <handle>"
gh pr comment <n> --body="Regarding <source-url>: Not applied — <reason>.

agent on behalf of <handle>"
gh api graphql -f query='mutation($id:ID!){ resolveReviewThread(input:{threadId:$id}){ thread{ isResolved } } }' -f id=<thread-id>
```

Use the same linked PR-comment form for accepted and rejected non-thread findings.

```bash
# TEST: top-level-reply
SOURCE_URL="${SOURCE_URL:?set the finding URL}"
RESPONSE="${RESPONSE:?set the fix or rejection reason}"
RESPOND_GH_HANDLE="${RESPOND_GH_HANDLE:?set the signer handle}"
gh pr comment <n> --body="Regarding $SOURCE_URL: $RESPONSE.

agent on behalf of $RESPOND_GH_HANDLE"
```

Resolve `<handle>` from `RESPOND_GH_HANDLE`, then `gh api user --jq .login`, then `git config user.name`.

## CI and recovery evidence

```bash
gh pr checks <n> --watch --fail-fast
gh pr checks <n> --json name,bucket,link
gh run view <run-id> --log-failed
gh api "repos/{o}/{r}/commits/<queue-head-sha>/check-runs" \
  --jq '.check_runs[] | {name, status, conclusion, details_url}'
gh api "repos/{o}/{r}/issues/<n>/timeline" --paginate \
  -H "Accept: application/vnd.github+json" \
  --jq '.[] | {event, created_at, actor: .actor.login, url}'
```

Use the saved queue head SHA to inspect merge-group checks. Read failed PR and merge-group job logs before repair.
A human removal, policy change, authorization failure, or out-of-scope failure needs the owner.

## Merge and watch

`scripts/merge_policy.py` prints the merge command. Run it as printed, unless the repository policy names its own command.
A Mergify comment or a command of the policy can hold no SHA check, so compare `head` just before you use it.
Set `QUEUED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)` just before that comment. Set it again before each requeue.
With a queue and no auto-merge, the command is an `enqueuePullRequest` mutation that prints the queue entry ID.
Save that ID as `SAVED_QUEUE_ID` before the first watch, so that the watcher sees a lost entry.

The watcher emits one of `ready-for-main-verification`, `recover:<reason>`, or `halt:<reason>`.
Exit 2 means recovery, not success. Set `WATCH_DEADLINE=$(($(date +%s)+1800))` once before the first watch.
Carry that value through recovery; a missing value halts rather than starting another window.
Save `SAVED_QUEUE_ID` with `SAVED_QUEUE_HEAD`. Reuse a head SHA only for the same queue entry.
Clear both only after a verified requeue. An entry without a head SHA stays pending under the original deadline.
With `QUEUED_AT`, the watcher reads the newest Mergify status comment instead of auto-merge.
That comment names the dequeue reason and the failed checks.

```bash
# TEST: merge-watcher
HEAD_SHA="${HEAD_SHA:?set validated head SHA}"
WATCH_DEADLINE="${WATCH_DEADLINE:?set original watch deadline}"
watch_query='query($o:String!,$r:String!,$n:Int!){ repository(owner:$o,name:$r){ autoMergeAllowed pullRequest(number:$n){ state mergedAt mergeCommit{oid} baseRefName headRefOid mergeStateStatus autoMergeRequest{enabledAt} mergeQueueEntry{ id state enqueuedAt headCommit{oid} } } } }'
for ((poll=1; poll<=60; poll++)); do
  if (( $(date +%s) >= WATCH_DEADLINE )); then
    printf '%s\n' 'halt:merge timed out' >&2
    exit 1
  fi
  if ! snapshot="$(gh api graphql -f query="$watch_query" -f o={o} -f r={r} -F n=<n> \
      --jq '.data.repository | .autoMergeAllowed as $allowed | .pullRequest | [.state, (.mergedAt//"-"), (.mergeCommit.oid//"-"), .baseRefName, .headRefOid, .mergeStateStatus, (if .autoMergeRequest then "enabled" elif $allowed then "disabled" else "unavailable" end), (.mergeQueueEntry.id//"-"), (.mergeQueueEntry.headCommit.oid//"-")] | join("|")')"; then
    printf '%s\n' 'halt:API error while polling merge state' >&2
    exit 1
  fi
  IFS='|' read -r state merged_at merge_sha base head merge_status auto queue_id queue_head <<< "$snapshot"
  if [[ -z "$state" || -z "$base" || -z "$head" || -z "$merge_status" || -z "$auto" || -z "$queue_id" || -z "$queue_head" ]]; then
    printf '%s\n' 'halt:malformed PR snapshot' >&2
    exit 1
  fi
  if [[ "$base" != main ]]; then
    printf '%s\n' 'halt:base changed; ask before retargeting' >&2
    exit 1
  fi
  if [[ "$state" == MERGED ]]; then
    if [[ "$merged_at" == - || "$merge_sha" == - ]]; then
      printf '%s\n' 'halt:merge metadata incomplete' >&2
      exit 1
    fi
    printf 'ready-for-main-verification:%s\n' "$merge_sha"
    exit 0
  fi
  if [[ "$state" == CLOSED ]]; then
    printf '%s\n' 'halt:pull request closed without merge' >&2
    exit 1
  fi
  if [[ "$head" != "$HEAD_SHA" ]]; then
    printf '%s\n' 'recover:head changed; revalidate bots and CI' >&2
    exit 2
  fi
  if [[ "$merge_status" == DIRTY ]]; then
    printf '%s\n' 'recover:merge conflicts' >&2
    exit 2
  fi
  if [[ "$queue_id" != - ]]; then
    if [[ "${SAVED_QUEUE_ID:-}" != "$queue_id" ]]; then
      SAVED_QUEUE_ID="$queue_id"
      unset SAVED_QUEUE_HEAD
    fi
    if [[ "$queue_head" != - ]]; then
      SAVED_QUEUE_HEAD="$queue_head"
    elif [[ -n "${SAVED_QUEUE_HEAD:-}" ]]; then
      queue_head="$SAVED_QUEUE_HEAD"
    fi
    if [[ "$queue_head" != - ]]; then
      if ! failed="$(gh api "repos/{o}/{r}/commits/$queue_head/check-runs" --paginate \
          --jq '.check_runs[] | select(.conclusion=="failure" or .conclusion=="timed_out" or .conclusion=="cancelled") | .id')"; then
        printf '%s\n' 'halt:API error while checking merge group' >&2
        exit 1
      fi
      if [[ -n "$failed" ]]; then
        printf 'recover:merge-group checks failed on %s\n' "$queue_head" >&2
        exit 2
      fi
    fi
  elif [[ -n "${SAVED_QUEUE_ID:-}" ]]; then
    printf 'recover:queue entry disappeared from %s\n' "${SAVED_QUEUE_HEAD:-$SAVED_QUEUE_ID}" >&2
    exit 2
  elif [[ -n "${QUEUED_AT:-}" ]]; then
    # Mergify edits its status comment in place. The last line is the newest.
    export QUEUED_AT
    if ! mergify="$(gh api "repos/{o}/{r}/issues/<n>/comments?since=$QUEUED_AT" --paginate \
        --jq '.[] | select(.user.login=="mergify[bot]" and .created_at>=env.QUEUED_AT) | .body | select(contains("Mergify Payload")) | capture("\"state\": \"(?<s>[a-z_]+)\"").s')"; then
      printf '%s\n' 'halt:API error while reading the Mergify queue' >&2
      exit 1
    fi
    if [[ "${mergify##*$'\n'}" == dequeued ]]; then
      printf '%s\n' 'recover:Mergify dequeued the pull request' >&2
      exit 2
    fi
  elif [[ "$auto" == disabled ]]; then
    printf '%s\n' 'recover:auto-merge disabled' >&2
    exit 2
  fi
  if (( poll == 60 )); then
    printf '%s\n' 'halt:merge timed out' >&2
    exit 1
  fi
  sleep 30
done
```

Pending `BLOCKED` with active auto-merge or queue membership waits. An absent queue entry with enabled auto-merge can be pending entry.
In a repository that never allows auto-merge, a missing queue entry waits, unless `SAVED_QUEUE_ID` names a lost one.
Diagnose each `recover` result from timeline and logs. Requeue only after a concrete repair and renewed validation.
Count the recovery once against `--rounds`; never retry the same unchanged failure.

## Verify main inclusion

Do this for an already merged PR too. A PR head SHA is not a safe ancestry witness for squash or rebase.
Use the merge commit as the base and refreshed main as the head. `identical` or `ahead` proves ancestry.

```bash
# TEST: main-ancestry
MERGE_SHA="${MERGE_SHA:?set mergeCommit.oid}"
if ! comparison="$(gh api "repos/{o}/{r}/compare/$MERGE_SHA...main" --jq .status)"; then
  printf '%s\n' 'API error while checking main ancestry' >&2
  exit 1
fi
case "$comparison" in
  identical|ahead) printf '%s\n' 'merged into main' ;;
  *) printf 'merge commit not in main: %s\n' "$comparison" >&2; exit 1 ;;
esac
```
