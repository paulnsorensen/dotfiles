// PreToolUse cannot hold a lock during the command. Require a real launcher
// around each build/test segment, without granting permission to anything.
'use strict';

const fs = require('node:fs');
const { commands, commandWord } = require('./tool-reroute/shell');

// Shell keywords that precede a command in the same segment.
const KEYWORDS = ['if', 'then', 'elif', 'else', 'while', 'until', 'do', '!', '{'];

function unwrap(argv) {
  let command = commandWord(argv);
  while ([...KEYWORDS, 'eatmydata', 'rtk', 'sccache'].includes(command.word)) {
    command = commandWord(command.args);
  }
  return command;
}

// The script that a shell invocation runs, or '' when it runs inline code.
function shellScript(args) {
  let k = 0;
  while (k < args.length && /^[-+]/.test(args[k])) {
    const option = args[k];
    k += 1;
    if (option === '--') break;
    // -c and -s take commands from a string or stdin. Behind the launcher,
    // the other hooks cannot see those commands.
    if (/^-[A-Za-z]*[cs]/.test(option)) return '';
    // Each o or O in an option cluster takes the next argument as its value.
    if (/^[-+][A-Za-z]+$/.test(option)) k += (option.match(/[oO]/g) ?? []).length;
    else if (['--rcfile', '--init-file'].includes(option)) k += 1;
  }
  return args[k] ?? '';
}

function heavy({ word, args }) {
  if (!word || ['--help', '--version', '-h'].includes(args[0])) return false;
  const has = (...verbs) => args.some(arg => verbs.includes(arg));
  switch (word) {
    case 'just':
      if (['--list', '-l', '--summary', '--show', '-s', '--dry-run', '-n'].includes(args[0])) return false;
      if (args[0] === 'check' && args[1] === '--plan' && args.length === 2) return false;
      return args.some(arg => /^(all|build|check|ci|gate|lint|test|smoke|verify|bench|release)([-:]|$)/.test(arg));
    case 'cargo':
      if (args[0] === 'help') return false;
      return has('build', 'b', 'check', 'c', 'test', 't', 'nextest', 'clippy', 'bench', 'run', 'r', 'doc', 'install');
    case 'uv':
      // uv run normally syncs the environment, which can compile native wheels.
      if (args[0] === 'run' && args[1] === '--no-sync') {
        const inner = args.slice(args[2] === '--' ? 3 : 2);
        // Another uv option can take a value, so the command word is unknown.
        return Boolean(inner[0]?.startsWith('-')) || heavy(unwrap(inner));
      }
      return has('sync', 'run', 'build', 'install');
    case 'pip': case 'pip3':
      return has('install', 'wheel');
    case 'bash': case 'sh': case 'zsh':
      return /(?:^|\/)(run-tests|check-affected)\.sh$/.test(shellScript(args));
    case 'cmake':
      return has('--build', '--workflow');
    case 'go':
      if (args[0] === 'help') return false;
      return has('build', 'test', 'install', 'run', 'vet');
    case 'node':
      return has('--test');
    case 'npm': case 'pnpm': case 'yarn': case 'bun':
      return has('test', 't', 'build', 'ci') || args.some(arg => /^(test|build):/.test(arg));
    case 'dots':
      return has('test');
    default:
      if (/^python(3(\.\d+)?)?$/.test(word)) {
        const i = args.indexOf('-m');
        if (i === -1) return false;
        if (args[i + 1] === 'pip') return has('install', 'wheel');
        return ['pytest', 'unittest', 'build'].includes(args[i + 1]);
      }
      return /^(pytest|py\.test|bats|jest|vitest|ctest|run-tests\.sh|check-affected\.sh|ninja|g?make|rustc|cc|c\+\+|g\+\+|gcc|clang(\+\+)?)(-\d+)?$/.test(word);
  }
}

function needsLauncher({ argv }) {
  const command = unwrap(argv);
  if (command.word !== 'heavy-run') return heavy(command);
  // Do not turn the wrapper into a way to hide unrelated commands from hooks.
  return command.args[0] !== '--' || !heavy(unwrap(command.args.slice(1)));
}

function check() {
  let event;
  try {
    event = JSON.parse(fs.readFileSync(0, 'utf8'));
  } catch {
    return;
  }
  const text = event?.tool_input?.command;
  if (event?.tool_name !== 'Bash' || typeof text !== 'string') return;
  if (!commands(text).some(needsLauncher)) return;
  process.stdout.write(JSON.stringify({
    hookSpecificOutput: {
      hookEventName: 'PreToolUse',
      permissionDecision: 'deny',
      permissionDecisionReason: 'On crabbot, use heavy-run -- <build or test command> for each build or test. Run unrelated commands without heavy-run.',
    },
  }));
}

check();
