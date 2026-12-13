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
//   4. The name appears nowhere else as a word or as the tail of an option
//      word (`wait -pNAME`), and each builtin that writes a variable has a
//      known target. A name that the shell owns never counts.
//   5. The command has no group, subshell, substitution, compound command,
//      function, `eval`, `source`, `.`, or `IFS`. The lexer loses their scope.
//      The command also has no arithmetic and no `$'…'` string. Arithmetic can
//      assign any name, and the string can spell that name out of sight.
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
const DECLARATIONS = new Set(['declare', 'export', 'local', 'readonly', 'typeset']);
const SWITCH = /^(?:--|[-+][A-Za-z]+)$/;
// Only plain text, literal percent, string conversions, and simple whitespace escapes.
const TEXT_FORMAT = /^(?:[A-Za-z0-9 _.,:/+-]|%[%s]|\\[nrt])*$/;
// One name, with the `$` or `${` before it and the `}` after it when present.
const WORD = /(\$\{?)?(?<![A-Za-z0-9_])([A-Za-z_][A-Za-z0-9_]*)(\})?/g;
// A plain use: `${NAME}` or `$NAME`, not after `$` (`$$` is the shell PID).
const USE = /(?<!\$)\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}(?![^A-Za-z0-9_\/.-])|([A-Za-z_][A-Za-z0-9_]*)(?![^\/.-]))/g;
// Arithmetic outside `((…))`, which the lexer marks as a group: a test with a
// number operator or with `-v NAME[…]`, a subscript, a substring offset, and a
// numeric declaration. The offset and the subscript follow the parameter name.
const ARITH_TEST = /^-(?:eq|ne|lt|le|gt|ge)$/;
const TEST_COMMANDS = new Set(['[', 'test']);
const ARITH_EXPANSION = /\$\{[#!=~^+]*(?:[A-Za-z_][A-Za-z0-9_]*|[0-9]+|[@*?$-])?(?:\[|:(?![-=?+]))|\$[A-Za-z_][A-Za-z0-9_]*\[/;
const SUBSCRIPT_WORD = /^[A-Za-z_][A-Za-z0-9_]*\[/;
const NUMERIC_ATTRIBUTE = /^[-+][A-Za-z]*[iEF]/;
const LET_NUMBER = /^[A-Za-z_][A-Za-z0-9_]*=\d+$/;

function segTokens(seg) {
  return [...seg.argv, ...seg.redirectTargets, ...seg.inputTargets];
}

// Count each name in `tok` that is not a plain `$NAME` / `${NAME}` use. An
// option can carry a name with no word boundary (`wait -pNAME`), so each tail
// of an option word counts too.
function countWords(tok, into) {
  const add = (name) => into.set(name, (into.get(name) || 0) + 1);
  for (const m of tok.matchAll(WORD)) {
    if (m[1] === '$' || (m[1] === '${' && m[3] === '}')) continue;
    add(m[2]);
  }
  if (/^[-+][A-Za-z0-9_]+$/.test(tok)) {
    for (let k = 2; k < tok.length; k++) if (/[A-Za-z_]/.test(tok[k])) add(tok.slice(k));
  }
  return into;
}

// The names that `read`, `mapfile`, or `readarray` can write. Bash and zsh
// disagree on which read options consume the next word. An unclassified word
// can still be a target. Array options can carry a name.
function readTargets(word, args) {
  const valued = word === 'read' ? /^-[ers]*([aAdinNptu])(.*)$/s : /^-t*([cdnOsu])(.*)$/s;
  const switches = word === 'read' ? /^-[ers]+$/ : /^-t+$/;
  const names = [];
  for (let i = 0; i < args.length; i++) {
    const arg = args[i];
    if (arg === '--') return names.concat(args.slice(i + 1));
    if (!arg.startsWith('-')) return names.concat(args.slice(i));
    const opt = valued.exec(arg);
    if (opt) {
      const value = opt[2] || args[++i] || '';
      const possibleReadName = word === 'read' && !opt[2] && !/^\d+$/.test(value);
      if (opt[1] === 'a' || opt[1] === 'A' || possibleReadName) names.push(value);
    } else if (!switches.test(arg)) return [arg];
  }
  return names;
}

// Return the names a builtin can write. The caller rejects any non-identifier,
// so `['']` means that the target is unknown.
function mutationTargets({ word, args }) {
  const [first = '', second = ''] = args;
  if (word === 'printf') {
    const names = [];
    let i = 0;
    if (first.startsWith('-v')) {
      names.push(first.slice(2) || second);
      i = first === '-v' ? 2 : 1;
    }
    if (args[i] === '--') i++;
    else if (args[i]?.startsWith('-')) return [''];
    // The format itself can name another destination via %n. Reject unproven formats.
    return i < args.length && TEXT_FORMAT.test(args[i]) ? names : [''];
  }
  if (word === 'getopts') return first === '--' ? args.slice(1, 3) : args.slice(1, 2);
  if (word === 'unset') return args.filter((t) => !SWITCH.test(t));
  // `let` is arithmetic. Only `NAME=<digits>` reads no other name.
  if (word === 'let') return args.map((t) => (LET_NUMBER.test(t) ? t.slice(0, t.indexOf('=')) : ''));
  if (word === 'integer' || word === 'float') return [''];
  if (DECLARATIONS.has(word)) {
    // A numeric attribute makes each value an arithmetic expression.
    if (args.some((t) => NUMERIC_ATTRIBUTE.test(t))) return [''];
    const nameref = ['declare', 'local', 'typeset'].includes(word) && args.some((t) => /^-[A-Za-z]*n[A-Za-z]*$/.test(t));
    return args.filter((t) => !SWITCH.test(t)).flatMap((t) => {
      const eq = t.indexOf('=');
      if (eq < 0) return [t];
      const name = t.slice(0, eq).replace(/\+$/, '');
      return nameref ? [name, t.slice(eq + 1)] : [name];
    });
  }
  return word === 'read' || word === 'mapfile' || word === 'readarray' ? readTargets(word, args) : [];
}

function blocksResolution(seg, word, { ASSIGN, COMPOUND_WORDS }) {
  const first = seg.argv.find((t) => !ASSIGN.test(t)) || '';
  return seg.group || COMPOUND_WORDS.has(first) || NO_RESOLVE_COMMANDS.has(word)
    || seg.argv.some((t) => NO_RESOLVE_WORDS.has(t)) || SUBSCRIPT_WORD.test(first)
    || segTokens(seg).some((t) => ARITH_TEST.test(t) || ARITH_EXPANSION.test(t));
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
  const seen = new Map(); // names mentioned as words or as builtin targets
  let inTest = false; // inside `[[ … ]]`, which `&&` and `||` split into segments
  for (const seg of segs) {
    const command = syntax.commandWord(seg.argv);
    if (command.word === '[[') inTest = true;
    const subscriptTest = (inTest || TEST_COMMANDS.has(command.word)) && seg.argv.includes('-v');
    if (subscriptTest || blocksResolution(seg, command.word, syntax)) return null;
    if (seg.argv.includes(']]')) inTest = false;
    for (const name of mutationTargets(command)) {
      if (!syntax.NAME_ONLY.test(name)) return null;
      countWords(name, seen); // an option can carry a name without a word boundary
    }
    for (const tok of segTokens(seg)) countWords(tok, seen);
  }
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
