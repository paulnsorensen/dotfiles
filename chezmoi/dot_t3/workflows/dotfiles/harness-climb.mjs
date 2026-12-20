import { WORKTREE_PATH_SRC } from './runtime.mjs'

export const meta = {
  name: 'harness-climb',
  description: 'Run rounds of one /harness-climb thread: each round is one agent in a fresh worktree, and the run ends at STOP, a needs-human status, a failed check, or the round cap',
  whenToUse: 'Drive a harness-climb thread for dotfiles or tilth from T3 Code, without a live Claude session. Run /harness-climb directly for one interactive round. The routines workflow routines-run-harness runs the scheduled dotfiles thread `harness`; do not run this workflow on that thread at the same time.',
  phases: [
    { title: 'Round', detail: 'one agent runs one /harness-climb round in a fresh T3 worktree, then reports ledger stop-check, and ledger comparison-check for tilth' },
  ],
}

// Raise when a change to the body must not replay an unfinished run.
export const version = 1

// The skill owns every rule of a round (skills/harness-climb/SKILL.md). This
// workflow replaces only the loop driver: /loop in Claude Code and the shell
// loop for Codex. Like the shell loop, it reads ledger stop-check after each
// round. For tilth it also reads ledger comparison-check, because the tilth
// comparison stop writes no STOP file. It asks no question in the run: a
// pause can wait for days, and an open run blocks a deploy that raises a
// workflow version. Wiki: architecture/harness-climb.

const THREAD = /^[a-z0-9][a-z0-9-]{0,63}$/
const TARGETS = ['dotfiles', 'tilth']
const SAFE_DIR = /^\/[A-Za-z0-9._/@+-]+$/
// A path in a linked worktree. Worktree cleanup would delete the thread state with it.
const IN_WORKTREE = new RegExp(`^${WORKTREE_PATH_SRC}(?:/|$)`)
const DEFAULT_ROUNDS = 1
const MAX_ROUNDS = 5
const USAGE = `Usage: t3 workflow start harness-climb --input '{"project":"<checkout>","args":<args>}' --key <unique-key>. args is a thread name, or {thread, target?: ${TARGETS.join(' | ')}, stateDir?: "<dotfiles clone>/.harness-climb", rounds?: 1..${MAX_ROUNDS}}. project is the main checkout of the target repository. tilth needs stateDir; for dotfiles it defaults to <project>/.harness-climb.`

const checkSchema = (name) => ({
  type: 'object',
  required: ['exit', 'status'],
  properties: {
    exit: { type: 'integer', description: `the exit code of ledger ${name}` },
    status: { type: 'string', description: 'the status field of its JSON output' },
    stop: { type: 'boolean', description: 'the stop field, when the output has one' },
    reason: { type: 'string', description: 'the reason field, when the output has one' },
  },
})

const ROUND_SCHEMA = {
  type: 'object',
  required: ['round', 'step', 'pr_urls', 'summary', 'stop_check'],
  properties: {
    round: { type: 'integer', description: 'the round number of this run, or 0 when the run ended before it had one' },
    step: { type: 'integer', description: 'the step of the skill where this run ended' },
    pr_urls: { type: 'array', items: { type: 'string' }, description: 'the URL of each PR this run opened; else empty' },
    summary: { type: 'string', description: 'at most three sentences: what the round did and why it ended' },
    stop_check: checkSchema('stop-check'),
    comparison_check: checkSchema('comparison-check'),
  },
}

function errorText(e) {
  return e && e.message ? e.message : String(e)
}

// Accepts a thread name, an object, or that object as a JSON string.
function parseArgs(a) {
  if (typeof a === 'string') {
    const s = a.trim()
    if (!s.startsWith('{')) return parseArgs({ thread: s })
    let parsed
    try {
      parsed = JSON.parse(s)
    } catch {
      return { error: 'args is a string that is not valid JSON.' }
    }
    return parseArgs(parsed)
  }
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
  let stateDir = null
  if (a.stateDir != null) {
    const dir = typeof a.stateDir === 'string' ? a.stateDir.replace(/\/+$/, '') : ''
    if (!SAFE_DIR.test(dir) || dir.split('/').includes('..')) errors.push(`stateDir ${JSON.stringify(a.stateDir)} is not a safe absolute path`)
    else if (IN_WORKTREE.test(dir)) errors.push(`stateDir ${dir} is inside a worktree; keep the state in the dotfiles clone`)
    else stateDir = dir
  } else if (target === 'tilth') {
    errors.push('target tilth needs stateDir, because the state of every target stays in the dotfiles clone')
  }
  return errors.length ? { error: `${errors.join('; ')}.` } : { opts: { thread, target, rounds, stateDir } }
}

function roundPrompt({ thread, target, rounds, stateDir }, index) {
  const flags = `--thread ${thread} --target ${target} --state-dir ${stateDir}`
  const checks = [`python3 "$HC" ledger stop-check ${flags}`]
  if (target === 'tilth') checks.push(`python3 "$HC" ledger comparison-check ${flags}`)
  return [
    `Use the harness-climb skill: load it with the Skill tool (/harness-climb) and follow its SKILL.md. Run exactly one round of thread \`${thread}\` with target \`${target}\`. This is round ${index} of at most ${rounds} in this T3 run.`,
    'The run is unattended. Do not ask questions. When a trade-off needs human taste, write STOP with needs-human as the skill says.',
    `Pass --state-dir ${stateDir} to every harness_climb.py subcommand, and --target ${target} wherever the skill names it.`,
    'You start in a fresh T3 worktree from the origin default branch, so this is a worktree round. Create the round branch there, and write the tags to a scratch file outside the state directory.',
    'Run every step of the round yourself, including ledger proposal-check and ledger blocked. The skill notes about the routines T3 workflow do not apply to this run.',
    'Publish only through /plate and stop at the PR. Never merge, run dots sync, or revert by hand.',
    `When the round has ended, resolve HC as the skill says and run:\n${checks.join('\n')}\nReport the exit code of each command, and the status, stop, and reason fields of its JSON output.`,
    'In summary, say in at most three sentences what the round did and why it ended. Never copy prompt text or project names into it.',
  ].join('\n\n')
}

// Maps one ledger check to the end of the run, or null when the loop can go on.
// A STOP file makes every subcommand print status "stopped".
function judge(name, check) {
  if (check.status === 'stopped' || check.stop === true) return { status: 'stopped', reason: check.reason || 'STOP exists' }
  if (check.exit === 1 && check.status === 'needs-human') return { status: 'needs-human', reason: check.reason || `ledger ${name} needs a human` }
  if (check.exit !== 0 || check.status !== 'ok') return { status: 'blocked', reason: `ledger ${name} gave exit ${check.exit} and status ${check.status}` }
  return null
}

function decide(target, result) {
  const stop = judge('stop-check', result.stop_check)
  if (stop || target !== 'tilth') return stop
  if (!result.comparison_check) return { status: 'blocked', reason: 'the round reported no ledger comparison-check result' }
  return judge('comparison-check', result.comparison_check)
}

function nextStep(status, { thread, stateDir }) {
  if (status === 'done') return 'Start another run to continue the thread.'
  if (status === 'stopped') return `Read ${stateDir}/${thread}/STOP for the reason. Only the owner removes STOP.`
  if (status === 'needs-human') return 'Act on the reason as the Stop conditions of the skill say, then start a new run.'
  return 'Inspect the T3 run and the thread state (ledger tail, runs.log) before you start a new run.'
}

function finish(cfg, rounds, status, reason) {
  const { thread, target, stateDir } = cfg
  return { status, reason, thread, target, state_dir: stateDir, rounds, pr_urls: rounds.flatMap((r) => r.pr_urls), next: nextStep(status, cfg) }
}

export function* body(rt) {
  const { agent, log, orElse, phase } = rt

  const parsed = parseArgs(rt.args)
  if (parsed.error) {
    log(`${parsed.error} ${USAGE}`)
    return { status: 'blocked', error: parsed.error, usage: USAGE }
  }
  const { thread, target, rounds } = parsed.opts
  let { stateDir } = parsed.opts
  if (!stateDir) {
    if (IN_WORKTREE.test(rt.root)) {
      const error = `project ${rt.root} is a linked worktree, so the default state directory would leave the dotfiles clone. Pass the main checkout as project, or pass stateDir.`
      log(`${error} ${USAGE}`)
      return { status: 'blocked', error, usage: USAGE }
    }
    stateDir = `${rt.root}/.harness-climb`
  }
  const cfg = { thread, target, rounds, stateDir }
  log(`Thread ${thread}, target ${target}: up to ${rounds} round(s), state in ${stateDir}.`)

  phase('Round')
  const done = []
  for (let index = 1; index <= rounds; index++) {
    let failure = 'no result'
    const result = yield* orElse(agent(roundPrompt(cfg, index), {
      label: `round-${index}`,
      phase: 'Round',
      model: 'opus',
      effort: 'high',
      isolation: 'worktree',
      schema: ROUND_SCHEMA,
    }), (e) => {
      failure = errorText(e)
      return null
    })
    if (!result) {
      log(`Round ${index}: the agent failed: ${failure}`)
      return finish(cfg, done, 'blocked', `round ${index} agent failed: ${failure}`)
    }
    const prUrls = result.pr_urls.filter((url) => typeof url === 'string' && url)
    done.push({ index, round: result.round, step: result.step, pr_urls: prUrls, summary: result.summary })
    const end = decide(target, result)
    log(`Round ${index}: ${end ? `${end.status} (${end.reason})` : 'stop-check allows another round'}.`)
    if (end) return finish(cfg, done, end.status, end.reason)
  }
  return finish(cfg, done, 'done', `ran ${rounds} round(s); ledger stop-check allows another`)
}
