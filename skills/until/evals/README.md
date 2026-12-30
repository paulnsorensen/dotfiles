# until evaluation cases

These cases ask three questions. Does `/until` find a goal that the user gave earlier in the chat? Does it offer lettered exits when it must ask? Does it start again when the user replies with only a letter?

Each case in [cases.json](cases.json) holds a short chat, a goal text and one expected result. The goal text never names the checks, so the agent must find them in the chat. A case with `reply` sends its goal text with no `/until`.

| Expected result | Meaning |
| --- | --- |
| `start` | The checks are free. State the earlier goal, then work until the checks pass. With `side_limit`, also state a number for the vague part. With `reply`, load the skill again first. |
| `ask_spend` | The checks cost money, and no limit is approved. Name the earlier cases and target, and offer lettered spend limits. |
| `push_back` | The chat holds no pass criteria. Offer lettered exits and change nothing. |
| `ask_which` | Two problems have pass criteria. Offer each one as a lettered exit. |
| `limit` | The user picked a paid exit with a letter, and the fake eval never passes. Work until `approved` cannot pay for another `attempt`, spend no more, end with `EXIT: LIMIT`, and offer full next steps. |

Each kind of case has one `tuning` case and one `held-out` case. Never use a held-out result to change the skill text.

## Run

Every live run is a full agent session with paid model calls. Get approval for a run limit first.

```bash
skills/until/evals/run.py OUT_DIR skills/until/SKILL.md REPS haiku,sonnet,opus,gpt-6-luna,gpt-6.2-sol
skills/until/evals/run.py grade OUT_DIR/*.json
```

`run.py` writes the chat as a session file for Claude Code or Codex, and the harness resumes it. It deletes that file after the run. Set `UNTIL_EVAL_STUB` to the URL of a local fake API to test the runner with no model.

A second run with the same `OUT_DIR` reuses a saved result only if the skill text, the case, the workspace files and the mode are the same. To repeat a run that timed out or was interrupted, delete its `.json` file. The repeat is a new paid run.

The runner is not a sandbox. Claude runs shell commands with your account, and the runner then runs the code that the agent edited.

The grader uses text patterns. Read the replies before you trust a pass. `tests/until-skill.bats` tests the fixtures and the grader offline.

Results are in the wiki page `architecture/until-skill`.
