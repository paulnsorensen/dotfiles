# gh recipes for /land

Every command uses `gh` as transport. Replace `{o}/{r}` with the `repo` field that `scripts/merge_policy.py` prints.
`gh repo view` can name a fork instead of the repository of the pull request.
Use the host GitHub primitive when available. Keep JSON extraction in `--jq`.

## Resolve and inventory

```bash
gh pr view <n> -R {o}/{r} --json number,url,state,mergedAt,mergeCommit,isDraft,headRefName,baseRefName,headRefOid,mergeStateStatus,reviewDecision
gh pr view --json number --jq .number
gh pr checkout <n>
```

List the changed files, with the old name of each renamed file. `gh pr view --json files` stops after 100 files.
GitHub lists at most 3,000 files. Treat a pull request with 3,000 or more as one that shares a file with each other one.

```bash
gh api "repos/{o}/{r}/pulls/<n>/files" --paginate --jq '.[] | .filename, (.previous_filename // empty)'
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

Run this in a checkout of the repository. Set `PR_URL` and `LANDING_BRANCH` to the pinned PR URL and `landing_branch`.
Fetch from the canonical repository URL. `origin` can be a fork, and the same repository name can exist on another host.
Exit 1 means that nothing matches. Halt on a higher exit code, because the policy is then unknown.
Read each match with `git show <landing commit>:<path>`.

```bash
# TEST: policy-discovery
PR_URL="${PR_URL:?set the canonical PR URL}"
LANDING_BRANCH="${LANDING_BRANCH:?set the pinned landing_branch}"
git fetch "${PR_URL%/pull/*}" "refs/heads/$LANDING_BRANCH" || exit 2
landing_commit="$(git rev-parse FETCH_HEAD)"
printf 'landing commit: %s\n' "$landing_commit"
git -C "$(git rev-parse --show-toplevel)" grep -liE \
  'merge queue|enqueue|auto-?merge|merge polic|land(ing)? (a|the) (pr|pull request)' "$landing_commit" -- \
  '*AGENTS.md' '*CLAUDE.md' '*CONTRIBUTING.md' '*REVIEW.md' .github docs
```

Also read the root `AGENTS.md`, `CLAUDE.md`, and `CONTRIBUTING.md`, and each merge document that they name.

## Conditional review

Read CodeRabbit signals only when CodeRabbit participates. Its `Review rate limited` check is not a review.
A paused or rate-limited CodeRabbit may need a request. No other bot has a universal review command.

```bash
gh api "repos/{o}/{r}/commits/<sha>/check-runs" --jq '.check_runs[] | {name, status, conclusion}'
gh pr comment <n> -R {o}/{r} --body "@coderabbitai review"
gh pr comment <n> -R {o}/{r} --body "@coderabbitai full review"
gh pr comment <n> -R {o}/{r} --body "@coderabbitai rate limit"
```

CodeRabbit signals in its newest comment: `rate limit` means wait; `paused`, `Review skipped`, or `auto-pause` means request a review.
Parse `([0-9]+) minutes?` and `([0-9]+) seconds?` for the wait. If absent, use five minutes; cap at 60 minutes.
Set `REQUESTED_AT` just before posting. Wait for a review on the validated SHA.
Get `WAIT_UNTIL` at the same time with `echo $(($(date +%s) + 1200))`. Use both values again when you start the wait again.
A newer summary is a signal to refetch reviews, not proof of SHA coverage.

```bash
# TEST: review-completion-poll
REQUESTED_AT="${REQUESTED_AT:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
HEAD_SHA="${HEAD_SHA:?set validated head SHA}"
WAIT_UNTIL="${WAIT_UNTIL:?set the end time in epoch seconds}"
while true; do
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
  if (($(date +%s) >= WAIT_UNTIL)); then
    printf '%s\n' 'review timed out or covered another SHA' >&2
    exit 1
  fi
  sleep 30
done
```

## Reply and resolve

§ Feedback and § Repository policy in `SKILL.md` hold the rules. These commands use the default format.

```bash
gh api "repos/{o}/{r}/pulls/<n>/comments/<comment-id>/replies" -f body="Fixed in <sha> — <what>.

agent on behalf of <handle>"
gh api graphql -f query='mutation($id:ID!){ resolveReviewThread(input:{threadId:$id}){ thread{ isResolved } } }' -f id=<thread-id>
```

For an issue comment or a review body, post a linked PR comment:

```bash
# TEST: top-level-reply
SOURCE_URL="${SOURCE_URL:?set the finding URL}"
RESPONSE="${RESPONSE:?set the fix or rejection reason}"
RESPOND_GH_HANDLE="${RESPOND_GH_HANDLE:?set the signer handle}"
gh pr comment <n> -R {o}/{r} --body="Regarding $SOURCE_URL: $RESPONSE.

agent on behalf of $RESPOND_GH_HANDLE"
```

Resolve `<handle>` from `RESPOND_GH_HANDLE`, then `gh api user --jq .login`, then `git config user.name`.

## CI and recovery evidence

`gh pr checks` exits 0 when all checks pass, 1 when one fails, and 8 while one is pending.
It also exits 1 on an API error, or when the head has no checks yet. Read the output before you call it a failure.
Just after a push, wait one minute first.
Get `WAIT_UNTIL` one time for each head with `echo $(($(date +%s) + 3600))`. Use the same value when you start the wait again.

```bash
# TEST: ci-wait
WAIT_UNTIL="${WAIT_UNTIL:?set the end time in epoch seconds}"
while true; do
  checks="$(gh pr checks <n> -R {o}/{r} 2>&1)"
  code=$? # zsh reserves the name `status`.
  if ((code != 8)); then
    printf '%s\n' "$checks"
    exit "$code"
  fi
  if (($(date +%s) >= WAIT_UNTIL)); then
    printf '%s\n' "$checks" 'checks are still pending at the time limit' >&2
    exit 8
  fi
  sleep 30
done
```

```bash
gh run view <run-id> --log-failed
gh api "repos/{o}/{r}/commits/<queue-head-sha>/check-runs" \
  --jq '.check_runs[] | {name, status, conclusion, details_url}'
gh api "repos/{o}/{r}/issues/<n>/timeline" --paginate \
  -H "Accept: application/vnd.github+json" \
  --jq '.[] | {event, created_at, actor: .actor.login, url}'
```

The last `queue:` line of the watcher holds the queue head SHA. Use it to inspect merge-group checks. Read failed PR and merge-group job logs before repair.
A human removal, policy change, authorization failure, or out-of-scope failure needs the owner.

## Merge and watch

`scripts/merge_policy.py` prints the merge command. First run it again and check the pinned landing branch and all blockers.
Run the printed command, unless the repository policy names its own command. A policy command cannot bypass these checks.
A Mergify comment or a policy command can hold no SHA check, so compare `head` just before you use it.

`watch_command` runs `scripts/watch_merge.py`. Add these options to it.
Get each time with `date -u +%Y-%m-%dT%H:%M:%SZ`.

| Option | Value |
|---|---|
| `--started <time>` | Always. The time just before the first watch. Pass the same time after each recovery. |
| `--queue-entry <id>` | The ID from an `enqueuePullRequest` command or the last `queue:` line. It lets the watcher see a lost entry. |
| `--queued-at <time>` | Mergify only. The time just before the last queue comment. |

The watcher reads GitHub each 30 seconds. The last line of its output is the result.
Exit 2 without a result line means a wrong command line. Correct it; it is not a recovery.

| Result | Exit | Action |
|---|---|---|
| `ready-for-verification:<sha>` | 0 | Verify that the pinned landing branch holds this merge commit. |
| `halt:<reason>` | 1 | Halt with this reason. |
| `recover:<reason>` | 3 | Diagnose the reason from the timeline and the logs. This is not success. |

When the host stops the watcher, start it again with the same `--started` and the entry of its last `queue:` line.
After a requeue, pass the new entry. Do not pass the old entry.
After `halt:merged the unvalidated head`, a push merged without your review. Name both commits to the user.
With `--queued-at`, the newest Mergify status comment names the dequeue reason and the failed checks.

After `halt:merge timed out`, the pull request can still merge. Report its queue or auto-merge state.
An absent queue entry with enabled auto-merge can be a pending entry, so the watcher waits.
Requeue only after a concrete repair and renewed validation.
Count the recovery once against `--rounds`; never retry the same unchanged failure.

## Verify landing-branch inclusion

Do this for an already merged PR too. Set `MERGE_SHA` to `mergeCommit.oid` from the fresh PR read in step 8.
Use the pinned `PR_URL` and `LANDING_BRANCH`. Compare from the merge commit to the landing branch.
A PR head SHA is not a safe ancestry witness for squash or rebase.

```bash
# TEST: base-ancestry
MERGE_SHA="${MERGE_SHA:?set mergeCommit.oid}"
LANDING_BRANCH="${LANDING_BRANCH:?set the pinned landing_branch}"
PR_URL="${PR_URL:?set the canonical PR URL}"
target="${PR_URL#https://}"
repo="${target%/pull/*}"
if ! base="$(gh pr view "$PR_URL" --json baseRefName --jq .baseRefName)"; then
  printf '%s\n' 'API error while checking the PR base' >&2
  exit 1
fi
if [ "$base" != "$LANDING_BRANCH" ]; then
  printf 'PR base is %s; expected %s\n' "$base" "$LANDING_BRANCH" >&2
  exit 1
fi
if ! comparison="$(gh api "repos/${repo#*/}/compare/$MERGE_SHA...$LANDING_BRANCH" --hostname "${repo%%/*}" --jq .status)"; then
  printf '%s\n' 'API error while checking ancestry' >&2
  exit 1
fi
case "$comparison" in
  identical|ahead) printf 'merged into %s\n' "$LANDING_BRANCH" ;;
  *) printf 'merge commit not in %s: %s\n' "$LANDING_BRANCH" "$comparison" >&2; exit 1 ;;
esac
```
