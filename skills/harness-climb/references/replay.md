# Replay round

A replay round runs short synthetic tasks in fresh headless Claude Code sessions. Each task runs with the current harness (base arm) and with one change (candidate arm). The runner decides with a rule that the spec fixes before the first model call.

## When to use it

- A session finding blames a `global-doc`, `preamble`, or `agent-def` text, and a short task can show the failure.
- You must choose between two wordings before a proposal.

## When not to use it

- A `skill` edit: use `/skillz autoimprove`.
- A claim that a Bats test or a unit test can prove: write the test. It needs no model trial.
- A hook change: this runner has no hook lever.
- A claim about long sessions or about Codex: the tasks are short, and the runner drives Claude Code only.

## Round directory

One directory holds `round.json` and every task file. The freeze hash covers each file in it (at most 50), so keep fixtures generated, not stored. `replay/shell-read/` is the example.

| Spec key | Meaning |
|---|---|
| `id` | Name of the round. The freeze file is `.harness-climb/<thread>/replay/<id>.json`. |
| `claim`, `component` | What the round tests, and the blamed component. |
| `model`, `effort` | Both arms use them. Do not score behavior on Haiku. |
| `repeats` | Paired repeats of each task. `baseline_repeats` defaults to it. |
| `budget_usd` | Total cap. `per_run_budget_usd` (default 0.5) caps one session. |
| `wall_seconds` | Kill time of one session (default 240). |
| `mcp_servers` | Names of the live MCP servers to load. Name them. Without this key, the round loads every live server, and one failed or signed-out server voids it. |
| `disallowed_tools` | Tools that both arms cannot use. |
| `seed`, `cwd` | Default seed command and work directory of a task. |
| `tasks` | Each task has `id`, `family`, `prompt`, `grader`, `reference`. |
| `arms` | `base` and `candidate`, on the same lever. |
| `metric` | `hook-block-free` or `answer-correct`. |
| `rule` | `min_families_improved`, `worse_margin`, `guard_margin`, `ceiling` (default 0.9), `revisit_days` (default 90). |

An unknown key is an error. So is a number outside its range:

- `budget_usd` and `per_run_budget_usd`: above 0, at most 10000.
- `wall_seconds`: above 0, at most 86400.
- `worse_margin`, `guard_margin`, `ceiling`: from 0 to 1.
- `revisit_days`: a whole number from 1 to 3650.
- `min_families_improved`: at most the number of task families.

## Seed and grader contract

The seed command runs in the round directory before each trial. It builds the task files below `$REPLAY_FIXTURE` (the session work tree) and `$REPLAY_SCRATCH` (a directory below the harness scratch root). It must make the `cwd` of the task. In a prompt, `{fixture}` and `{scratch}` give these two paths.

The grader gets the final answer on stdin and the same two variables. The answer is the text of every turn of the session, in order.

| Grader result | Meaning |
|---|---|
| Exit 0 | The answer is correct. |
| Exit 1 | The answer is wrong. |
| Another exit, a timeout, a launch failure, or exit 1 with a Python traceback on stderr | A grader error. It judges no answer. |

Before any model call, the runner checks each task: the untouched seed with an empty answer must be wrong, and the `reference` answer must be correct. Otherwise the round is refused with `grader-proof`. The problem of a task is `seed-failed`, `cwd-missing`, `seed-passes`, `reference-fails`, or `grader-error`. A seed or grader must not write in the round directory: a change during this check refuses the round with `round-changed`.

## Arms

| Lever | Effect |
|---|---|
| `append` | The text goes to the end of the system prompt. A base arm with no text gets neutral text of similar length. |
| `global-doc` | A copy of the global instruction file loads from an added directory, and the live file is excluded. |
| `preamble` | The launcher builds the system prompt file from a copy of the preamble. |
| `agent-def` | A copy of the named agent definition replaces it for the session. The arm needs `name`. |

An arm has `text` or `file` (a path to a frozen file of the round directory). `op` is `add` (default, append to the live text) or `replace`. A base arm with no text runs the live text unchanged. The runner reads each effective arm text and the commit once, before the first session.

## Order of work

1. Leak check: the denylist runs over the spec and the task files. Text that is already on `main` cannot leak and is skipped.
2. Grader proof.
3. Freeze: the first run stores the hash. A later run with changed inputs is refused with `freeze-mismatch`. To change a frozen round, give it a new `id`.
4. Base arm. The round ends as `inconclusive` (`layers-differ`) when the base trials loaded broken or different layers. It ends as `saturated` when the mean base rate meets the ceiling. It ends as `not-reproduced` when fewer than `min_families_improved` families show the failure. It ends as `inconclusive` (`lost-trials`) when the families with lost trials could still make that number.
5. Both arms, interleaved in an order that the freeze hash seeds. At most 4 sessions run at once.
6. Decision by task family, then one record line.

## Trial end states

| `end` | Meaning | Complete |
|---|---|---|
| `success` | The session ended and the grader judged the answer. | Yes |
| `api-error` | The result is `success`, but it reports an error or the process exit is not 0. | No |
| `killed` | The session passed `wall_seconds`. It gets SIGTERM, then SIGKILL after 5 seconds. | No |
| `seed-failed`, `launch-failed` | The trial could not start or could not be read. | No |
| `grader-error` | The grader could not judge the answer. The guard does not count the trial. | No |
| `unrun` | The budget cap stopped the trial before it started. | No |
| Another value | The result subtype of the session, such as `error_max_turns`. | No |

A lost trial is a started trial that is not complete. It scores 0 in the family rate, so a text that makes sessions hang cannot win. One failed trial never discards the round.

## Findings

The first matching row applies.

| Finding | Cause |
|---|---|
| `unrun` | The budget cap left trials unrun. No family is compared. Exit 1. |
| `inconclusive` (`round-changed`) | A file of the round directory changed during the trials. |
| `inconclusive` (`layers-differ`) | The trials loaded different layers, an MCP server failed or needs a sign-in, or a complete trial reports no version. After the base arm, no candidate session ran. |
| `saturated`, `not-reproduced` | The base arm ended the round. No candidate session ran. |
| `inconclusive` (`lost-trials`) | After the base arm: the families with lost trials could still show the failure. After both arms: an `adopt` does not hold if each lost base trial had passed, or a `reject` does not hold if each lost candidate trial had passed, with the grader errors of the other arm as wrong answers. |
| `adopt` | Enough families improved, none is worse beyond `worse_margin`, and correct answers did not fall beyond `guard_margin`. |
| `reject` | Correct answers fell beyond the margin, or enough families are worse and none improved. |
| `inconclusive` | No detected difference, or a mixed result. |

No detected difference is `inconclusive`, never proof that two texts are equal.

## Record

Each line of `replay.jsonl` holds: `claim`, `component`, `base` and `candidate` (lever and text hash), `commit`, `freeze_hash`, `harness_version`, `model`, `effort`, `layers` (what the sessions loaded; `mcp_failed` names the failed servers), `families`, `trials` (all of them, also lost and unrun ones), `cost_usd`, `measured` (rates per family, `lost` trial counts per phase arm and family, and guard counts), `decision` (finding, reason, rule), `scope`, and `revisit`. The measured numbers stay apart from the decision, so a later reader can apply another rule.

A killed or unpriced session costs its full per-run budget. A session starts only when the cap still covers every running session at that price.

## Limits

- One model, one harness, one effort level. A finding does not transfer.
- The finding expires when the model changes, when the harness minor version changes, when the base rate reaches the ceiling, or at the `revisit` date.
- Short one-shot tasks do not show behavior late in a long session.
- Few repeats give a coarse rate. The family rule guards against one easy task, not against chance.
- Appended text changes the prompt prefix of both arms, so absolute rates differ from live sessions. Compare arms only.
- A candidate text that already occurred in a session prompt is refused by the leak check. Reword it.
