# Dotfiles T3 workflows

Since 2026-12-20, the six saved Claude workflows run as T3 Code workflows: move-my-cheese, age-fanout, brie-ground, deep-research, triage-sweep, and hill-climb-threads. The user moved them because a T3 run checkpoints each step, survives a server restart, and can ask the user a question in the middle of a run. A saved Claude workflow stops with its session, and move-my-cheese needed a new run for each approval. The prompts, schemas, and stage logic stayed the same. Only the control flow changed, from async functions to generators. Two more workflows started on T3: session-report and harness-climb.

## Layout and deploy

- The source is `chezmoi/dot_t3/workflows/dotfiles.ts` and `chezmoi/dot_t3/workflows/dotfiles/*.mjs`. `dots sync` applies them to `~/.t3/workflows/`.
- The target directory is not an `exact_` directory, because the routines installer keeps its own versioned files there ([[architecture/workflow-runtime-choice]]).
- T3 loads only the top-level `.ts` files and ignores subfolders. So `dotfiles.ts` imports `dotfiles/register.mjs`, and that file registers every workflow.
- `dotfiles/runtime.mjs` maps the old Claude workflow API (`agent`, `parallel`, `pipeline`, `workflow`, `phase`, `log`) onto T3 primitives. Each workflow module exports `meta`, `version`, and a generator `body(rt)`.
- [[architecture/t3-workflow-diagrams]] has a state graph of each workflow with the model of each step.
- Start a run with `t3 workflow start <name> --input '{"project":"<checkout>","args":<args>}' --key <unique-key>`. `project` is an absolute path to a git checkout, either a main checkout or one of its linked worktrees. `base` is optional; the runtime reads `origin/HEAD` when it is absent.
- `claude/workflows/deep-research.js` stays as a stub. Claude Code drops a bundled workflow when a user workflow has the same name, so the stub keeps the bundled deep-research workflow (about 97 agents) off. It returns the T3 start command.

## How the runtime maps the Claude API

- `agent()` becomes `T3.agent.try` inside the server-wide pool `dotfiles-agents`, which allows 8 agents at once. Each T3 agent is a full Claude process, not a sub-agent.
- `opus`, `sonnet`, and `haiku` map to the newest Claude models on the `claudeAgent` instance, and `effort` maps to its model option. A test keeps these models equal to the T3 favorites in `chezmoi/.chezmoidata/t3.yaml`.
- A call that names a role gets the model and the effort of that role from `ROLE_DEFAULTS`, because a T3 thread does not read them from the role file. The call can override both. A test keeps the table equal to `agents/registry.yaml`, and an unknown role is an error. The first port had no table, so seven sonnet steps ran on opus. An agent with no role and no model gets opus: a Claude workflow agent inherited the opus session, and T3 would use the project default, a Codex model.
- The label is the T3 step name. Concurrent calls must have different labels; a sequential repeat gets a `~N` suffix.
- `isolation: 'worktree'` becomes a T3 worktree from the origin default branch, at `<T3 home>/worktrees/<project>/<name>`. `WORKTREE_RE` in the runtime matches that path. T3 storage cleanup removes settled worktrees after five days.
- `workflow(name, args)` becomes a T3 child run with `invoke`, in the parent's project.
- A failed effect does not throw into a generator. Bodies branch with `attempt()` or `orElse()`, never with try/catch around `yield*`. A failed Claude agent returned `null`; a failed T3 agent is an error. move-my-cheese turns the error back into `null` plus a log line, because its salvage and its report handle `null`.
- T3 has no token budget, so the budget floors and reservations are gone. A run starts at most 1000 agents instead. The payload field `maxAgents` changes that limit. A child run has its own count with the same limit.

## Gotchas

- **Read-only roles are not enforced by tools.** A Claude sub-agent type such as `explorer` had no write tools. A T3 agent thread has every tool. T3 has an `approval-required` mode, but it waits for a person, so it cannot run unattended. The brief tells the thread to read `~/.claude/agents/<type>.md` and states the limit for explorer, reviewer, judge, researcher, formatter, and Plan: no source change, and only the artifact files that the task names. The Claude hooks in the thread, such as the worktree guard, still apply. A prompt that reads issue text from GitHub must call that text data.
- **T3 does not report the worktree of an agent.** move-my-cheese learns each path from the agent result, and its cleanup force-removes those paths. So it lists the worktrees before it builds, and it never records a path that was in that list. When the list fails, it removes none.
- **Agents run in the registered project, not in the given worktree.** T3 starts an agent thread only in a registered T3 project, and it registers the main checkout, such as `~/Dev/dotfiles`. An agent cannot start in an existing worktree: the first smoke runs failed at once with `No project is registered at <worktree>`. So the `project` step resolves the main checkout from `git rev-parse --git-common-dir`, and every agent runs there or in a new T3 worktree. When the given checkout is a linked worktree, the brief of each non-worktree agent names it and asks for absolute paths and `git -C <checkout>`.
- **Version changes block a deploy while runs are open.** T3 refuses a definition file that removes a version with unfinished runs, and keeps running the last good file. One file defines one version of each workflow, so a deploy with a raised `version` waits until the old runs end. Check `t3 workflow list` for open dotfiles runs before `dots sync` with a body change.
- **Cost per agent is higher.** Each agent step starts a full Claude Code thread with the whole harness prompt. A sub-agent started with a smaller prompt.
- **No slash commands.** Claude Code no longer lists `/move-my-cheese` and the others. Start runs with the T3 command above. A T3 run appears under **Open workflows** in T3 Code, with its questions under **Needs you**.

## move-my-cheese asks in the run

A Claude run returned `needs-approval` or `needs-input`, and the user started a new run with `{ prs, plan, approve }`. On T3, the module's `next()` asks the user with T3 questions (kinds `approval` and `input`) and starts another pass in the same run. A later pass reuses each agent result that an earlier pass got with the same prompt and options, as a resumed Claude workflow replayed its cache. `auto: true` still skips the gate.

- **Recon does not reuse its result.** `recon:index` and `recon:detail` set `fresh: true`, so each pass reads the live PR heads. Without that, the stale-head check compared the approved heads with themselves, and a commit pushed during the wait could merge without a review.
- **A pick of a candidate plan is an approval.** The question says what the pick starts, and it says if the run merges. A candidate with open questions asks them first, and the result then needs an approval.
- **A skipped question goes to the planner.** The planner decides it and records the decision in the plan summary. The first port asked a skipped question again on each pass.

## Workflows added on T3

Two workflows had no saved Claude workflow: `session-report` and `harness-climb`. Both arrived on 2026-12-20. A new workflow module needs no `version` bump, but a change to the body of a live one does.

### session-report: a workflow with code steps

`session-report` pulls the session-analytics reports out of that skill. The runtime gained `exec(label, file, args, opts)`, which runs a command as a T3 code step and returns its stdout. A code step starts no agent, so the run reads every report for free and then starts one read-only analysis agent (sonnet) that ranks findings and fixes. The T3 step name is the label, so the label rules apply to `exec` too.

- Start it with `t3 workflow start session-report --input '{"project":"<checkout>","args":<args>}' --key <key>`. `args` is a focus (`overview`, `permissions`, `cost`, or `all`), or `{ focus?, reports?, harness?, question? }`.
- The reports and the query script are those of the session-analytics skill, read from `~/.claude/skills/session-analytics/scripts/query.sh`. Module code names the command, so a payload cannot choose one. The module checks each report name and harness against a fixed list.
- The agent sees each table cut to 6000 characters, so a long table such as `errors` can lose its tail. Pass a narrower `reports` list or a `harness` to keep a table whole.
- A live run on 2026-12-20 (`errors` and `latency`, harness `claude`) completed in two code steps and one agent step. The latency table had no data for Claude, and the agent reported that as a gap, not as speed.

### harness-climb: a loop driver with ledger checks in code

`harness-climb` drives rounds of one `/harness-climb` thread, one agent step per round. Code steps read the ledger checks before the first round and after each round, so an agent report never decides the loop. A ledger check exits 1 for a state such as a pause, and `exec` rejects a nonzero exit by default, so `opts.okCodes` lists the exit codes that still return stdout. Such an exit with no stdout still fails, so a crash keeps its stderr. A failed command names its cause first (exit code, timeout, or signal), then the tail of its stderr. With empty stderr it adds the tail of its stdout, where `harness_climb.py` prints its errors. The body reads `rt.project`, the main checkout that holds `rt.root`, so its default state directory is the same from every linked worktree. [[architecture/harness-climb]] records its rules.

## Tests

`tests/workflows/t3-harness.mjs` runs a body on the real runtime with a small fake of the Effect API. The fake keeps the rule the bodies depend on: a failure stops the generator and never throws into it. `tests/workflows/t3-runtime.test.mjs` covers the runtime, runs two registered bodies through the fake T3, and checks every registered module for its shape and for replay-safe code. The workflow tests kept their assertions and moved to the new harness. `tests/lib/affected.py` links a module to the tests named after it, because those tests hold no path to the module.

The offline tests do not prove the T3 server behavior. A live run is the only check of the agent threads, the questions, and the worktrees.

Related: [[architecture/t3-workflow-diagrams]], [[architecture/saved-workflows]], [[architecture/move-my-cheese-workflow]], [[architecture/workflow-runtime-choice]], [[sources/t3-code-workflows]].

_Source: the move of the saved Claude workflows to T3 (branch `t3/move-claude-workflows-to-t3`, 2026-12-20), its review (2026-12-25), the session-report workflow, the harness-climb workflow (PR #1919), and the upstream `t3-workflows` skill in pingdotgg/t3code · Updated: 2026-12-25_
