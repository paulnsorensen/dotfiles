# Cross-Harness Guards

Safety hooks that block dangerous tool calls. The design principle is **one classifier, many harness adapters** — the detection logic is written once and each harness wires a thin adapter that calls it, so behavior is identical everywhere and there's no duplicated logic to drift.

## git-guard

Blocks destructive git ops that silently discard uncommitted work — `git checkout -- <path>` / `git checkout .` / `git checkout -f`, `git restore <path>`, `git reset --hard`, `git clean -f` — but **only when the targeted paths actually have uncommitted changes**. A clean tree has nothing to lose, so the op is allowed and the guard never nags. This dirty-check is the whole reason a static command-pattern deny won't do: it would nag on a clean tree.

The classifier (`agents/lib/git-guard.js`, exporting `shouldBlock(command, cwd)` + `denyReason`) handles `sudo`/`env` prefixes, `-C` / `-c` global options, `--` pathspec separation, and `&&` / `||` / `;` / `|` / newline command segmentation. It is **fail-open everywhere**: a missing lib, absent `node`, malformed input, or a non-repo `cwd` always allows. The operator can opt out with `CLAUDE_GIT_GUARD=0`. Agents need explicit user approval before changing this control.

One classifier, three harness adapters:

| Harness | Mechanism | File(s) | Deny signal |
|---|---|---|---|
| Claude | `PreToolUse` (`Bash`) | `agents/hooks/git-guard.sh` + `agents/lib/git-guard.js`, registered in `agents/hooks/registry.yaml` | `hookSpecificOutput.permissionDecision: "deny"` |
| Codex | `PreToolUse` (`Bash`) | same registry entry and script | identical deny schema |

The non-Claude adapters resolve the shared classifier through `$DOTFILES_DIR`.
OMP currently receives no git-guard adapter; its extension registry must not be
described as enforcing this classifier.

## Harness identity: the renderer sets it

A shared hook script must not infer its harness from the deploy path (PR #840 removed the `*.codex*` path match from `agents/hooks/tool-reroute.sh`). Path matching breaks under custom config roots, and any new harness.

The contract:

- `.sync-lib.sh` prefixes Codex hook commands with `env DOTFILES_HARNESS=codex`. See [[../harnesses/codex-hooks-schema]].
- Claude uses the default. The script accepts only `claude` or `codex` and treats unknown or unset values as `claude`.
- `tests/test_helper.bash` unsets `DOTFILES_HARNESS` so the bats suite stays hermetic when an operator exports it.

## Hallouminate commit reminder

The Stop hook uses `hallouminate wiki status --cwd "$cwd" --json` as its dirty-knowledge classifier. This command replaces the hard-coded `.hallouminate/` path check. It covers every configured wiki and corpus root inside the repository.[^hallouminate-status-hook]

The hook reminds only after a recent commit leaves unstaged or untracked knowledge files. Staged-only files remain silent because Hallouminate treats them as captured. A missing or failed Hallouminate command fails open.[^hallouminate-status-tests]

Claude receives `additionalContext`. Codex receives a one-shot block continuation. The OMP `session_stop` extension receives bare reminder text from the same script.[^hallouminate-status-adapters]

[^hallouminate-status-hook]: `agents/hooks/commit-hallouminate-reminder.sh:35-65`.
[^hallouminate-status-tests]: `tests/commit-hallouminate-reminder.bats:17-235`.
[^hallouminate-status-adapters]: `agents/hooks/registry.yaml:276-294`; `chezmoi/dot_omp/private_agent/extensions/commit-hallouminate-reminder.ts:1-40`.

## tool-reroute

`agents/lib/tool-reroute.js` is the `PreToolUse` dispatcher that routes file operations through Tilth on Claude and Codex, with the bounded exemptions below. Its matcher is `Bash|Read|Write|Edit|MultiEdit|Grep|Glob|apply_patch|mcp__tilth__tilth_write`.[^reroute-wiring]

It denies each call below and names the Tilth MCP call to make instead:

- The built-in `Read` on a text file. Images, PDFs, and notebooks pass because `Read` is Claude’s only viewer for them. `Read` also accepts saved tool results and Markdown whose absolute and real paths stay under the same `~/.claude/skills/` or `~/.claude/plugins/` root. These text exceptions require a regular file with one link. Use Tilth for references linked outside those roots. If Tilth skips a generated skill, request a section such as `SKILL.md#1-40`.
- `Write`, `Edit`, `MultiEdit`, and the Codex `apply_patch` tool. Claude plan files (`~/.claude/plans/`) and auto-memory (`~/.claude/projects/*/memory/`) pass for `Read`, `Write`, and `Edit`.
- On Codex only, `tilth_write` targets outside the checkout. See Codex specifics.
- The `Grep` and `Glob` tools.
- Shell searches that read files: `grep`, `rg`, `ag`, and `ack` with a path, a `< file` redirect, or a recursive default.
- Shell reads: `cat`, `head`, `tail`, `sed`, `awk`, `nl`, `less`, `bat`, and `tac` with a file operand. `sed -i` names `tilth_write`.
- Shell write-redirects by `echo`, `printf`, or `cat` to any file, in the tree or outside it. Only stream devices, `/proc`, and `/sys` pass.

Shell routing applies outside the checkout too. Bounded exemptions reduce friction without making an unresolved path look safe.[^reroute-exemptions]

- Scratch paths pass after destination checks. Scratch is `<root>/claude-<uid>/` for `/tmp`, `/private/tmp`, and `$TMPDIR`. It is also the real `$TMPDIR` itself when that directory is not `/tmp` or `/private/tmp`, is owned by the current user, and has no group or other permission bits (the per-user macOS temp dir).
- Plain shell reads and searches pass when every target is a literal regular file of at most 16 KiB.
- Shell reads and searches also pass when every target is a saved tool result. Its real path must be `~/.claude/projects/<project>/[<session>/]tool-results/<file>`. This exemption does not cover a directory, a hard link, a write, or `sed -i`.

A literal absolute or `./` destination, including one proven from a variable, must resolve to an existing directory before `cd` can supply a working directory.
Only the following `&&` chain can rely on that change. With `cd X; cat file`, the shell can still read from the old directory if `cd` fails.[^reroute-path-context]

Scratch checks preserve raw `..` components, resolve symlinks through existing ancestors, reject dangling links, and reject multiply linked files.
New subdirectories can qualify when their existing ancestors resolve inside scratch.
The shared helpers live in `agents/lib/tool-reroute/exempt.js`; the hook registry deploys this runtime dependency.[^reroute-exemptions]

A relative-path exemption needs the command's actual working directory.
Unsupported compound commands make that directory unknown because their prefixes can hide `cd`.
Known absolute paths remain independently checkable.
An unknown directory produces a placeholder in recovery hints, not a path resolved against the original event directory.[^reroute-path-context]

Expansion markers must remain visible on concatenated path tokens.
A backtick substitution can append `..` components to an apparently safe scratch prefix.
Checking only that prefix grants an exemption to a different destination.[^reroute-path-context]

**Same-command paths.** The shell read, search and redirect checks first judge the command as written.
Only a denial needs a second check with proven paths. This step can lift a denial but cannot create one.
A remaining denial can point to the resolved file instead of a variable name.[^reroute-same-command-vars]

- An assignment must stand alone without a redirect. Its value must be a simple path or a known value with a literal suffix. A relative path still needs a known working directory.
- Only later tokens can use `$NAME` or `${NAME}`. Single-quoted or escaped dollars stay literal. A dollar inside an `awk` program does not hide a different token's path.
- Only an unbroken `&&` chain proves that a conditional assignment ran. A reassignment, an uncertain write or an unknown command invalidates the affected proof. The guard does not assume that commands with unfamiliar effects are read-only.
- For example, `[ $T ]` can split into a test that changes a variable through arithmetic. The name need not appear in the command. Keep the original denial rather than trust the old value.
- Only an unchanged, private inherited `TMPDIR` supplies a temp path. Never restore it after a command may have changed it.
- A leading `D=$(mktemp -d) && cat "$D/out"` or `T=$(mktemp) && echo ok > "$T"` can prove one scratch operand under that private root. Do not guess a filename or use it for a size check. A semicolon cannot prove creation succeeded.

A small input file does not make its reader harmless.
Inline `sed` and `awk` programs must match known read-only forms before the small-file exemption applies.
Unknown script effects keep the deny; shell redirects alone cannot detect writes inside programs.[^reroute-script-effects]

Stream devices pass: `/dev/null`, `/dev/stdout`, `/dev/stderr`, `/dev/tty`, and `/dev/fd/N`.
Writes to `/proc` and `/sys` also pass because Tilth cannot write kernel interfaces.
The device match is exact; `..` components prevent escaping these interfaces.
A command that writes its own output, such as `just check > log`, still runs.
Read that log through `tilth_read`.
On Codex, ask before adding an allowed root to `DOTFILES_WRITE_GUARD_ALLOW`.[^reroute-wiring]

[^reroute-exemptions]: `agents/lib/tool-reroute/exempt.js` (`isScratchPath`, `allSmallFiles`); `agents/hooks/registry.yaml` (`tool-reroute.shared_assets`); `tests/tool-reroute-native.bats`.
[^reroute-path-context]: `agents/lib/tool-reroute/shell.js` (`parse`, `commandsWithCwd`); `agents/lib/tool-reroute/io.js` (`suggestPath`); `tests/tool-reroute.bats`.
[^reroute-script-effects]: `agents/lib/tool-reroute/io.js` (`readerScripts`, `scriptUnsafe`); `tests/tool-reroute.bats` (script writes and read-only controls).
[^reroute-same-command-vars]: `agents/lib/tool-reroute/shell.js` (`parse`, `detectResolved`); `agents/lib/tool-reroute/assignments.js` (`resolveAssigned`); `tests/tool-reroute-{resolve,stale,context}.bats`. PR #1856 tightens PR #1782 because an unquoted test operand can change a name that never appears literally in the test.

_Source: PR #1190 and the #1782 / #1856 guard review · Updated: 2026-12-16 · Supersedes: separate shell resolvers and unverified working-directory changes._

Calls that read no file run unchanged: pipe filters such as `git log | grep fix`, here-doc bodies sent to a non-interpreter, `tail -f`, reads of `/dev`, `/proc`, and `/sys`, `find`, and `rg --files`. A piped `sed -f rules.sed` also runs: the script file runs but does not print, and Tilth cannot run it. The lexer looks through wrappers (`xargs`, `command`, `time`, `nice`, `timeout`, `sudo`, `env`, `find -exec`, backticks, `bash -c`) and ignores `#` comments. The hook still rewrites `cd <path> && git …` to `wt-git`.[^reroute-tests]

The hook fails open. The operator can set `DOTFILES_TOOL_REROUTE=0` when Tilth cannot connect. Denial feedback names the compliant tool, not an override command. Agents ask for explicit user approval before changing guard controls.[^guard-feedback]

### Denial feedback and approval

Task approval does not approve disabling a guard or expanding its allowlist. The operator controls remain available for explicit exceptions.[^guard-policy]

Codex transcripts show five immediate override attempts after git or sensitive-file denials in July and August 2026. The preceding user messages approve tasks, but do not explicitly approve guard changes. The denial text itself advertises override commands. This feedback encourages retries that weaken policy, even when the hook blocks them again.[^guard-history]

Feedback therefore keeps safe recovery steps and asks for explicit approval when no compliant route exists. Git feedback preserves work first. Sensitive-file feedback uses templates or operator-run actions that return only non-secret results. This change improves guidance; it does not create a mechanical approval boundary.[^guard-feedback]

No user can answer in a sub-agent or an unattended run, such as `claude -p` or a Workflow agent. Since 2026-12-11, each denial also says: "If no user can answer, as in a sub-agent or an unattended run, report the block to the caller and finish the rest." Without it, an agent in those runs could stop and wait for an approval that cannot come. A harness audit for Claude Opus 5.5 found the gap.[^guard-feedback]

[^guard-feedback]: `agents/lib/git-guard.js` (`denyReason`); `agents/lib/sensitive-file-guard.js` (`denyReason`); `agents/lib/tool-reroute.js` (`denyText`); `agents/lib/tool-reroute/native.js` (`outOfTreeReason`); `agents/lib/tool-reroute/io.js` (`writeReason`).
[^guard-policy]: `agents/AGENTS.md` (`Scope`).
[^guard-history]: Native Codex transcripts: `rollout-2026-08-20T18-11-22-01a0205e-da69-76f0-b805-c278bef1af34.jsonl:166-170`; `rollout-2026-07-31T08-21-21-019fb743-7c74-7a93-89ca-216060ec40ae.jsonl:119-123`; `rollout-2026-08-01T07-28-18-019fbc39-4958-70a2-9764-6a6f9f4cedd0.jsonl:104-108`; `rollout-2026-07-26T08-53-38-019f9da1-3fe3-78a0-b3bd-efca459374a0.jsonl:98-106`. Verified 2026-10-05.

### Why deny, and why two layers on Claude

The earlier design rewrote shell searches to the `tilth` CLI, because a static deny made the model retry. That design depended on a Tilth CLI, and the Tilth fork now narrows to code intelligence and AST search through MCP. A hook cannot turn a Bash call into an MCP call, so the hook now denies with the exact MCP call instead.

Claude also lists `Glob` and `Grep` in `permissions.deny`. A bare tool name removes the tool from Claude's context, so the model cannot retry it; a fresh `claude -p` session confirmed this on 2026-10-02. `Write` and `Edit` are not listed. Plan mode writes its plan file with `Write`, and it refuses MCP writers such as `tilth_write`. A live plan-mode run with `Write` denied could not write its plan file. A deny rule cannot exempt a path, so the hook gates `Write` and `Edit` instead. `MultiEdit` is not listed: current Claude builds do not ship it, and a deny rule for it logs a "matches no known tool" warning. `Read` is not denied there, because a permission rule cannot exempt images. The hook is the only gate for `Read`, `Write`, and `Edit`.[^reroute-claude]

### Codex specifics

Codex reports shell calls as `Bash` and file edits as `apply_patch`, and a `PreToolUse` deny blocks both (developers.openai.com/codex/hooks). The Codex hooks renderer prefixes the command with `env DOTFILES_HARNESS=codex`. The new hook entry follows `git-guard` and `sensitive-file-guard`. Codex can ask once to trust the new `tool-reroute` entry, and again for the changed `sensitive-file-guard` matcher.

Codex rejects `updatedInput` without `permissionDecision` and reports `PreToolUse Failed`. The hook therefore emits nothing for a no-op `cd <cwd> &&` strip on Codex. The `cd <path> && git` rewrite carries `allow` and runs on Codex. `git-guard` reads the `wt-git <path>`, `cd <path> &&`, and `git -C` forms, so a destructive command in another repo still meets the dirty-tree check.

The `apply_patch` deny moves every Codex write to `tilth_write`. Codex sets `approval_mode: approve` for it, and `tilth_write` accepts absolute paths. A probe on 2026-10-02 wrote outside the checkout. Whether the Codex sandbox covers MCP servers is not verified, so the hook does not rely on it. The hook therefore denies a Codex `tilth_write` whose real path is outside the git toplevel, `/tmp`, `$TMPDIR`, the Codex shell temp dir (`~/.cache/codex-tmp`), a `.cheese/` directory, or the cheese data directory. `DOTFILES_WRITE_GUARD_ALLOW` adds roots. The hook names the Codex shell temp dir as a constant, because `codex.yaml` sets that `TMPDIR` for the Codex shell only and the hook process never sees it. Before 2026-12-09 the root was missing: Codex got 25 out-of-tree denials in 14 days. In the second week, seven of those denials targeted `~/.cache/codex-tmp/tmp.*`, and the next `mktemp` calls retried under `/tmp`. A drift test compares the constant with `codex.yaml`.[^reroute-codex-tmp] Claude leaves this check to `worktree-guard`. `sensitive-file-guard` also reads the `glob` and `scope` fields of `tilth_search`, because every search now goes there. It also checks each glob with its leading and trailing wildcards removed, because a wildcard can match nothing: `*.env` matches `.env`. A live probe on 2026-10-02 found `*.env` passed the guard; Tilth's own denylist still redacted the contents.

Agents that only read files grant `mcp__tilth__tilth_read` instead of `Read`. `roquefort-wrecker` grants `mcp__tilth__tilth_write` by exact name, so the Codex read-only derivation does not sandbox it.[^reroute-agents]

[^reroute-wiring]: `agents/hooks/registry.yaml` (`tool-reroute`); `agents/lib/tool-reroute/{native,search,io,shell}.js`.
[^reroute-tests]: `tests/tool-reroute.bats` (passthrough contract, here-doc, and lexer tests); `tests/tool-reroute-native.bats` (plan files, Codex temp-root drift, kill switch); `tests/tool-reroute-codex-write.bats` (Codex out-of-tree writes).
[^reroute-claude]: `chezmoi/.chezmoidata/claude.yaml` (`permissions.deny`, `PreToolUse` matcher).
[^reroute-agents]: `agents/registry.yaml`; `.sync-lib.sh` (`_cz_render_codex_agent`).
[^reroute-codex-tmp]: `agents/lib/tool-reroute/native.js` (`CODEX_TMP_DIR`, `allowedRoots`); `chezmoi/.chezmoidata/codex.yaml` (`shell_environment_policy.set.TMPDIR`, `writable_roots`); `tests/tool-reroute-native.bats` (config drift); `tests/tool-reroute-codex-write.bats` (Codex temp dir tests). Counts: weekly tool sentinel, Codex sessions 2026-11-25 to 2026-12-09.

## Claude-only pre-tool guards

Beyond the cross-harness git-guard, Claude wires a `PreToolUse` guard (in `claude/hooks/`):

- **`worktree-guard.js`** (Edit/Write/MultiEdit/`tilth_write`) — opt-out: it enforces inside a git worktree by default. `CLAUDE_WORKTREE_GUARD=0` disables; `CLAUDE_WORKTREE_GUARD_ALLOW=/abs,/abs2` extends the allowlist (worktree root, `$TMPDIR`, `/tmp`, `~/.claude/`, any `.cheese/` dir, and the Claude app's `~/Library/Application Support/Claude/side-session-notes/` are always allowed). The guard compares real paths on both sides: git reports the worktree root as a real path (`/private/var/...`), and a symlinked event cwd (`/var/...`) used to block writes inside the worktree itself. A dangling symlink resolves to its target, because a write through it creates the target. Before 2026-12-15, 16 of 16 Claude side sessions in 30 days hit the guard once on their notes file.

### Sibling worktrees through the request `cwd` (issue #1396)

A parent that runs `git worktree add` to start parallel coders hit the guard on every `tilth_write`, because the guard roots writes in the session worktree. The guard now also allows the root of the request's `cwd` when that `cwd` is a linked worktree with the same git common dir as the session.

- Linked means `--git-dir` differs from `--git-common-dir`. The main checkout fails this test, so it stays protected.
- Only tools that carry a `cwd` (`tilth_write`) get the extra root. `Edit` and `Write` into a sibling stay blocked.
- A path outside the request worktree stays blocked, even when the `cwd` is a valid sibling.
- Why this option: an accidental write must name the sibling twice, in `cwd` and in the path. Allowing every same-repo worktree was rejected as too broad.

Test gotcha: the guard always allows `/tmp` and `$TMPDIR`, and `TEST_HOME` lives there. The sibling fixtures in `tests/hooks-blockers.bats` use the gitignored `.tmp-tests/` dir, or an "allowed" assertion proves nothing.

The **secret-protection guard** (`sensitive-file-guard`) is the other cross-harness guard, declared in the `agents/hooks/` registry rather than here — it blocks `.env`/keys/credentials, is fail-open, and honors `CLAUDE_SENSITIVE_GUARD` / `CLAUDE_SENSITIVE_GUARD_ALLOW`. See [[agents-dir]] for the hook-registry mechanics.

### CLI token stores (2026-12-19)

`sensitive-file-guard` also blocks the token stores of the command-line tools that agents drive. An audit against [[sources/rethinking-claude-code-best-practices]] found that no rule or guard covered them, while the `cat`, `head`, and `tail` allow rules let a read run without classifier review.

- Blocked paths: `.config/gh/hosts.yml`, `.codex/auth.json`, `.claude/.credentials.json`, `.aws/sso/cache/` and `.aws/cli/cache/`, and everything under `.config/gcloud/`.
- The non-secret neighbors stay readable: `gh` `config.yml`, Codex `config.toml`, Claude `settings.json`, and `.aws/config`.
- A `tilth_search` whose scope is the `gcloud` directory is blocked, like a scope of `.aws`, `.ssh`, or `.gnupg`.
- Claude has a second layer. `chezmoi/.chezmoidata/claude.yaml` adds `Read` deny rules for the same stores, and for the whole of `~/.aws` and `~/.config/gcloud`. With the Bash sandbox on, the operating system enforces those rules for child processes too.
- Codex has no `Read` deny rule outside its beta permission profiles. The hook is its only layer for these paths.
- `~/.claude.json` is not blocked. Agents read it to check MCP state, and the managed MCP entries hold no credential. See [[mcp-secret-handling]].
- The permission lists for OpenCode, Antigravity, and Pi are separate files and do not have these paths yet.

### jq field paths in Bash (PR #1669)

The Bash tokenizer splits on `|`, `(`, `=`, and other shell characters. So the jq filter `to_entries[] | .key` gives a bare `.key` token, which the key-extension rule matched. In 14 days of Claude sessions, all 38 `.key` blocks came from jq programs.[^jq-paths]

Decisions:

- **The exemption needs a real jq invocation.** A quote-aware scan splits the command into simple commands. Only a command whose command word is `jq` (by name or path), or `gh` with `--jq`/`-q`, gets the exemption. A `jq` word anywhere else does not count: `echo jq; cat .key` stays denied. The first version matched any `jq` token, and two review bots found that bypass.
- **A jq path starts with `.` and has no `/`.** This covers `.key`, `.[].key`, `.data.pem`, and `.secret`. The user approved this wider rule because exact bare tokens still blocked most jq work. `.env*` and credential basenames such as `.netrc` are never jq paths.
- **Fail closed when the scan cannot follow the shell.** An unquoted `#`, `$'...'` or `$"..."` quoting, or an open quote gives no exemption. So does a jq command with `$(` or a backtick, or with `-f`/`--from-file`. A re-review showed that a comment or ANSI-C quote could hide `cat .key` inside the jq segment.
- **File operands stay targets.** Redirect targets, `--rawfile`/`--slurpfile` files, gh `--input`, and `@file` values are never exempt. A quoted jq binding can contain spaces, so counting whitespace-separated words can select the wrong file. Quote-aware binding analysis only adds file operands. It never selects the command or decides whether jq reads its program from a file.[^jq-paths]
- **Accepted residual:** a positional jq file operand that looks like a jq path (`jq . .key`) is allowed.
- **A variable file operand does not hide the query (2026-12-15).** After the query, a word that is one quoted variable plus a literal `/` suffix (`"$D"/out.json`, `"$D/out.json"`) is an input file. A bare `"$F"` stays uncertain, because it can expand to `-f`: jq then reads the query as a program file and prints its lines in compile errors. An unquoted `$D/x` stays uncertain, because it can split into options. It stays a target, so `jq -R . "$HOME/.env"` is still denied, but it no longer makes the query role uncertain. A replay of the 60 sensitive-file denials from 30 days of Claude sessions still blocked 30 before this rule and the template rule below, and 23 after; most of the 23 are real `.env` reads.
- **Template env files (2026-12-15).** A safe keyword (`example`, `sample`, `template`, `dist`, `defaults`) counts when it is one whole dot-separated part of the name, so `.env.template.development` passes. `.env.template-prod` and `.env.notsample` stay denied. A name whose last part is `local` (`.env.example.local`) is denied, because by dotenv convention a `.local` file holds real values. In `tilth_search`, a query uses its own glob or the top-level default. Do not apply the literal template exception to `.env.example.*`: the wildcard can select `.env.example.local`.

Gotcha: a non-jq command must give the same tokens as before. The scan splits only at characters that the tokenizer also splits on. The bats `guard` helper sends the event through an env var, and `guard_cmd` builds a Bash event from a `$'...'` string, so tests can hold single quotes.

[^jq-paths]: `agents/lib/sensitive-file-guard.js` (`shellSegments`, `jqKind`, `fileOperands`, `isJqPath`, `bashTargets`); `tests/sensitive-file-guard.bats` (jq tests).

_Source: PR #1669 review (CodeRabbit, Devin, two /age passes) · Updated: 2026-11-25._

### Tilth payload coverage (PR #891, merged)

An audit at base `f5d1e1d` found that both guards missed current `edits[].path` requests: historical `files[].path` fixtures passed without checking the active MCP contract.[^tilth-payload]

PR #891 (`fix/harness-guard-payloads`, commit `5b8bb72`) fixed both guards on `main`. Each guard now extracts every edit path and every `move_file` destination, and resolves a relative edit path against the tool request's `cwd`. The sensitive-file guard also strips selectors from tilth read paths, but preserves literal `#` characters in write paths.[^tilth-correction]

This distinction prevents a read selector from hiding a sensitive filename, and prevents a read-selector rule from changing a literal write target. Regression fixtures cover mixed batches, move destinations, selectors, and worktree escapes.[^tilth-fixture]

Status: merged and deployed on `main`. Keep parser fixtures aligned with the active MCP schema as it evolves, rather than a historical approximation.

[^tilth-payload]: Audit at `f5d1e1d`; `agents/lib/sensitive-file-guard.js:122-137`; `claude/hooks/worktree-guard.js:73-90` (pre-fix line numbers).
[^tilth-correction]: `agents/lib/sensitive-file-guard.js` (`editTargets`, `resolveTilthReadPath`); `claude/hooks/worktree-guard.js` (`editTargets`, `resolveEditPath`).
[^tilth-fixture]: `tests/sensitive-file-guard.bats`; `tests/hooks-blockers.bats`.

_Source: harness audit + PR #891 + worktree-git passthrough (session analytics 2026-09-09/10) · Updated: 2026-09-10 · Supersedes: unresolved-gap-only description._
