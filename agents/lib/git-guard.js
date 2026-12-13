#!/usr/bin/env node
// git-guard.js — PreToolUse guard (harness-agnostic hook).
//
// Blocks destructive git ops that silently discard uncommitted work — but
// ONLY when the targeted paths actually have uncommitted changes. A clean
// tree has nothing to lose, so the op is allowed and the guard never nags.
//
// Caught: `git checkout -- <path>` / `git checkout .` / `git checkout -f` /
//         `git checkout <tree-ish> <path>`, `git restore <path>`,
//         `git switch -f` / `--discard-changes`, `git reset --hard`,
//         `git clean -f` / `--force`.
// Allowed: `git checkout <branch>` (a real branch switch), `checkout -b <new>`
//          (branch creation), `git restore --staged <path>` (unstage-only —
//          worktree untouched), and every destructive verb when the relevant
//          paths are clean.
//
// Known limitation: git aliases are matched by their literal subcommand name,
// not expanded — `git co -- <path>` (alias co=checkout) is NOT caught. Agents
// emit canonical subcommands in practice, and expanding aliases would cost a
// `git config` probe per check; documented here rather than fixed.
//
// This exists because `git checkout -- file` resets the WHOLE file to its
// committed state — used to "undo one edit", it wipes all uncommitted work
// in that file with no recovery. The escape hatch is in the message:
// commit/stash first (recoverable), or undo a single edit with Edit instead.
//
// Self-contained: reads the PreToolUse event JSON on stdin and, when the
// command is destructive against a dirty tree, emits a `deny` decision on
// stdout. Allow = exit 0 with no stdout. Works for BOTH Claude and Codex —
// their PreToolUse deny shape is the identical
// `hookSpecificOutput.permissionDecision: "deny"`, and both route shell
// through the `Bash` tool with `tool_input.command` (verified:
// developers.openai.com/codex/hooks). The dirty-tree check runs against the
// event's `cwd` (both harnesses provide it), falling back to process.cwd().
//
// Enforced by default (opt-out):
//   CLAUDE_GIT_GUARD=0|false|off|no   → disable entirely

const { execSync } = require('child_process');
const os = require('os');
const path = require('path');

function isDisabled() {
  const v = (process.env.CLAUDE_GIT_GUARD || '').trim().toLowerCase();
  return v === '0' || v === 'false' || v === 'off' || v === 'no';
}

// Tokenize a command line into segments split on UNQUOTED shell operators
// (`;`, `|`, `||`, `&`, `&&`, newline, `(`, `)`), each segment a list of
// tokens with surrounding quotes removed and backslash escapes resolved. This
// is a deliberately small, conservative shell-ish lexer — enough to keep
// quoted / space-containing pathspecs (`git checkout -- "my file.txt"`) and
// quoted operators (`env X='a|b' git reset --hard`) from slipping past the
// guard by being mis-split on whitespace or on operator chars inside quotes.
// NOT a full POSIX parser: no `$(...)` / `${...}` expansion, no here-docs, no
// globbing — those fall through and fail open like any other unrecognized
// shape (a guard must never become a denial-of-service).
function tokenizeSegments(command) {
  const segments = [];
  let tokens = [];
  let cur = '';
  let hasTok = false; // an in-progress token exists (so "" survives as a token)
  const endTok = () => { if (hasTok) { tokens.push(cur); cur = ''; hasTok = false; } };
  const endSeg = () => { endTok(); segments.push(tokens); tokens = []; };
  let i = 0;
  const n = command.length;
  while (i < n) {
    const c = command[i];
    if (c === '\\') { // backslash escape outside quotes → next char is literal
      if (i + 1 < n) { cur += command[i + 1]; hasTok = true; i += 2; } else i += 1;
      continue;
    }
    if (c === "'") { // single quotes: everything literal up to the next '
      hasTok = true; i += 1;
      while (i < n && command[i] !== "'") { cur += command[i]; i += 1; }
      i += 1;
      continue;
    }
    if (c === '"') { // double quotes: backslash escapes " \ $ `
      hasTok = true; i += 1;
      while (i < n && command[i] !== '"') {
        if (command[i] === '\\' && i + 1 < n && /["\\$`]/.test(command[i + 1])) {
          cur += command[i + 1]; i += 2;
        } else { cur += command[i]; i += 1; }
      }
      i += 1;
      continue;
    }
    if (c === ' ' || c === '\t') { endTok(); i += 1; continue; }
    if (c === '\n' || c === ';' || c === '(' || c === ')') { endSeg(); i += 1; continue; }
    if (c === '|' || c === '&') { // a run of | / & is one operator boundary
      endSeg(); i += 1;
      while (i < n && (command[i] === '|' || command[i] === '&')) i += 1;
      continue;
    }
    cur += c; hasTok = true; i += 1;
  }
  endSeg();
  return segments;
}

// Leading `sudo`/`env`, then the git global options that take a value, so the
// real subcommand is found whether or not `-C <dir>` / `-c k=v` precede it.
// After an `env` prefix, also skip `VAR=value` assignment tokens
// (`env GIT_PAGER=cat git …`) so the wrapped git invocation is still found.
function gitArgs(tokens) {
  let i = 0;
  while (i < tokens.length && (tokens[i] === 'sudo' || /(^|\/)env$/.test(tokens[i]))) {
    const wasEnv = /(^|\/)env$/.test(tokens[i]);
    i++;
    if (wasEnv) {
      while (i < tokens.length && /^[A-Za-z_][A-Za-z0-9_]*=/.test(tokens[i])) i++;
    }
  }
  // `wt-git <path> <git-args>` runs `git -C <path> <git-args>`.
  if (i < tokens.length && /(^|\/)wt-git$/.test(tokens[i])) {
    return i + 1 < tokens.length ? ['-C', tokens[i + 1], ...tokens.slice(i + 2)] : null;
  }
  if (i >= tokens.length || !/(^|\/)git$/.test(tokens[i])) return null;
  return tokens.slice(i + 1);
}

// The `-C <dir>` values among the leading git global options, in order.
function globalDirs(args) {
  const dirs = [];
  let j = 0;
  while (j < args.length && args[j].startsWith('-')) {
    if (args[j] === '-C') { if (j + 1 < args.length) dirs.push(args[j + 1]); j += 2; }
    else if (args[j] === '-c') j += 2;
    else j += 1;
  }
  return dirs;
}

function subcommand(args) {
  let j = 0;
  while (j < args.length && args[j].startsWith('-')) {
    if (args[j] === '-C' || args[j] === '-c') j += 2;
    else j += 1;
  }
  return { sub: args[j], rest: args.slice(j + 1) };
}

function pathsAfterDashDash(arr) {
  const k = arr.indexOf('--');
  return k >= 0 ? arr.slice(k + 1) : null;
}

// Returns { reason, paths } when the segment is destructive-to-uncommitted,
// else null. `paths === null` means "whole tree" (reset --hard / clean).
// `paths` as a list means scope the dirty check to those pathspecs.
// `tokens` is one segment's already-tokenized, quote-stripped args.
function classify(tokens) {
  const args = gitArgs(tokens);
  if (!args) return null;
  const hit = classifyArgs(args);
  return hit ? { ...hit, dirs: globalDirs(args) } : null;
}

function classifyArgs(args) {
  const { sub, rest } = subcommand(args);
  if (!sub) return null;

  if (sub === 'restore') {
    // `git restore --staged <path>` (without `--worktree`) only unstages — the
    // worktree copy survives — so it is non-destructive and must not nag.
    const staged = rest.includes('--staged') || rest.includes('-S');
    const worktree = rest.includes('--worktree') || rest.includes('-W');
    if (staged && !worktree) return null;
    const dd = pathsAfterDashDash(rest);
    const paths = dd || rest.filter((a) => !a.startsWith('-'));
    return { reason: 'git restore discards uncommitted changes', paths };
  }
  if (sub === 'reset' && rest.includes('--hard')) {
    return { reason: 'git reset --hard discards all uncommitted changes', paths: null };
  }
  if (sub === 'clean' && rest.some((a) => /^-[a-zA-Z]*f/.test(a) || a === '--force')) {
    return { reason: 'git clean -f deletes untracked files', paths: null };
  }
  if (sub === 'switch' && rest.some((a) => a === '-f' || a === '--force' || a === '--discard-changes')) {
    return { reason: 'git switch --discard-changes discards uncommitted changes', paths: null };
  }
  if (sub === 'checkout') {
    const dd = pathsAfterDashDash(rest);
    if (dd) return { reason: 'git checkout -- <path> discards uncommitted changes', paths: dd };
    if (rest.includes('.')) return { reason: 'git checkout . discards uncommitted changes', paths: ['.'] };
    if (rest.some((a) => a === '-f' || a === '--force')) {
      return { reason: 'git checkout -f discards uncommitted changes', paths: null };
    }
    // `git checkout <tree-ish> <path>...` (no `--`): a tree-ish followed by one
    // or more pathspecs restores those paths from the tree-ish, discarding
    // their uncommitted changes — same effect as `checkout -- <path>`. A lone
    // non-flag arg (`git checkout <branch>`) is a branch switch, and `-b`/`-B`/
    // `--orphan` create a branch, so both are left alone. Telling a lone
    // pathspec from a branch name needs a ref probe, so that ambiguous
    // single-arg case stays allowed rather than nagging on every branch switch.
    const branchCreating = rest.some((a) => a === '-b' || a === '-B' || a === '--orphan');
    const operands = rest.filter((a) => !a.startsWith('-'));
    if (!branchCreating && operands.length >= 2) {
      return { reason: 'git checkout <tree-ish> <path> discards uncommitted changes', paths: operands.slice(1) };
    }
    // Otherwise a branch switch — not destructive to the working tree.
  }
  return null;
}

// Every destructive segment, in order. The preceding `cd` targets are carried
// on the hit as the leading entries of `dirs`, in order, so the dirty check
// runs against the directory git actually operates in. `cd a && cd ../b`
// resolves `../b` against `a`; an absolute target resets the chain.
function classifyAll(command) {
  const hits = [];
  let cds = [];
  for (const tokens of tokenizeSegments(command)) {
    if (tokens[0] === 'cd') {
      const target = tokens.slice(1).find((t) => t !== '--');
      cds = target === undefined ? ['~'] : [...cds, target];
      continue;
    }
    const hit = classify(tokens);
    if (hit) hits.push(cds.length ? { ...hit, dirs: [...cds, ...hit.dirs] } : hit);
  }
  return hits;
}

function classifyCommand(command) {
  return classifyAll(command)[0] || null;
}

function resolveDirs(cwd, dirs) {
  let dir = cwd || process.cwd();
  for (const d of dirs || []) {
    const expanded = d === '~' || d.startsWith('~/') ? path.join(os.homedir(), d.slice(1)) : d;
    dir = path.resolve(dir, expanded);
  }
  return dir;
}

function pathsDirty(cwd, paths) {
  try {
    const spec =
      paths && paths.length
        ? ' -- ' + paths.map((p) => `'${p.replace(/'/g, "'\\''")}'`).join(' ')
        : '';
    const out = execSync('git status --porcelain' + spec, {
      cwd,
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'ignore'],
    });
    return out.trim().length > 0;
  } catch {
    return false; // not a git repo / git unavailable → never block
  }
}

// The user-facing block message. `command` is the offending command line.
function denyReason(command, hit) {
  return `Blocked: destructive git op against a dirty working tree.

  ${command}

${hit.reason}, and \`git status\` shows uncommitted changes there that are not
staged or committed anywhere — they would be unrecoverable. This is exactly how
working-tree work gets wiped by a whole-file revert.

Before re-running:
  • To undo one edit, use a targeted Tilth edit instead of a whole-file revert.
  • To preserve the work, commit it (git add -p && git commit) or git stash first.
  • To discard work, preserve it first so recovery remains possible.

If no compliant route works, ask the user for explicit approval before changing guard controls.
If no user can answer, as in a sub-agent or an unattended run, report the block to the caller and finish the rest.`;
}

// True when the Bash command should be blocked given the working tree.
// Pure over (command, cwd) — the unit-testable core the adapters call.
// Returns the classify hit when it should block, else null.
function shouldBlock(command, cwd) {
  for (const hit of classifyAll(command || '')) {
    if (pathsDirty(resolveDirs(cwd, hit.dirs), hit.paths)) return hit;
  }
  return null;
}

// Environment-driven entry point. Invoke this via
//   node -e 'require("…/git-guard.js").cliCheck()'
// so the block decision and deny-reason text live here once instead of being
// copied into an adapter's inline `node -e` script. Reads the command + cwd
// from the environment; on a block writes the reason to stdout and exits 7,
// else exits 0. Any throw → the caller's `2>/dev/null` + rc check fails open.
//
// No file in this repository calls it. The Copilot adapter was the caller, and
// dotfiles no longer ships it. Sync leaves a deployed copy of that adapter in
// place, and the copy loads this file from the checkout. Keep the export and
// the exit codes; tests/git-guard.bats holds the contract.
function cliCheck() {
  const command = process.env.GIT_GUARD_COMMAND;
  const cwd = process.env.GIT_GUARD_CWD;
  const hit = shouldBlock(command, cwd);
  if (hit) { process.stdout.write(denyReason(command, hit)); process.exit(7); }
  process.exit(0);
}

function main() {
  let stdin = '';
  process.stdin.on('data', (chunk) => { stdin += chunk; });
  process.stdin.on('end', () => {
    if (isDisabled()) return; // allow
    let event;
    try {
      event = JSON.parse(stdin);
    } catch {
      return; // fail-open on malformed input
    }
    if ((event.tool_name || '') !== 'Bash') return; // allow non-shell tools
    const command = ((event.tool_input && event.tool_input.command) || '').trim();
    const cwd = event.cwd || process.cwd();
    const hit = shouldBlock(command, cwd);
    if (!hit) return; // allow
    process.stdout.write(JSON.stringify({
      hookSpecificOutput: {
        hookEventName: 'PreToolUse',
        permissionDecision: 'deny',
        permissionDecisionReason: denyReason(command, hit),
      },
    }));
  });
}

if (require.main === module) main();

// Exported for unit tests. cliCheck is also an entry point (see above).
module.exports = { classify, classifyCommand, pathsDirty, shouldBlock, denyReason, isDisabled, cliCheck };
