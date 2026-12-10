'use strict';
const path = require('path');
const { isLiteralPath } = require('./exempt');

// ── Same-command literal variables ─────────────────────────────────────
//
// `S=/abs/dir; tail $S/run.log` names one file as surely as its literal
// spelling does. resolveAssigned gives such a `$NAME` / `${NAME}` its value, so
// the exemptions judge the real path. A rule that fails leaves the token as
// written, and a token with an expansion never passes an exemption:
//   1. The assignment is its own segment: only unquoted `NAME=value` words, no
//      command word, no redirect.
//   2. Nothing or `;`/newline precedes the segment, and `;` or `&&` follows it.
//      A pipeline, a background job, or `||` makes the assignment uncertain.
//   3. The value is a literal absolute path of plain path characters: no
//      expansion, glob, `~`, `..`, or blank (an unquoted `$NAME` splits there).
//   4. The name appears nowhere else as a word: no second assignment, `read`,
//      `export`, `for`, or `${NAME:=x}`. A name that the shell owns never counts.
//   5. The command has no group, subshell, substitution, compound command,
//      function, `eval`, `source`, `.`, or `IFS`. The lexer loses their scope.
//   6. Only segments after the assignment change, and only a `$NAME` or
//      `${NAME}` that ends the word or precedes `/`, `.`, or `-`. zsh reads
//      `$NAME:h` and `$NAME[1]` as operations on the value.
//   7. A segment with a `$` that is not an expansion keeps every token.
//   8. A here-doc body sent to an interpreter neither assigns nor changes.
//      `expand` runs after this step, so a `bash -c` string gets no pass of its
//      own, but a substituted outer token flows into it.

const SAFE_VALUE = /^\/[A-Za-z0-9_.\/@%+:,=-]*$/;
// Names that bash or zsh sets, ties, types, or guards. An assignment to one can
// fail (`UID`), and `$NAME` can return another value (`RANDOM`, `PWD` after cd).
const SHELL_OWNED = new Set(`_ IFS PWD OLDPWD PATH CDPATH HOME ENV REPLY reply UID EUID GID EGID PPID
  USERNAME RANDOM SRANDOM SECONDS LINENO OPTIND OPTARG OPTERR SHLVL HISTCMD HISTSIZE SAVEHIST TMOUT
  COLUMNS LINES FUNCNAME FUNCNEST GROUPS DIRSTACK PIPESTATUS SHELLOPTS MAPFILE COPROC ERRNO TTY ARGC
  MATCH MBEGIN MEND match mbegin mend status pipestatus argv path cdpath fpath manpath mailpath
  module_path fignore psvar watch signals options commands functions aliases galiases saliases
  parameters builtins reswords modules widgets keymaps funcstack functrace funcfiletrace
  funcsourcetrace dirstack history historywords jobdirs jobstates jobtexts nameddirs userdirs
  usergroups termcap terminfo langinfo errnos sysparams`.split(/\s+/));
const SHELL_OWNED_PREFIX = /^(?:BASH|ZSH|zsh_|EPOCH|COMP_)/;
const NO_RESOLVE_WORDS = new Set(['function', 'eval', 'source']);
const NO_RESOLVE_COMMANDS = new Set(['eval', 'source', '.']);
// One name, with the `$` or `${` before it and the `}` after it when present.
const WORD = /(\$\{?)?(?<![A-Za-z0-9_])([A-Za-z_][A-Za-z0-9_]*)(\})?/g;
// A plain use: `${NAME}` or `$NAME`, not after `$` (`$$` is the shell PID).
const USE = /(?<!\$)\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}(?![^A-Za-z0-9_\/.-])|([A-Za-z_][A-Za-z0-9_]*)(?![^\/.-]))/g;

function segTokens(seg) {
  return [...seg.argv, ...seg.redirectTargets, ...seg.inputTargets];
}

// Count each name in `tok` that is not a plain `$NAME` / `${NAME}` use.
function countWords(tok, into) {
  for (const m of tok.matchAll(WORD)) {
    if (m[1] === '$' || (m[1] === '${' && m[3] === '}')) continue;
    into.set(m[2], (into.get(m[2]) || 0) + 1);
  }
  return into;
}

function blocksResolution(seg, { ASSIGN, COMPOUND_WORDS, commandWord }) {
  const first = seg.argv.find((t) => !ASSIGN.test(t));
  return seg.group || COMPOUND_WORDS.has(first) || NO_RESOLVE_COMMANDS.has(commandWord(seg.argv).word)
    || seg.argv.some((t) => NO_RESOLVE_WORDS.has(t));
}

// Rules 1 and 2: an assignment-only segment in a certain position.
function assignsOnly(seg, next) {
  return !seg.heredoc && seg.argv.length > 0 && seg.assigns === seg.argv.length
    && seg.redirects.length === 0 && seg.inputRedirects.length === 0
    && (seg.sep === null || seg.sep === ';')
    && next !== undefined && (next.sep === ';' || next.sep === '&&');
}

// The segments of `parse` with each resolvable variable replaced by its value,
// or null when no token changes.
function resolveAssigned(segs, syntax) {
  if (segs.some((seg) => blocksResolution(seg, syntax))) return null;
  const seen = new Map(); // name → count of its words that are not a plain use
  for (const seg of segs) for (const tok of segTokens(seg)) countWords(tok, seen);
  if (seen.has('IFS')) return null; // an unquoted `$NAME` splits at IFS characters
  const values = new Map();
  let changed = false;
  const substitute = (tok) => {
    const next = tok.replace(USE, (use, braced, bare) => values.get(braced || bare) ?? use);
    if (next !== tok) changed = true;
    return next;
  };
  const out = segs.map((seg, k) => {
    const resolved = values.size > 0 && !seg.heredoc && !seg.literalDollar
      ? { ...seg, argv: seg.argv.map(substitute), redirectTargets: seg.redirectTargets.map(substitute), inputTargets: seg.inputTargets.map(substitute) }
      : seg;
    if (!assignsOnly(seg, segs[k + 1])) return resolved;
    for (const tok of seg.argv) {
      const eq = tok.indexOf('=');
      const name = tok.slice(0, eq);
      const value = tok.slice(eq + 1);
      if (SAFE_VALUE.test(value) && isLiteralPath(value) && path.isAbsolute(value)
          && !SHELL_OWNED.has(name) && !SHELL_OWNED_PREFIX.test(name)
          && seen.get(name) === countWords(tok, new Map()).get(name)) values.set(name, value);
    }
    return resolved;
  });
  return changed ? out : null;
}

module.exports = resolveAssigned;
