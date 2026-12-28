# Claude Desktop routing

Use this route in the Code tab of the Claude desktop app when T3 session tools are unavailable.
Desktop starts sessions through its `ccd_session` server, not through a terminal launcher.
Do not use `ccw`, `claude --worktree`, or a nested CLI process as a substitute.
Desktop does not list terminal, T3, or cloud sessions, so a substitute session is invisible in its sidebar.

## Detect

The `ccd_session` server's tools mark a Desktop session.
The host can defer these tools, so load `start_session` before you decide that it is missing.
Read each live schema before the first call, and prefer it when it differs from this page.

## Choose by requested ownership

New work starts a child session, and the current session stays in its checkout.
A `/wt` request, or the user's standing rule to use `/wt`, is the user's request for that child.
Thus, use `initiation:"user_asked"` and do not ask for confirmation.

| Request | Mechanism |
| --- | --- |
| New work, or a task with no stated ownership | `start_session` with `initiation:"user_asked"` |
| Several independent tasks | One `start_session` call for each task |
| Work in another repository | `start_session` with `context:"fresh"`, `cwd`, and `use_worktree:true` |
| Move the current session into a new worktree | `EnterWorktree` with `name` |
| Resume an existing worktree in the current session | `EnterWorktree` with `path` |
| Work that Claude proposes and the user did not request | `start_session` with `initiation:"own_initiative"` |

An `Agent` call with worktree isolation is a sub-agent, not a child session.
The user cannot open or steer it in the sidebar, so do not use it for these requests.
Take `cwd` from `list_start_targets` or from the user's words.

## Choose fresh or fork

Start fresh in most cases.
A fresh child reads only its brief, so a good handoff replaces the conversation.
Use the first row that applies:

| Situation | Start |
| --- | --- |
| A wheypoint or another useful handoff covers this work | Update it with everything decided since, then start fresh from it |
| The task leans on this conversation, and this session is in a worktree | Fork |
| The task leans on this conversation, and this session is in a plain checkout | Create a wheypoint, then start fresh from it |
| All other work | Fresh |

Judge whether a handoff is useful: it must cover this task, and its decisions must still hold.
A task leans on this conversation when the request points to a discussion here that no document holds.
"Try the second approach we discussed" leans on it; "fix the cache bug" does not, even late in a session.
A short discussion still counts, because a summary drops the reasons and the rejected options.
Use `/wheypoint` to create or update a wheypoint; never edit its note by hand.
Put its slug or work id in the brief, and tell the child to resume with `/cheese --continue <slug>`.
Without the wheypoint skill, put the decisions and open questions in the brief.

### Fresh

Pass `context:"fresh"`, `use_worktree:true`, `title`, `prompt`, and `background`.
For dependent work, pass the local branch that holds the commits as `source_branch`.

### Fork

Pass `context:"fork"`, `title`, and `prompt`.
Omit `use_worktree`, `cwd`, `source_branch`, and `branch_name`, because the app refuses a fork that has them.
When the user names a branch, tell the child to rename its own branch.
A fork from a worktree session gets a new worktree at the parent's branch tip.
A fork from a plain checkout shares the project folder, so two sessions can edit the same files.

## Write the brief

The brief states the task, the files or area, and what done looks like.
It also tells the child to do these steps before any edit:

1. Confirm that this session is the `/wt` destination, and do not run `/wt` again for this task.
2. Check the checkout path, branch, `HEAD`, dirty state, and write access.
3. Compare `HEAD` with the requested base commit, and correct a mismatch as described below.
4. Report the results, then continue the task.

Uncommitted changes stay in the parent's checkout.
Name them in the report, and do not commit or stash them.

## Correct the base

The app selects the starting commit, so it can differ from the requested base.
The child moves its own worktree with `git reset --keep <base commit>` when all of these are true:

- The app created the worktree for this task.
- The worktree is clean.
- Every commit on its branch is also on another branch.

Otherwise, the child stops and reports blocked with both commits.
The parent's checkout and branch do not change.

## Move the current session

`EnterWorktree` with `name` fails when the session already runs in a worktree.
`EnterWorktree` with `path` accepts only an existing worktree that `git worktree list` reports.
From a pinned sub-agent, the target must be under `.claude/worktrees/` of the same repository.
The switch moves the session, not its uncommitted changes.

## Model and effort

Set a model or effort only for a fresh start, and only when the user requests it.
A fork uses the parent's model.

## Refused starts

`start_session` refuses all initiation values in scheduled or remotely dispatched sessions.
Under Remote Control, it can refuse `user_asked`; then propose the work with `own_initiative`.
The refusal follows the session's origin, so later typing does not remove it.
If `start_session` refuses every allowed value, report pending with the brief and this operator action.
The operator action is: click **+ New**, turn on **Worktree**, and paste the brief.
Do not retry with another transport.

## Verify the destination

A card or launch receipt is pending, not proof that the destination can edit.
Report pending with a link to the child, and do not poll it.
The app sends a note with the child's report when the child ends its turn.
If the report lacks the verification, request it with the session message tool.
Do not send a review round to a started session; start a new session for new work.

## Example

Request: "/wt fix the cache bug", from the plain checkout `/repo`.

The request does not point to an earlier discussion, so start fresh.
Call `start_session` with `initiation:"user_asked"`, `context:"fresh"`, `use_worktree:true`, a title, the brief, and the background.
Keep the current session in `/repo`.
Report pending until the child confirms its worktree path, branch, base commit, and write access.
