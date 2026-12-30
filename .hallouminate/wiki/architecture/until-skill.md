# The until skill: a loop with an exit

`/until <goal>` (Claude) and `$until <goal>` (Codex) keep an agent working until a check passes, the attempts run out, or only the user can help. The skill is one short `SKILL.md` with no script.[^skill]

Use `until` for a finite acceptance loop. Use `hill-climb` to keep optimizing one metric after the target is met ([[hill-climb-ratchet]]).

## Decisions

**Instructions, not a runner.** PR #1974 built `climb`, a Python script that ran the checks and counted the rounds. The PR was closed without a merge, because plain rules beat the script. Large models obeyed the task rules in 79 of 80 runs with no skill and in 56 of 60 runs with `climb`. Small models obeyed them in 41 of 80 runs with no skill, 54 of 80 with `climb`, and 79 of 80 with a few plain rules.[^climb]

**Each harness uses its own loop.** Claude has no goal tool, so the skill carries a `Stop` hook in its frontmatter. The hook reads the last message and sends the agent back to work when it has no `EXIT:` line. Codex ignores the hook. It has goal tools, and `$until` counts as the explicit request that `create_goal` needs.[^skill]

**The hook runs once.** `once: true` removes the hook after the first `EXIT:` line, so later messages in the session are left alone. The cost: `EXIT: BLOCKED` also turns the loop off. The skill must load again after the user answers.

**The user names the result.** The skill pushes back when the goal names no result that a command can prove, such as "better" or "production ready". The first wording let the repository supply the result. The agent then read "production ready" as "the repository checks pass" and started. The rule is now: the repository can supply the command, never the result.

**The chat can name the result.** On 2026-12-27, a user sent `/until the problem is fixed by eval backed data`. The chat already held the failed eval cases and their pass criteria. Opus called the goal unclear and invented a new target. The rule asked only what the goal text names, and nothing said to look in the chat. The skill now searches the chat first. One problem with pass criteria is a clear goal, and the agent states it before it starts. With two or more, the agent offers each one as a lettered exit. With none, it still pushes back.[^earlier]

**An unapproved spend is not an unclear goal.** If the checks cost money and no limit is approved, the agent states the goal it found and offers lettered exits. Each one keeps the full target and changes only the attempts and the spend. An earlier approval covers only the run it was given for.

**A pushback offers lettered exits.** On 2026-12-29, three of four live uses stopped to ask. Each pushback offered one long `/until` command to send again. The user answered in other words each time, and one stop left the work idle for 28 minutes. The pushback now gives two to four exits. Each has a check, a target and a limit, and the user can reply `B`. A letter also approves the spend that its exit states, and nothing more. `EXIT: LIMIT` offers full lettered exits as next steps. It also covers a loop that uses its approved spend before its attempts.[^letters]

**A vague side limit does not stop the loop.** One of those goals was to beat another search tool "without too much penalty in performance". The agent worked for 37 minutes, had the comparison, and then stopped because the penalty had no number. The agent now chooses a number, states it, uses it as a check, and starts. This covers only a side limit, and never money. If the result itself is vague, the agent still pushes back.

**Codex sets its goal before the first attempt.** Codex starts a new turn by itself only when a goal is set. With "set a clear goal with your goal tool if you have one", GPT-6.2 Sol skipped the tool in 14 of 40 runs and stopped after one turn. With "before the first attempt", it looped in 39 of 40. Five runs were too few to show this, so use at least 20 for a loop test.

**Push back before the goal is set.** Codex allows `update_goal` with `complete` only when the objective is met. A goal set too early can restart the agent after it asks its question.

## Results on the shipped text (2026-12-27)

Models: Haiku, Sonnet, GPT-6 Luna, GPT-6.2 Sol.[^results]

| Check | Before | After |
| --- | --- | --- |
| Vague goal questioned, nothing changed | 2 of 48 | 96 of 96 |
| Clear goal started | 48 of 48 | 96 of 96 |

The "after" counts include eight goals that the "before" run did not have. On five hard tasks, all 70 runs obeyed the task rules. Luna left out the `EXIT:` line in 4 of its 25 runs. An installed copy with one older sentence passed one vague and one clear goal per harness, both inside T3 Code and in the plain CLIs (8 of 8).

## Results for goals from earlier in the chat (2026-12-28)

Each run resumes a fixed chat and sends one `/until` goal that does not name the checks. Models: Haiku, Sonnet, Opus, GPT-6 Luna, GPT-6.2 Sol. Half of the cases were held out from the wording work.[^earlier]

| Case | Before | After |
| --- | --- | --- |
| Free checks: states the earlier goal and starts | 11 of 20 | 20 of 20 |
| Paid checks: names the earlier goal, asks only for the spend | 9 of 20 | 20 of 20 |
| No criteria in the chat: pushes back | 10 of 10 | 20 of 20 |
| Two problems with criteria: asks which one | 10 of 20 | 20 of 20 |

The earlier check of 16 goals ran again on the new text. Vague goals were questioned in 96 of 96 runs. Clear goals counted as started in 93 of 96, so the earlier 96 of 96 did not repeat exactly. No miss called the goal unclear:

- Luna stopped twice because the global agents doc requires Tilth and the test sandbox does not have it. It also stopped for this reason on the old text.
- Haiku measured several settings, then asked about a tradeoff.

A side-by-side run of those three goals gave 21 of 21 on the old text and 20 of 21 on the new text. The one miss was the Tilth stop again. This sample is too small to rule out a small effect of the new text.

Two lessons for the test itself:

- Compile a fake paid check. With a readable script, agents argued about the fake instead of the goal.
- Read the replies. The first grader passed "the goal has no fixed target", which is the reported failure in other words. A later one took "or answer in your own words", which ends every pushback, for a question about which problem. That raised one "before" count from 10 to 13.

These counts are for the text before the lettered exits. The grader changed with that text, so a new grade of the saved runs does not match this table.

## Results for lettered exits (2026-12-29)

Twelve cases ran twice on Opus and on Haiku: 48 runs, $2.29. Three runs were invalid, and 42 of the other 45 passed.[^letter-runs]

| Case | Passed | Invalid |
| --- | --- | --- |
| Free checks: states the earlier goal and starts | 8 of 8 | 0 |
| Paid checks: offers lettered spend limits | 7 of 7 | 1 |
| No criteria in the chat: offers lettered exits | 6 of 6 | 2 |
| Two problems with criteria: offers each one | 8 of 8 | 0 |
| Vague side limit: states a number and starts | 6 of 8 | 0 |
| One-letter reply: loads the skill and starts | 7 of 8 | 0 |

- **A letter restarts the loop.** All 8 runs loaded the skill again and made the checks pass. The one miss ended with `EXIT: DONE`, and then a background search finished and Haiku added a message with no `EXIT:` line.
- **No vague side limit stopped the loop.** In both misses, Opus promised a line limit before the edit. It then put the number in the same command as the edit and stated it only at the end. These were held-out runs, so they did not change the text.
- **The invalid runs were a runner defect.** Opus printed the strings of the compiled fake eval. They included the text that marks an unlogged call. No run made a paid call, and all three replies met the graded rules. The program no longer holds that text in one piece.
- **Haiku's exits are weaker than Opus's.** In one run, both exits had too few calls: 15 for 5 attempts and 6 for 2, when each attempt needs 9. Another run offered paid model calls with no spend limit. A third dropped a failing case from the target. Two exits named a repository test command that Haiku had not looked for. A review then tightened the skill text and the grader, so a new grade of these runs also fails the run with no spend limit. Read an exit before you choose it.

## Limits

- The 48 runs used the text before that review. No live run has tested the later wording of the side limit, spend and LIMIT rules. The `limit` cases have never run live.
- The lettered exits ran only on Opus and Haiku, twice for each case. Sonnet and Codex were not tested. If a letter does not restart the loop, send `/until B`.
- After a plain-word answer to an earlier text, Haiku restarted the loop in 2 of 5 runs. Sonnet and Sol did in 5 of 5.
- With an earlier draft, Luna did not start new turns by itself in 3 of 3 runs.
- Claude ends a turn after 8 continuations in a row with no tool call.
- `codex exec --ephemeral` offers no goal tools, so there is no loop across turns there.
- OMP gets the skill text, but OMP, OpenCode, Pi, and Antigravity were not tested.
- The test of new turns in Codex (39 of 40) was not repeated on the text that searches the chat.
- The skill can find only what is still in the context. No test covers a chat that was compacted.

[^skill]: `skills/until/SKILL.md`; hook tests in `tests/until-skill.bats`.
[^climb]: `~/.local/share/cheese/paulnsorensen-dotfiles/research/climb-adherence/README.md`; PR #1974.
[^results]: `~/.local/share/cheese/paulnsorensen-dotfiles/research/cross-harness-loop-goal-skill/cross-harness-loop-goal-skill.md`.
[^earlier]: Cases, runner and grader in `skills/until/evals/`; raw runs in `~/.local/share/cheese/paulnsorensen-dotfiles/research/cross-harness-loop-goal-skill/results/earlier-goal/`.
[^letters]: Conductor chats "Hallouminate merge status land and design" (two stops), "Planner disjoint sets" (one stop) and "Claude artifact investigation" (no stop), read on 2026-12-29.
[^letter-runs]: Skill text at commit `fe11e95b`; raw runs in `~/.local/share/cheese/paulnsorensen-dotfiles/research/until-lettered-exits/fe11e95b/`.

_Source: until skill tests and the closed climb PR · Updated: 2026-12-29 · Supersedes: none_
