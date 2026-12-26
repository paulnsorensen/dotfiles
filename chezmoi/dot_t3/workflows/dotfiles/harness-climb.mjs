import { decodeArgs, errorText } from './runtime.mjs'

export const meta = {
  name: 'harness-climb',
  description: 'Run rounds of one /harness-climb thread: each round is one agent in a fresh worktree, and the run ends at STOP, a needs-human status, a failed check, or the round cap',
  whenToUse: 'Drive a harness-climb thread for dotfiles or tilth from T3 Code, without a live Claude session. Run /harness-climb directly for one interactive round. The workflow does not lock a thread, so start one run per thread at a time. The routines workflow routines-run-harness runs the scheduled dotfiles thread `harness`; do not run this workflow on that thread at the same time.',
  phases: [
    { title: 'Round', detail: 'one agent runs one /harness-climb round in a fresh T3 worktree; code steps then read ledger stop-check, and ledger comparison-check for tilth' },
  ],
}

// Raise when a change to the body must not replay an unfinished run.
export const version = 1

// The skill owns every rule of a round (skills/harness-climb/SKILL.md). This
// workflow replaces only the loop driver: /loop in Claude Code and the shell
// loop for Codex. Like the shell loop, it starts no round on a stopped thread
// and reads ledger stop-check after each round. For tilth it also reads
// ledger comparison-check, because the tilth comparison stop writes no STOP
// file. The checks run as code steps, so an agent report never decides the
// loop. The run asks no question: a pause can wait for days, and an open run
// blocks a deploy that raises a workflow version. Wiki: architecture/harness-climb.

const HC = '~/.claude/skills/harness-climb/scripts/harness_climb.py'
const THREAD = /^[a-z0-9][a-z0-9-]{0,63}$/
const TARGETS = ['dotfiles', 'tilth']
const SAFE_DIR = /^\/[A-Za-z0-9._/@+-]+$/
// Folders that hold linked worktrees: <T3 home>/worktrees, .claude/worktrees,
// and .worktrees. Worktree cleanup would delete thread state kept there.
const WORKTREE_DIRS = ['worktrees', '.worktrees']
const DEFAULT_ROUNDS = 1
const MAX_ROUNDS = 5
// A round measures, runs the critic, and publishes, so it gets a limit of its own.
const ROUND_TIMEOUT = '3 hours'
const USAGE = `Usage: t3 workflow start harness-climb --input '{"project":"<checkout>","args":<args>}' --key <unique-key>. args is a thread name, or {thread, target?: ${TARGETS.join(' | ')}, stateDir?: "<dotfiles clone>/.harness-climb", rounds?: 1..${MAX_ROUNDS}, newThread?: true}. project is a checkout of the target repository. tilth needs stateDir; for dotfiles it defaults to .harness-climb in the main checkout of project. A thread with no ledger needs newThread.`

const ROUND_SCHEMA = {
  type: 'object',
  required: ['round', 'step', 'pr_urls', 'summary'],
  properties: {
    round: { type: 'integer', description: 'the round number of this run, or 0 when the run ended before it had one' },
    step: { type: 'integer', description: 'the step of the skill where this run ended' },
    pr_urls: { type: 'array', items: { type: 'string' }, description: 'the URL of each PR this run opened; else empty' },
    summary: { type: 'string', description: 'at most three sentences: what the round did and why it ended' },
  },
}

// Returns why a state directory is unsafe, or null.
function stateDirError(dir) {
  const segments = dir.split('/').slice(1)
  if (!SAFE_DIR.test(dir) || segments.some((s) => s === '' || s === '.' || s === '..')) return `stateDir ${JSON.stringify(dir)} is not a safe absolute path`
  if (segments.some((s) => WORKTREE_DIRS.includes(s))) return `stateDir ${dir} is inside a worktree; keep the state in the dotfiles clone`
  return null
}

// Accepts a thread name, an object, or that object as a JSON string.
// defaultDir is the state directory when args name none.
function parseArgs(input, defaultDir) {
  const { value, error: badJson } = decodeArgs(input)
  if (badJson) return { error: `${badJson}.` }
  const a = typeof value === 'string' ? { thread: value } : value
  if (!a || typeof a !== 'object' || Array.isArray(a)) return { error: 'args must be a thread name or an object.' }
  const errors = []
  const thread = typeof a.thread === 'string' ? a.thread.trim() : ''
  if (!THREAD.test(thread)) errors.push(`thread ${JSON.stringify(a.thread ?? null)} must match ${THREAD}`)
  const target = a.target ?? 'dotfiles'
  if (!TARGETS.includes(target)) errors.push(`target ${JSON.stringify(target)} is not one of ${TARGETS.join(', ')}`)
  const rounds = a.rounds ?? DEFAULT_ROUNDS
  if (!Number.isInteger(rounds) || rounds < 1 || rounds > MAX_ROUNDS) {
    errors.push(`rounds ${JSON.stringify(rounds)} is not an integer from 1 to ${MAX_ROUNDS}`)
  }
  const newThread = a.newThread ?? false
  if (typeof newThread !== 'boolean') errors.push(`newThread ${JSON.stringify(newThread)} is not true or false`)
  let stateDir = null
  if (a.stateDir == null && target === 'tilth') {
    errors.push('target tilth needs stateDir, because the state of every target stays in the dotfiles clone')
  } else if (a.stateDir != null && typeof a.stateDir !== 'string') {
    errors.push(`stateDir ${JSON.stringify(a.stateDir)} is not a safe absolute path`)
  } else {
    const dir = a.stateDir == null ? defaultDir : a.stateDir.replace(/\/+$/, '')
    const error = stateDirError(dir)
    if (error) errors.push(error)
    else stateDir = dir
  }
  return errors.length ? { error: `${errors.join('; ')}.` } : { opts: { thread, target, rounds, stateDir, newThread } }
}

function roundPrompt({ thread, target, rounds, stateDir }, index) {
  return [
    `Use the harness-climb skill: load it with the Skill tool (/harness-climb) and follow its SKILL.md. Run exactly one round of thread \`${thread}\` with target \`${target}\`. This is round ${index} of at most ${rounds} in this T3 run.`,
    'The run is unattended. Do not ask questions. When a trade-off needs human taste, write STOP with needs-human as the skill says.',
    `Pass --state-dir ${stateDir} to every harness_climb.py subcommand, and --target ${target} wherever the skill names it.`,
    'You start in a fresh T3 worktree, so this is a worktree round as the skill describes it.',
    'Publish only through /plate and stop at the PR. Never merge, run dots sync, or revert by hand.',
    'In summary, say in at most three sentences what the round did and why it ended. Never copy prompt text or project names into it.',
  ].join('\n\n')
}

// Runs one ledger check as a code step and returns its JSON output. Exit 1
// reports a state (a pause or a due comparison), not a failure.
function* ledger(rt, label, check, { thread, target, stateDir }) {
  const argv = ['ledger', check, '--thread', thread, '--target', target, '--state-dir', stateDir]
  const out = yield* rt.attempt(rt.exec(label, HC, argv, { okCodes: [1] }))
  if (out.error !== undefined) return { status: 'error', reason: errorText(out.error) }
  let parsed
  try {
    parsed = JSON.parse(out.value)
  } catch {
    parsed = null
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return { status: 'error', reason: `ledger ${check} printed no JSON object` }
  return parsed
}

// Maps one ledger check to the end of the run, or null when the loop can go on.
// A STOP file makes every subcommand print status "stopped".
function judge(check, out) {
  if (out.status === 'stopped' || out.stop === true) return { status: 'stopped', reason: out.reason || 'STOP exists' }
  if (out.status === 'needs-human') return { status: 'needs-human', reason: out.reason || `ledger ${check} needs a human` }
  // A refusal carries its cause in error, not in reason.
  const cause = out.reason || out.error
  if (out.status !== 'ok') return { status: 'blocked', reason: `ledger ${check} gave status ${out.status}${cause ? `: ${cause}` : ''}` }
  return null
}

// A mistyped thread or stateDir looks like a new thread, so a thread with no
// ledger must be declared. This check comes first: ledger tail writes nothing,
// and stop-check would create the wrong directory for its run log.
function* findThread(rt, cfg) {
  const tail = yield* ledger(rt, 'ledger-tail-0', 'tail', cfg)
  const bad = judge('tail', tail)
  if (bad || cfg.newThread || tail.lines?.length) return bad
  return { status: 'blocked', reason: `thread ${cfg.thread} has no ledger in ${cfg.stateDir}; correct thread or stateDir, or pass newThread: true to start the thread` }
}

// Reads the ledger checks after one round. Returns the end of the run, or null.
function* afterRound(rt, cfg, index) {
  const stop = judge('stop-check', yield* ledger(rt, `stop-check-${index}`, 'stop-check', cfg))
  if (stop || cfg.target !== 'tilth') return stop
  return judge('comparison-check', yield* ledger(rt, `comparison-check-${index}`, 'comparison-check', cfg))
}

function nextStep(status, { thread, stateDir }) {
  if (status === 'done') return 'Start another run to continue the thread.'
  if (status === 'stopped') return `Read ${stateDir}/${thread}/STOP for the reason. Only the owner removes STOP.`
  if (status === 'needs-human') return 'Act on the reason as the Stop conditions of the skill say, then start a new run.'
  return 'Inspect the T3 run and the thread state (ledger tail, runs.log) before you start a new run.'
}

function finish(cfg, results, status, reason) {
  const { thread, target, stateDir } = cfg
  return { status, reason, thread, target, state_dir: stateDir, results, pr_urls: results.flatMap((r) => r.pr_urls), next: nextStep(status, cfg) }
}

export function* body(rt) {
  const { agent, attempt, log, phase } = rt

  const parsed = parseArgs(rt.args, `${rt.project}/.harness-climb`)
  if (parsed.error) {
    log(`${parsed.error} ${USAGE}`)
    return { status: 'blocked', error: parsed.error, usage: USAGE }
  }
  const cfg = parsed.opts
  const { thread, target, rounds, stateDir } = cfg
  log(`Thread ${thread}, target ${target}: up to ${rounds} round(s), state in ${stateDir}.`)

  phase('Round')
  const results = []
  // Like the shell loop, a stopped thread starts no round. A pause does not
  // end the run here: the skill runs due field gates during a pause.
  const start = (yield* findThread(rt, cfg)) ?? judge('stop-check', yield* ledger(rt, 'stop-check-0', 'stop-check', cfg))
  if (start && start.status !== 'needs-human') {
    log(`Before round 1: ${start.status} (${start.reason}).`)
    return finish(cfg, results, start.status, start.reason)
  }
  if (start) log(`Before round 1: needs-human (${start.reason}); round 1 runs for due field gates.`)
  for (let index = 1; index <= rounds; index++) {
    const out = yield* attempt(agent(roundPrompt(cfg, index), {
      label: `round-${index}`,
      phase: 'Round',
      model: 'opus',
      effort: 'high',
      isolation: 'worktree',
      timeout: ROUND_TIMEOUT,
      schema: ROUND_SCHEMA,
    }))
    if (!out.value) {
      const failure = out.error !== undefined ? errorText(out.error) : 'no result'
      log(`Round ${index}: the agent failed: ${failure}`)
      // The agent can have written STOP or opened a PR before it failed.
      const state = yield* afterRound(rt, cfg, index)
      return finish(cfg, results, 'blocked', `round ${index} agent failed: ${failure}; ledger state: ${state ? `${state.status} (${state.reason})` : 'ok'}; check for an open PR of this thread`)
    }
    const { round, step, pr_urls: prUrls, summary } = out.value
    results.push({ index, round, step, pr_urls: prUrls.filter(Boolean), summary })
    const end = yield* afterRound(rt, cfg, index)
    log(`Round ${index}: ${end ? `${end.status} (${end.reason})` : 'stop-check allows another round'}.`)
    if (end) return finish(cfg, results, end.status, end.reason)
  }
  return finish(cfg, results, 'done', `ran ${rounds} round(s); ledger stop-check allows another`)
}
