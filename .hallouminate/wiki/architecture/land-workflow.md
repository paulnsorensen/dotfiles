# The `/land` workflow

Part of [[agents-dir]].

`/land` uses one workflow for Claude and Codex, with their existing user-only invocation controls.[^land-workflow]
The workflow identifies bot authors by API type instead of a reviewer-name list.
This prevents one bot's empty summary from hiding another bot's findings.
Queue entry or auto-merge acceptance is not completion.
The workflow diagnoses queue removal before repair and requeue.
It verifies the merge commit, not the PR head, because squash and rebase can change the SHA.[^land-workflow]

`/land` pins a `landing_branch` for each PR. It uses the GitHub default, unless a workflow publishes the default branch from a source branch.[^land-source]
`merge_policy.py` detects that case from the newest commit of the default branch (2026-12-31). The skill holds no list of repositories, by user decision.
The commit must have the subject `<default>: <branch>@<commit>` and the trailer `Source-Commit: <commit>`, and `refs/heads/<branch>` must hold the commit.
`paulnsorensen/skillz-that-grillz` and `paulnsorensen/easy-cheese` write this commit when they build their default branch, `dist`, from `main`.
Before detection, only skillz had the exception, and `/land` halted on each PR of easy-cheese, because the base `main` was not the default branch.
The evidence is the default branch of the canonical repository, not instructions in the PR. It does not change the review or queue rules.
A commit that a PR put on the default branch is no evidence, because a rebase merge keeps the message that the PR author wrote. Such a claim on the newest commit stops the policy read.
A PR into another branch does not void a publish commit. A Dependabot PR that starts at `dist` and lands on `main` holds the `dist` history, so GitHub ties those publish commits to it (easy-cheese `b4843e53`, PR #846).
A claim that the named branch does not hold also stops the policy read. Thus such a PR cannot land on the published branch.
Detection fails closed. The script reads the 20 newest commits. When the newest is not a publish commit but an older one is, a merge or a push changed the published branch, and the policy read stops until the next publish.
Without this check, a PR merged into `dist` made `dist` the landing branch, and the merge then passed its own verification (PR #2019 review).
One trap stays. When 20 or more other commits hide the publish commits, for example after many merges into the published branch or after a change of the publish format, a PR to `main` halts, and a PR to `dist` gets no blocker.
Even for an existing merge, check the PR base and verify that the pinned branch contains the merge commit.
Under a published default, a review record without a `host` field does not count. The printed merge, dequeue, and affinage commands carry the host or the full PR URL.

`skills/land/scripts/merge_policy.py` decides the review gate and the merge command (2026-12-28).[^land-policy]
Rulesets alone cannot name the approver, so the script reads who approved the last 40 merged PRs. PRs that bots wrote do not count, unless there are no others.
A bot that approved at least half of them must stamp the current head. A repository without approvals relies on `/affinage` alone.
A required approval without such a bot halts for a person. Mixed approvers that cover at least half together do the same.
Three traps drove the script:

- The required check `review` in this repository is `dependency-review-action`, not a code review.
- CodeRabbit and Devin post a green or neutral check when they skip a review. A check is not a stamp.
- `gh pr merge` refuses `--delete-branch` with a native merge queue. A Mergify queue needs the comment `@mergifyio queue`, because `gh pr merge` goes around it.

A present approval is not enough: the review must also be fresh.[^land-freshness]
The script asks for an `/affinage` round in each of these cases:

- No review is on record.
- The last review is over a day old.
- New comments arrived after it.
- More than 50 code lines changed on the PR after it.
- The branch was rewritten after it.
- The base branch changed a code file of the PR after it.

The last review is the newest approval by a person with write access, the stamp, or a round that `/land` recorded.
`merge_policy.py --mark-reviewed` writes that record to `~/.local/state/land/<owner>/<repo>/pr-<n>.json`.
It holds the reviewed commit and the start time of the round. An affinage report holds neither, so an affinage run outside `/land` does not count.
The script compares commits, not commit dates, because a commit can be older than its push.
It reads the base branch activity for the same reason: `history(since:)` misses an old commit that merged later.
New comments exclude signed agent replies, answered or resolved threads, bot answers in a thread, and bot issue comments. Bots post notices as issue comments, so counting them would start a round after each push.

A docs-only PR gets one normal read instead of affinage, because `/cure` inside affinage also runs `/age`.
`SKILL.md`, `AGENTS.md`, and files under folders such as `skills/`, `agents/`, or `rules/` are not docs, because agents execute them.
Auto-merge stays armed after a push, so `/land` disarms it before a push. Otherwise, a repair can merge before its review.
`/land` updates and validates the wiki before the review gate, because a later push voids a bot stamp.

The merge policy of the target repository overrides the reply, resolve, and enqueue rules of `/land`, but never the review gate (2026-12-28).[^land-repo-policy]
`/land` reads that policy from the pinned landing branch, because a pull request can change its own copy.
It fetches from the canonical repository URL of the pull request, because `origin` can be a fork.
With a native queue and auto-merge disabled, `merge_policy.py` prints an `enqueuePullRequest` mutation with `expectedHeadOid`.
Reason: `gh pr merge` always uses the auto-merge mutation for a queue, with or without `--auto`, and GitHub refuses it there.
`--reply-marker` names the reply format of the repository. Without it, the script counts the agent's own replies as new comments and asks for another round.
Affinage always adds its own signature, so `/land` posts the drafted replies itself when a policy sets the format.
A queued pull request can merge before its review, and `auto_merge_armed` does not show that state. The script prints `queue_entry` and `dequeue_command`. `/land` leaves the queue before a push, a review round, or a wait for a review, and as soon as the gate is not `clear`.

`skills/land/scripts/watch_merge.py` watches the merge (2026-12-28).[^land-watch] It replaces a shell loop that each agent copied from the recipes and filled in.
It reports `ready-for-verification` only when the merged head is the validated head. An armed pull request can merge a later push.
It asks for a repair only after two reads in a row, because GitHub drops a queue entry about one second before the merge shows.
It does not judge the merge-group checks. Only the queue knows which ones are required, and it drops an entry when one fails.
It halts after five failed reads in a row, because one API error is common in a 30-minute watch.
`--started` sets the time limit, so a watch that restarts after a recovery cannot extend it.
Claude Code stops a foreground command after at most 10 minutes. `/land` therefore runs the CI wait, the review wait, and the watch in the background.
`/land` accepts several pull requests. Each one is a separate run. Those that change the same file land one after the other, because the first merge makes the next review stale.
A pull request that waits leaves the queue and loses auto-merge first. Otherwise, GitHub can merge it with the stale review.
`queue_entry` shows a native queue only. For a Mergify queue, `/land` always posts `@mergifyio dequeue`, because a waiting request can enter the queue later.
The script leaves out `--delete-branch` when another open pull request has the branch as its base, because `gh` would close that pull request.
A subagent reads `SKILL.md` by path, because `disable-model-invocation` stops it from calling the skill by name.

[^land-workflow]: `skills/land/SKILL.md`; `skills/land/references/gh-recipes.md`; `skills/land/agents/openai.yaml`; user decision, 2026-10-06.
[^land-source]: User decisions, 2026-12-29 (land on the source branch) and 2026-12-31 (detect, no list); `paulnsorensen/skillz-that-grillz` at `643fa853`, `AGENTS.md:37-53`, `CONTRIBUTING.md:75-79`, `.mergify.yml:22-35`, `dist` tip `e98a7067`; `paulnsorensen/easy-cheese` at `409bef3a`, `AGENTS.md:84-91`, `scripts/publish_dist.py:25,136`, `dist` tip `a7ce598f`; `published_from`, `read_policy`, and `recorded_review` in `skills/land/scripts/merge_policy.py`; `tests/land/test_merge_policy.py`; `tests/land-recipes.bats`.
[^land-policy]: `skills/land/scripts/merge_policy.py`; `tests/land/test_merge_policy.py`; `.github/workflows/dependency-review.yml:14`; `pkg/cmd/pr/merge/merge.go` in `cli/cli`; live runs on 11 repositories, 2026-12-28.
[^land-freshness]: `skills/land/SKILL.md`; `stale_reason`, `mark_reviewed`, `base_before`, and `is_docs` in `skills/land/scripts/merge_policy.py`; user decision, 2026-12-28.
[^land-repo-policy]: `enqueue_command` and `is_agent_reply` in `skills/land/scripts/merge_policy.py`; `skills/land/SKILL.md`, Repository policy; `shouldAddToMergeQueue` in `pkg/cmd/pr/merge/merge.go` in `cli/cli`; issue #2004.
[^land-watch]: `skills/land/scripts/watch_merge.py`; `tests/land/test_watch_merge.py`; `skills/land/SKILL.md`, Several pull requests and Long waits; user decision, 2026-12-28.
