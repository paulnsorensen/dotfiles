---
name: harness-climb
model: opus
effort: high
description: Improve the agent harness (global docs, preamble, agent definitions, hooks, skills) from real Claude and Codex session history, one measured round at a time. A round targets dotfiles or the tilth repository. Use for "harness climb", "improve the harness from session data", "/harness-climb", or one round of a /loop. Each run does one round and records state on disk, so it is safe to repeat. Route a single metric benchmark to /hill-climb and one-off session questions to /session-analytics.
---

# Harness climb

This skill turns session history into one small harness change per round.
A human merges the change. A field gate then measures it on later sessions.
One invocation is one round. A loop runs the skill until a stop condition occurs.

## Discipline

**Iron Law:** No change ships without evidence from session counts, and no change counts as kept without a field verdict.

**Red Flags** — stop when you notice these:

1. A finding has no query, no counts, or no blamed component.
2. A diff holds text from a user prompt or a project name.
3. You want to skip the critic or the freeze because the change is small.
4. You want to merge, sync, or revert by hand.

| Rationalization | Why it fails | Required action |
| --- | --- | --- |
| "The pattern is obvious." | Anecdotes are not counts. | Run `analyze` and cite the counts. |
| "The lab is slow, so skip it." | The freeze records the lab result. | Run the lab or record why it is held. |
| "The field gate says revert, so I revert." | The gate only opens a revert PR. | Open the PR. A human merges it. |

## Commands

Every step below uses one script. Each subcommand prints JSON. Exit 0 means pass, 1 means fail or refusal, 2 means error.

Resolve `HC` from the directory of the loaded `SKILL.md`: `<skill-dir>/scripts/harness_climb.py`.
Resolve symlinks first. Do not derive the path from the repository under change.

```bash
python3 "$HC" <analyze|critic|freeze|field-gate|ledger> --thread <thread> ...
```

The script uses `uvx agent-session-analytics==0.2.1` for the session database. Install `uvx` and DuckDB before use.
A nonempty `SESSIONS_DB` selects a database without implicit ingestion. Use the package `ingest --force` command to rebuild an incompatible override.

Read [field-gate.md](references/field-gate.md) before you freeze a round or run a field gate.

## Targets

A round names its target repository with `--target`. The default is `dotfiles`.
Pass the same `--target` to `analyze`, `critic`, `freeze`, `ledger stop-check`, and `ledger comparison-check`.
Run the round from a checkout of the target. Use one thread name for one target.
The state of every target stays in the dotfiles clone. For another target, pass `--state-dir <dotfiles clone>/.harness-climb` to every subcommand.

### tilth

`--target tilth` applies the tilth policy. The critic accepts it only in a repository whose `Cargo.toml` names the package `tilth`.

- **Components:** `tilth-instructions`, `tilth-tool-desc`, `tilth-preamble`, `tilth-hook`, `tilth-read`, `tilth-search`, `tilth-write`, and `tilth-core`. Each one owns paths below `prompts/` or `src/`.
- **Refused paths:** `benchmark/`, `perf/ratchet/`, `.github/`, the version files, `build.rs`, and `CLAUDE.md`. Every other path outside `prompts/`, `src/`, and `tests/` is outside the allowlist.
- **Tests:** a new file below `tests/` takes the tag of the round. A Rust test file in `src/` (`tests.rs` or `*_tests.rs`) counts as a test too. A change to an existing test gives a critic warning.
- **Instructions:** a `tilth-instructions` round can also change `AGENTS.md`. A `tilth-instructions` or `tilth-tool-desc` round can also change the test module of `src/mcp/mod.rs`. Give each file the tag of the round. The critic refuses a change outside the test module.
- **Evidence:** start from the weekly tool sentinel findings when they exist. Each finding still needs a query and counts.
- **Comparison:** before step 3, run `ledger comparison-check --target tilth`. Status `needs-human` means that four merged rounds have no powered-comparison verdict. A reverted round still counts. End the round and the loop. Report that the comparison is due. Do not write `STOP`, because due field gates must still run. Never start a benchmark cell. After the owner runs the comparison, record it with `ledger comparison --verdict <costs-less|parity|costs-more|inconclusive|blocked> --commit <tilth sha>`.
- **Lab:** the freeze runs `just check` and the ratchet gate itself. For `tilth-read`, `tilth-search`, `tilth-write`, and `tilth-core` it also runs the command from `--replay-cmd`. Find the replay CLI in the checkout with `git ls-files '*replay.py'`. Do not assume its path. Give it stored benchmark rows of a local fixture task, the base binary, and the candidate binary. Use repository-relative paths, because the gate file records the command for the reviewer. A failed lab refuses the freeze, and you open no PR.
- **Gate file:** the freeze commits `harness-climb/gates/<thread>-r<n>.json` in the tilth repository, in the PR of the change.
- **Field gate:** the windows start when the host runs a tilth build that contains the merge commit. Another commit to the same component inside the windows gives `inconclusive`.

## Thread state

State lives in `.harness-climb/<thread>/` and stays out of git:

- `STOP` — its presence ends the loop. Its first line is the reason.
- `ledger.md` — append-only, one line per event: round, change, pr, lab, claude, codex, candidate, merge. The latest line of a round wins.
- `rounds/r<n>/` — `tags.json` (path to one component tag) and `critic.json`.
- `runs.log` — append-only. Threaded commands write one audit line, except `ledger tail`; `log` writes its own closing line. Threadless `soak-check` writes none. A command stopped by `STOP` writes none. If an automatic audit write fails, the CLI reports it on stderr and returns nonzero, but the command may already have changed state. Inspect state before any replay.

The gate files live in the tracked directory `harness-climb/gates/`. Each file is `<thread>-r<n>.json`.

## Round

1. If `STOP` exists, run `ledger tail --thread <thread>` to inspect the stopped thread. It prints the reason and writes nothing. Report it and end.
2. Check due field gates. Run `git fetch origin main`. Then run `ledger pending`. Its `--main-ref` defaults to `origin/main` and falls back to the local `main` when `origin/main` is absent. It lists each round whose latest line is `candidate=pending` and resolves its merge commit on `main`. Skip a round whose `merge` is null: nobody has merged its PR. For each other round, run `field-gate --round <n> --merge <sha>`. Report `not-due` and move on. Append the verdict with `ledger append`. A `revert` verdict opens a revert PR through `/plate`. Never run a revert yourself. After a `revert` verdict, end the round. After any other verdict, run `ledger stop-check` with the same target. End on `STOP`. Otherwise finish all pending checks, even during a proposal pause. Before step 3, even if no gate was due, run `ledger proposal-check` for dotfiles or `ledger stop-check --target tilth` for tilth. When the run's instructions say that T3 alone checks proposal eligibility, do not repeat the dotfiles check. Stop before measurement on a pause or an error. For dotfiles, use the returned `next_round`.
3. Run `analyze`. It refreshes the session database first. Gather findings with the packs `skills/prompt-analytics/scripts/analyze.sh <domain> <target> claude|codex` and `skills/tool-efficiency/scripts/analyze.sh <domain> <target> claude|codex`. Write them to a findings file and pass it with `--findings`. Every failure mode needs `query`, integer `counts`, and one blamed component. Every success habit needs a session count. Use claude and codex sessions only. In a dotfiles round, also run `SESSIONS_COHORT=all skills/tool-efficiency/scripts/analyze.sh grounding % claude`. Then run the same command with `codex`. A tilth round skips it. Its edit-order table gives the grounding rate of editing sessions. The baseline for 2026-11-15 to 2026-12-02 (cohort `all`) is Claude 64 of 264 (24%) and Codex 59 of 120 (49%). The Codex figure is an estimate, because the report counts static nested call sites. Blame a `global-doc` or `preamble` finding when grounding is skipped before edits. Blame the hallouminate server instructions when agents chain `ground` calls or tune `snippet_chars` on most calls. Judge the server only on `origin=main` rows, because workflow sub-agents set `snippet_chars` by design. Report a server finding as an issue on the hallouminate repository. Do not edit that repository in a dotfiles round.
4. Propose one change for one component: `global-doc`, `preamble`, `agent-def`, `hook`, or `skill`. Another target has its own components; see Targets. For a `skill` that has `evals/autoimprove.json`, run `skillz autoimprove` as the proposer. Its winner is the proposal. For every other change, edit owned source only. In a scheduled round, reproduce the failure first, then repeat the same check on the proposed commit and test a counterexample. A judge's opinion is not a test result. Guard changes still need separate approval. A dotfiles `hook` round owns `agents/hooks/`, `agents/lib/`, and `claude/hooks/`. Any dotfiles round can add or change a top-level `tests/*.bats` file; a change to an existing one gives a critic warning. Tests for Harness Climb, session analytics, and CI soak gate remain refused, including their top-level Bats files. Do not edit vendored skills, rendered targets, runtime output, or `agents/instruction-budgets.toml`. Work on branch `harness-climb/<thread>/r<n>`. Write one component tag per changed path to `tags.json`. In a worktree round, the worktree guard blocks writes to the state directory. There, write the tags to a scratch file instead. Never copy prompt text or project names into the diff.
5. Run `critic --round <n>`. For a scratch tags file, add `--tags <file>`. Only the critic reads the tags. The freeze reads `critic.json`. Its `--base` defaults to `origin/main` and falls back to the local `main`. On `fail`, repair the diff and run it again. The third failure returns `rejected`: the script writes the ledger line, and you open no PR.
6. Record the lab. A `skill` with `evals/autoimprove.json` has run `autoimprove` in step 4. Pass `--autoimprove-verdict <verdict>` to the freeze. The freeze reads the contract from that file, not from a flag. Freeze holds the lab for every other dotfiles component. A tilth freeze runs its own lab.
7. Run `freeze --round <n> --component <c> --targeted-query-file <file> --direction <lower|higher>`. On dotfiles only, use `--targeted-metric lone-read-turns` instead of either query option for the reviewed Claude lone-read measurement. Never paste its SQL into the gate. If the reviewed file differs or is missing, stop. The [field gate](references/field-gate.md#gate-file) lists the required Git identity. The `--base` default matches the critic. The freeze needs the passing critic verdict. It refuses while a merged gate of the same component has no field verdict. It dry-runs the query on the session database and refuses a `;` or a query without `harness`, `sessionId`, and `value`. It commits the gate file. A refused freeze records `candidate=n/a` and ends the run. A database or denylist outage is an incomplete attempt, not a completed round.
8. Publish the branch through `/plate`. Put the evidence counts, the lab result, and the gate file path in the PR body. Copy each entry of the critic `warnings` list into the PR body. Put an `executable change` entry under an "Executable change" heading. Put a `test change` entry under a "Test change" heading. The reviewer must approve each entry. Stop at the PR.
9. Append a ledger line with `candidate=pending`, `claude=pending`, `codex=pending`, and `merge=none`. After the human merge, step 2 of a later round finds the merge commit with `ledger pending`. It appends the field verdict line with the merge SHA. The ledger never changes an older line.

If a complete dotfiles measurement finds no eligible proposal before the critic, record it once with `ledger blocked --round <next_round> --blocker <category>`. Use `privacy`, `scope`, `in-flight`, `unmeasured`, `unchanged`, or `no-eligible`. Add `--component <c>` only for a single known `in-flight` component. When the run's instructions say that T3 alone records blocked proposals, do not write it. Never count a timeout, incomplete measurement, or paused run. Never duplicate a critic or freeze line. Report a pause from `blocked` or from `ledger stop-check` after a refusal or rejection.

Unless `STOP` already exists, end each run with `log --step <n> --note "<why the run ended here>"`. Add `--round <n>` when the run has a round. The note names the decision and its cause in one sentence, for example the critic category or the refusal reason. It never holds prompt text or project names.

## Replay round

A replay round is an optional lab check. It tests one instruction change in fresh headless Claude Code sessions before a proposal. It does not replace a Round step, and no Round step needs it.

Use it for a `global-doc`, `preamble`, or `agent-def` change, or for plain appended text. Do not use it for a `skill` edit (use `/skillz autoimprove`) or for a claim that a Bats test can prove.

```bash
python3 "$HC" replay --thread <thread> --spec <round dir>/round.json --freeze
python3 "$HC" replay --thread <thread> --spec <round dir>/round.json
```

The first command proves the graders and freezes the inputs without a model call. The second command runs the base arm first, then both arms interleaved, and stops at the budget cap. It appends one record to `.harness-climb/<thread>/replay.jsonl`. The finding is `adopt`, `reject`, `inconclusive`, `saturated`, `not-reproduced`, or `unrun`. Exit 1 means a refusal or an `unrun` round.

Read [replay](references/replay.md) before you write a spec. It holds the spec keys, the grader contract, and the limits. `replay/shell-read/` is an example round. A finding holds for one model and one harness version only.

## Stop conditions

- Three rounds in a row with no `keep` verdict: run `ledger stop-check`. It writes `STOP` with `diminishing-returns` after three field verdicts without `keep` or `keep-cheaper`.
- After three consecutive completed dotfiles rounds with `candidate=n/a` or `candidate=rejected`, `ledger stop-check`, `analyze`, `critic`, and `freeze` return `needs-human` with reason `no-eligible-proposal` and exit 1. Report the rounds and outcomes. This pause does not write `STOP`. After field checks, `ledger proposal-check` can resume once if the saved scope violations now fit one component or the exact blocking gates have field verdicts and the component is free. It authorizes a fresh proposal, not the old edit. Other blockers, including privacy refusals, require owner review and `ledger resume --round <last paused round>`. Both paths preserve field history.
- A trade-off needs human taste: write `STOP` with `needs-human` and the evidence.
- A tilth thread has four merged rounds with no powered-comparison verdict. `ledger comparison-check` returns status `needs-human`. `freeze` returns status `refused` with a reason that starts with `needs-human:`. This stop writes no `STOP` file.
- The session database is missing or a gate breaks for an unrelated cause: write `STOP` with `blocked`.
- The human owner asks to stop.

## Guardrails

- One component has one unmeasured merged candidate at a time.
- A pin bump for `claude-code` or `codex` fails CI while a soak window is open. Only the `harness-climb/soak-override` label passes it. To override a hold, add the `harness-climb/soak-override` label. Then re-run the CI workflow.
- The skill never merges, never syncs, and never reverts itself.
- Tokens are a cost, not a guard. A cheaper equal result is `keep-cheaper`.

## Loop drivers

Claude Code, self-paced: `/loop /harness-climb <thread>`.

T3 Code: start the `harness-climb` T3 workflow. Each round is one agent step in a fresh T3 worktree. Code steps read `ledger stop-check` before the first round, and after each round they read `ledger stop-check`, and `ledger comparison-check` for tilth. The run ends at `STOP`, a `needs-human` status, a failed check, or the round cap (`rounds`, default 1, at most 5).

```bash
t3 workflow start harness-climb --input '{"project":"<dotfiles main checkout>","args":{"thread":"<thread>","rounds":3}}' --key <unique-key>
```

To start a thread that has no ledger, add `"newThread":true` to `args`. Without it, the run ends, because a mistyped thread name looks like a new thread.

For tilth, pass the tilth main checkout as `project`. Add `"target":"tilth"` and `"stateDir":"<dotfiles clone>/.harness-climb"` to `args`. The workflow does not lock a thread, so start one run per thread at a time. Do not start the workflow on thread `harness` while `routines-run-harness` runs that thread on its schedule.

Run a tilth thread from a schedule or from the T3 workflow. Its comparison stop writes no `STOP`, so the shell loop below does not end.
Codex has no loop command. Drive it from the shell:

```bash
thread=docs
until [[ -e .harness-climb/$thread/STOP ]]; do
  codex exec -s workspace-write "Use the harness-climb skill. Run one round of thread $thread." || break
  python3 "$HC" ledger stop-check --thread "$thread" || break
done
if [[ -e .harness-climb/$thread/STOP ]]; then
  cat ".harness-climb/$thread/STOP"
fi
```
