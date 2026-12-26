'use strict';
// search.js — reroute module: code/text search → tilth_search.
//
// The native Grep/Glob TOOLS deny (a hook's updatedInput cannot change the tool
// name, so there is no rewrite target). Shell grep/egrep/fgrep/rg/ag/ack DENY
// when they read files: a path operand, a `< file` input redirect, or a
// recursive search with no path (rg/ag/ack default to the cwd; grep with -r).
// A search that filters a pipe or a here-string (`git log | grep fix`) reads
// no file and runs unchanged, as do file-listing modes (`rg --files`, `ag -g`,
// `ack -f`). The deny names the tilth_search MCP tool; it does not depend on a
// tilth CLI.
//
// Searches can target scratch paths. Read-only searches can also target saved
// tool results or regular files of at most 16 KiB. A directory, a missing file, a
// recursive search with no file operand, an xargs feed, or a shell expansion
// keeps the deny. A variable that the same command sets to a literal absolute
// path counts as that path (shell.js, resolveAssigned).

const fs = require('fs');
const path = require('path');
const { detectResolved, commandWord, splitArgs, realFiles, pipedIn, inputFiles } = require('./shell');
const { isLiteralPath, allScratch, allSmallFiles, allToolResults, segWritesFile } = require('./exempt');

// Per-binary option grammar: which flags take a value, which flags make the
// search recursive, which supply the pattern (so every operand is a path), and
// which list files instead of searching them.
const BINS = {
  grep: {
    valuedShort: 'efmABCdD',
    valuedLong: ['--regexp', '--file', '--max-count', '--context', '--after-context',
      '--before-context', '--directories', '--devices', '--label', '--include',
      '--exclude', '--exclude-dir', '--binary-files'],
    recursive: ['-r', '-R', '--recursive', '--dereference-recursive'],
  },
  rg: {
    valuedShort: 'efgtTmABCjMrdE',
    valuedLong: ['--regexp', '--file', '--glob', '--iglob', '--type', '--type-not',
      '--type-add', '--type-clear', '--max-count', '--context', '--after-context',
      '--before-context', '--threads', '--max-columns', '--replace', '--max-depth',
      '--encoding', '--sort', '--sortr', '--colors', '--color', '--pre', '--pre-glob',
      '--max-filesize', '--engine'],
    recursive: 'always',
    listing: ['--files', '--type-list'],
  },
  ag: {
    valuedShort: 'ABCGgm',
    valuedLong: ['--file-search-regex', '--ignore', '--ignore-dir', '--context',
      '--after', '--before', '--max-count', '--depth', '--pager'],
    recursive: 'always',
    listing: ['-g', '--list-file-types'],
  },
  ack: {
    valuedShort: 'ABCm',
    valuedLong: ['--type', '--ignore-dir', '--ignore-file', '--match', '--context',
      '--after-context', '--before-context', '--max-count', '--output'],
    recursive: 'always',
    listing: ['-f', '-g', '--help-types'],
  },
};
BINS.egrep = BINS.grep;
BINS.fgrep = BINS.grep;
const PATTERN_FLAGS = ['-e', '-f', '--regexp', '--file'];

function fileGlob(file, cwd) {
  if (!cwd || !isLiteralPath(file) || path.isAbsolute(file) || file.includes('\\')) return '';
  try {
    const root = fs.realpathSync(cwd);
    // Check the literal operand first. Normalizing file/. would hide ENOTDIR.
    const target = `${root}/${file}`;
    if (!fs.statSync(target).isFile()) return '';
    // A symlink can point outside the checkout or name a file Tilth won't index.
    if (fs.realpathSync(target) !== path.normalize(target)) return '';
    // Tilth matches a bare basename at every depth. Anchor root files only.
    const glob = path.normalize(file);
    return glob.includes('/') ? glob : `/${glob}`;
  } catch {
    return '';
  }
}

function reason(label, pattern, targets, glob) {
  const q = pattern || '<pattern>';
  const scope = glob ? `,glob:${JSON.stringify(glob)}` : '';
  const where = targets && targets.length ? ` (${targets.join(', ')})` : '';
  return `Blocked: ${label} searches files${where} — use tilth_search, not a raw search tool.

tilth_search is AST-aware and far cheaper in context. Run instead:
  mcp__tilth__tilth_search(queries:[{query:${JSON.stringify(q)}${scope}}], cwd:"<checkout>")

${glob ? '' : 'Add glob:"*.rs" to a query to narrow it. '}Filters on command output (\`git log | grep fix\`) still run.`;
}

// The files a shell search reads, or null when it reads none.
function searchTargets(seg, spec, args, xargs) {
  const { flags, operands, options } = splitArgs(args, new Set(spec.valuedShort), new Set(spec.valuedLong));
  if ((spec.listing || []).some((f) => flags.has(f))) return null;
  const patternGiven = PATTERN_FLAGS.some((f) => flags.has(f));
  const pattern = patternGiven ? null : operands[0];
  const paths = patternGiven ? operands : operands.slice(1);
  const patternFiles = [];
  let grepRecursive = false;
  for (const [flag, value] of options) {
    if (value !== undefined && (flag === '-f' || flag === '--file')) patternFiles.push(value);
    if (spec === BINS.grep) {
      if (spec.recursive.includes(flag)) grepRecursive = true;
      if (flag === '-d' || flag === '--directories') grepRecursive = value === 'recurse';
    }
  }
  const targets = [...realFiles([...paths, ...patternFiles]), ...inputFiles(seg)];
  const stdinFed = pipedIn(seg) || seg.inputRedirects.length > 0;
  // Without a data operand, grep searches the working directory if its last
  // directory option enables recursion. Ripgrep uses stdin as data unless it
  // supplies patterns instead.
  const defaultDirectory = spec.recursive === 'always'
    ? !stdinFed || (spec === BINS.rg && patternFiles.includes('-'))
    : grepRecursive;
  if (defaultDirectory && !paths.length && !xargs) targets.push('.');
  const file = paths.length === 1 && targets.length === 1 && paths[0] === targets[0] ? paths[0] : null;
  return targets.length || xargs ? { targets, pattern, file } : null;
}

function detectSegs(segs, cwd) {
  for (const seg of segs) {
    const { word, args, xargs } = commandWord(seg.argv);
    const spec = word && Object.hasOwn(BINS, word) && BINS[word];
    if (!spec) continue;
    const hit = searchTargets(seg, spec, args, xargs);
    if (!hit) continue;
    if (!xargs && (allScratch(hit.targets, seg.cwd)
        || (!segWritesFile(seg, seg.cwd)
            && (allSmallFiles(hit.targets, seg.cwd) || allToolResults(hit.targets, seg.cwd))))) continue;
    const targets = xargs ? [...hit.targets, '(files from xargs)'] : hit.targets;
    const glob = !xargs && seg.cwd === cwd && fileGlob(hit.file, cwd);
    return { reason: reason(`\`${word}\``, hit.pattern, targets, glob), pattern: hit.pattern, module: 'search' };
  }
  return null;
}

function detect(toolName, input, cwd) {
  if (toolName !== 'Bash') return null;
  const root = cwd || process.cwd();
  return detectResolved((input && input.command) || '', root, (segs) => detectSegs(segs, root));
}

module.exports = { detect };
