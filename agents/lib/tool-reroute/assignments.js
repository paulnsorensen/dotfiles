'use strict';
const path = require('path');
const { isLiteralPath, tmpdirRoot } = require('./exempt');

// ── Same-command literal variables ─────────────────────────────────────
//
// Track plain path assignments without evaluating shell code. A name must have
// no other binding or use as a builtin target. Unknown effects clear the
// values. After a conditional assignment they last only in its && chain.
// A derived interpreter segment does not get a pass of its own.
const SAFE_VALUE = /^(?:\/|[A-Za-z0-9_.])[A-Za-z0-9_.\/@%+:,=-]*$/;
const PATH_REF = /^\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))([/.-][A-Za-z0-9_.\/@%+:,=-]*)?$/;
const MKTEMP = /^[ \t]*([A-Za-z_][A-Za-z0-9_]*)=\$\(mktemp( -d)?\)[ \t]*&&[ \t]*/;
// Names that bash or zsh sets, ties, types, or guards. An assignment to one can
// fail (`UID`), and `$NAME` can return another value (`RANDOM`, `PWD` after cd).
const SHELL_OWNED = new Set(`_ IFS TMPDIR PWD OLDPWD PATH CDPATH HOME ENV REPLY reply UID EUID GID EGID PPID
  USERNAME RANDOM SRANDOM SECONDS LINENO OPTIND OPTARG OPTERR SHLVL HISTCMD HISTSIZE SAVEHIST TMOUT KEYTIMEOUT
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

function shellOwned(name) {
  return SHELL_OWNED.has(name) || SHELL_OWNED_PREFIX.test(name);
}
function segTokens(seg) {
  return [...seg.argv, ...seg.redirectTargets, ...seg.inputTargets];
}

// Count each name in `tok` that is not a plain `$NAME` / `${NAME}` use. An
// option can carry a name with no word boundary (`wait -pNAME`), so each tail
// of an option word counts too. Reject oversized options before hashing tails.
function countWords(tok, into) {
  const option = /^[-+][A-Za-z0-9_]+$/.test(tok);
  if (option && tok.length > 256) return null;
  const add = (name) => into.set(name, (into.get(name) || 0) + 1);
  for (const m of tok.matchAll(WORD)) {
    if (m[1] === '$' || (m[1] === '${' && m[3] === '}')) continue;
    add(m[2]);
  }
  if (option) {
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
      if (!isLiteralPath(value)) return ['']; // splitting can move the target
      const possibleReadName = word === 'read' && !opt[2] && !/^\d+$/.test(value);
      if (opt[1] === 'a' || opt[1] === 'A' || possibleReadName) names.push(value);
    } else if (!switches.test(arg)) return [arg];
  }
  return names;
}

// Return the known targets, [] for no writes, or null for an unclassified
// command. A non-identifier target still prevents resolution of the whole line.
function mutationTargets({ word, args }, { SHELL_STATE_KEEPERS }) {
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
  if (word === 'getopts') {
    if (!isLiteralPath(first)) return ['']; // the option string can split into a target
    return first === '--' ? args.slice(1, 3) : args.slice(1, 2);
  }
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
  if (word === 'read' || word === 'mapfile' || word === 'readarray') return readTargets(word, args);
  if (word === 'wait' && first.startsWith('-p') && args.length === (first === '-p' ? 2 : 1)) {
    return [first.slice(2) || second];
  }
  if (TEST_COMMANDS.has(word) || word === '[[') {
    // Word splitting can supply a different test operator. Trust only a
    // literal unary string or file test with its expected closing bracket.
    const closed = word === 'test' ? args.length === 2
      : args.length === 3 && args[2] === (word === '[' ? ']' : ']]');
    return closed && /^-[nzfd]$/.test(first) && isLiteralPath(second) ? [] : null;
  }
  return word === 'cd' || SHELL_STATE_KEEPERS.has(word) ? [] : null;
}

// commandWord strips paths, wrappers and assignment prefixes. Only carry
// values through a literal command or a transparent builtin invocation.
function preservesValues(seg, { word, args }, targets) {
  if (!word) {
    return (seg.argv.length === 0 && !seg.redirects.length && !seg.inputRedirects.length)
      || (seg.argv[0] === 'command' && ['-v', '-V'].includes(seg.argv[1]));
  }
  if (!targets || targets.some(shellOwned)) return false;
  const index = seg.argv.length - args.length - 1;
  return seg.argv[index] === word
    && seg.argv.slice(0, index).every((t) => ['builtin', 'command', '-p', '--'].includes(t));
}
function blocksResolution(seg, word, { ASSIGN, COMPOUND_WORDS }) {
  const first = seg.argv.find((t) => !ASSIGN.test(t)) || '';
  return seg.group || COMPOUND_WORDS.has(first) || NO_RESOLVE_COMMANDS.has(word)
    || seg.argv.some((t) => NO_RESOLVE_WORDS.has(t)) || SUBSCRIPT_WORD.test(first)
    || segTokens(seg).some((t) => ARITH_TEST.test(t) || ARITH_EXPANSION.test(t));
}

// An assignment after && can be skipped. Only its && continuation can use it.
function assignsOnly(seg, next) {
  return !seg.heredoc && seg.argv.length > 0 && seg.assigns === seg.argv.length
    && seg.redirects.length === 0 && seg.inputRedirects.length === 0
    && (seg.sep === null || seg.sep === ';' || seg.sep === '&&')
    && next !== undefined && (next.sep === '&&' || (seg.sep !== '&&' && next.sep === ';'));
}

function safePath(value) {
  return SAFE_VALUE.test(value) && isLiteralPath(value);
}

function privateTmpdir(seen) {
  const value = process.env.TMPDIR || '';
  return !seen.has('TMPDIR') && value.startsWith('/') && safePath(value) && tmpdirRoot() ? value : null;
}

// A successful mktemp creates a fresh object in the private root. Record only
// the immediate operand, and only for the scratch check. No pathname exists
// yet that could pass a size, saved-result, or device check.
function mktempTarget(seg, { name, directory }, seen) {
  if (shellOwned(name) || seen.has(name) || seg.inputRedirects.length) return null;
  const [word, arg] = seg.argv;
  const read = word === 'cat' && seg.argv.length === 2 && !seg.redirects.length;
  const write = word === 'echo' && seg.redirects.length === 1 && seg.redirects[0] === '>'
    && seg.redirectTargets.length === 1 && seg.argv.every((t) => !t.includes('$'));
  if (!read && !write) return null;
  const target = read ? arg : seg.redirectTargets[0];
  if (seg.literalDollars?.has(target)) return null;
  const ref = PATH_REF.exec(target);
  if (!ref || (ref[1] || ref[2]) !== name) return null;
  const suffix = ref[3] || '';
  return (directory ? suffix.startsWith('/') && safePath(suffix) : !suffix) ? target : null;
}

// The segments of parse with resolvable variables replaced, or null when no
// exemption input changes. The raw parse still feeds the first detection pass.
function resolveAssigned(command, syntax) {
  const prefix = MKTEMP.exec(command);
  const segs = syntax.parse(prefix ? command.slice(prefix[0].length) : command);
  // An asynchronous list can put its entire && / || chain in a subshell.
  if (segs.some((seg) => seg.sep === '&')) return null;
  const seen = new Map(); // names mentioned as words or as builtin targets
  const preserves = new Set();
  let inTest = false; // inside `[[ … ]]`, which && and || split into segments
  for (const seg of segs) {
    const cmd = syntax.commandWord(seg.argv);
    if (cmd.word === '[[') inTest = true;
    const subscriptTest = (inTest || TEST_COMMANDS.has(cmd.word)) && seg.argv.includes('-v');
    if (subscriptTest || blocksResolution(seg, cmd.word, syntax)) return null;
    if (seg.argv.includes(']]')) inTest = false;
    const targets = mutationTargets(cmd, syntax);
    if (preservesValues(seg, cmd, targets)) preserves.add(seg);
    for (const name of targets ?? []) {
      if (!syntax.NAME_ONLY.test(name)) return null;
      countWords(name, seen);
    }
    for (const tok of segTokens(seg)) if (!countWords(tok, seen)) return null;
  }
  if (seen.has('IFS')) return null; // an unquoted dollar splits at IFS characters
  const tmpdir = privateTmpdir(seen);
  if (prefix) {
    const freshScratch = tmpdir && segs[0] && mktempTarget(segs[0], { name: prefix[1], directory: prefix[2] }, seen);
    if (!freshScratch) return null;
    segs[0].freshScratch = freshScratch;
    return segs;
  }

  const values = new Map();
  if (tmpdir) values.set('TMPDIR', tmpdir);
  const conditional = new Set();
  const clear = () => { values.clear(); conditional.clear(); };
  let changed = false;
  for (let i = 0; i < segs.length; i++) {
    const seg = segs[i];
    if (seg.sep !== '&&') {
      for (const name of conditional) values.delete(name);
      conditional.clear();
    }
    if (assignsOnly(seg, segs[i + 1])) {
      // Read each RHS from the state before this segment. An absolute path
      // cannot act as arithmetic, but a relative value can.
      const assignments = seg.argv.map((tok) => {
        const eq = tok.indexOf('=');
        const name = tok.slice(0, eq);
        const raw = tok.slice(eq + 1);
        const value = seg.literalDollars?.has(tok) ? raw : pathUse(raw, values);
        return { tok, name, value };
      });
      if (assignments.some(({ name, value }) => shellOwned(name) || !safePath(value))) {
        clear();
        continue;
      }
      if (assignments.some(({ value }) => !path.isAbsolute(value))) {
        clear();
        if (assignments.length !== 1) continue;
      }
      for (const { tok, name, value } of assignments) {
        if (seen.get(name) !== countWords(tok, new Map()).get(name)) continue;
        values.set(name, value);
        if (seg.sep === '&&') conditional.add(name);
      }
      continue;
    }
    if (values.size && !seg.heredoc) {
      const { word } = syntax.commandWord(seg.argv);
      const shellString = syntax.INTERPRETERS.has(word)
        ? seg.argv.findIndex((arg) => /^-[A-Za-z]*c[A-Za-z]*$/.test(arg)) : -1;
      for (const tokens of [seg.argv, seg.redirectTargets, seg.inputTargets]) {
        for (let j = 0; j < tokens.length; j++) {
          const tok = tokens[j];
          if (!tok.includes('$') || seg.literalDollars?.has(tok)) continue;
          const next = tokens === seg.argv && shellString >= 0 && j === shellString + 1
            ? scriptUse(tok, values) : pathUse(tok, values);
          if (next !== tok) {
            tokens[j] = next;
            changed = true;
          }
        }
      }
    }
    // Expansion happens before the command can change shell variables.
    if (!preserves.has(seg)) clear();
  }
  return changed ? segs : null;
}

function pathUse(tok, values) {
  const ref = PATH_REF.exec(tok);
  const value = ref && values.get(ref[1] || ref[2]);
  const expanded = value && value + (ref[3] || '');
  return expanded && safePath(expanded) ? expanded : tok;
}

// Keep the existing absolute reference in an outer shell command string.
function scriptUse(tok, values) {
  if (tok.indexOf('$') !== tok.lastIndexOf('$')) return tok;
  return tok.replace(USE, (use, braced, bare) => {
    const value = values.get(braced || bare);
    return value?.startsWith('/') ? value : use;
  });
}

module.exports = resolveAssigned;
