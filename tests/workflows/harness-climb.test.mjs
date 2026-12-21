import assert from 'node:assert/strict'
import test from 'node:test'

import { createRuntime, loadWorkflow, workflowPath } from './t3-harness.mjs'

const wf = await loadWorkflow(workflowPath('harness-climb'))

const HC = '~/.claude/skills/harness-climb/scripts/harness_climb.py'
const OK = JSON.stringify({ stop: false, status: 'ok' })
const round = (extra = {}) => ({ round: 7, step: 9, pr_urls: [], summary: 'round summary', ...extra })
const noAgent = () => { throw new Error('no agent expected') }

// A run whose agents answer through respond(call) and whose ledger commands
// answer through ledger({ check, name }) with their stdout. steps lists the
// agent labels and code step names in order.
async function run(args, { respond = () => round(), ledger = () => OK, ...extra } = {}) {
  const steps = []
  const commands = []
  const { globals, trace } = createRuntime({
    respond: (call) => {
      steps.push(call.opts.label)
      return respond(call)
    },
  })
  const exec = async (file, argv, opts, name) => {
    steps.push(name)
    commands.push({ file, argv, opts, name })
    return ledger({ check: argv[1], name })
  }
  const result = await wf.run({ ...globals, args, exec, ...extra })
  return { result, trace, steps, commands }
}

// Answers each named code step from a map, and every other one with OK.
const answers = (map) => ({ name }) => {
  const answer = map[name]
  if (answer instanceof Error) throw answer
  return answer === undefined ? OK : typeof answer === 'string' ? answer : JSON.stringify(answer)
}

test('a bare thread name checks STOP, runs one dotfiles round in a fresh worktree, and reads stop-check in code', async () => {
  const { result, trace, steps, commands } = await run('docs', { respond: () => round({ pr_urls: ['https://example.test/pr/1'] }) })

  assert.deepEqual(steps, ['stop-check-0', 'round-1', 'stop-check-1'])
  const argv = ['ledger', 'stop-check', '--thread', 'docs', '--target', 'dotfiles', '--state-dir', '/repo/.harness-climb']
  assert.deepEqual(commands.map((c) => ({ file: c.file, argv: c.argv, opts: c.opts })), [
    { file: HC, argv, opts: { okCodes: [1] } },
    { file: HC, argv, opts: { okCodes: [1] } },
  ])
  const [{ prompt, opts }] = trace.agents
  assert.equal(opts.isolation, 'worktree')
  assert.equal(opts.model, 'opus')
  assert.equal(opts.effort, 'high')
  assert.match(prompt, /\/harness-climb/)
  assert.match(prompt, /one round of thread `docs` with target `dotfiles`/)
  assert.match(prompt, /Pass --state-dir \/repo\/\.harness-climb to every harness_climb\.py subcommand/)
  assert.match(prompt, /Do not ask questions/)
  assert.match(prompt, /this is a worktree round/)
  assert.match(prompt, /Publish only through \/plate and stop at the PR\. Never merge, run dots sync, or revert by hand\./)
  assert.doesNotMatch(prompt, /ledger (stop|comparison)-check|origin/)

  assert.equal(result.status, 'done')
  assert.equal(result.thread, 'docs')
  assert.equal(result.target, 'dotfiles')
  assert.equal(result.state_dir, '/repo/.harness-climb')
  assert.deepEqual(result.pr_urls, ['https://example.test/pr/1'])
  assert.deepEqual(result.results, [{ index: 1, round: 7, step: 9, pr_urls: ['https://example.test/pr/1'], summary: 'round summary' }])
  assert.match(result.next, /Start another run/)
})

test('rounds runs one agent per round while stop-check allows another, and collects every PR URL', async () => {
  const urls = { 'round-1': ['https://example.test/pr/1', ''], 'round-2': [], 'round-3': ['https://example.test/pr/3'] }
  const { result, trace, steps } = await run({ thread: 'docs', rounds: 3 }, {
    respond: ({ opts }) => round({ round: Number(opts.label.slice(-1)), pr_urls: urls[opts.label] }),
  })

  assert.deepEqual(steps, ['stop-check-0', 'round-1', 'stop-check-1', 'round-2', 'stop-check-2', 'round-3', 'stop-check-3'])
  assert.match(trace.agents[1].prompt, /round 2 of at most 3/)
  assert.equal(result.status, 'done')
  assert.deepEqual(result.results.map((r) => r.round), [1, 2, 3])
  assert.deepEqual(result.pr_urls, ['https://example.test/pr/1', 'https://example.test/pr/3'])
})

test('rounds accepts the cap of 5', async () => {
  const { result, trace } = await run({ thread: 'docs', rounds: 5 })
  assert.equal(trace.agents.length, 5)
  assert.equal(result.status, 'done')
})

test('a STOP file after a round ends the run, whether stop-check wrote it or found it', async () => {
  for (const [check, reason] of [
    [{ status: 'ok', stop: true, reason: 'diminishing-returns' }, 'diminishing-returns'],
    [{ status: 'stopped', reason: 'needs-human: taste' }, 'needs-human: taste'],
    [{ status: 'stopped' }, 'STOP exists'],
  ]) {
    const { result, steps } = await run({ thread: 'docs', rounds: 3 }, { ledger: answers({ 'stop-check-1': check }) })
    assert.deepEqual(steps, ['stop-check-0', 'round-1', 'stop-check-1'])
    assert.equal(result.status, 'stopped')
    assert.equal(result.reason, reason)
    assert.match(result.next, /\/repo\/\.harness-climb\/docs\/STOP/)
  }
})

test('a thread that already has STOP starts no round', async () => {
  for (const [check, reason] of [
    [{ status: 'stopped', reason: 'needs-human: taste' }, 'needs-human: taste'],
    [{ status: 'ok', stop: true, reason: 'diminishing-returns' }, 'diminishing-returns'],
  ]) {
    const { result, steps, trace } = await run({ thread: 'docs', rounds: 3 }, { respond: noAgent, ledger: answers({ 'stop-check-0': check }) })
    assert.deepEqual(steps, ['stop-check-0'])
    assert.equal(result.status, 'stopped')
    assert.equal(result.reason, reason)
    assert.deepEqual(result.results, [])
    assert.deepEqual(result.pr_urls, [])
    assert.ok(trace.logs.includes(`Before round 1: stopped (${reason}).`))
  }
})

test('a pause before round 1 still runs the round, and a pause after it ends the run as needs-human', async () => {
  const pause = { stop: false, status: 'needs-human', reason: 'no-eligible-proposal', rounds: 3 }
  const { result, steps, trace } = await run({ thread: 'docs', rounds: 2 }, { ledger: () => JSON.stringify(pause) })

  assert.deepEqual(steps, ['stop-check-0', 'round-1', 'stop-check-1'])
  assert.ok(trace.logs.includes('Before round 1: needs-human (no-eligible-proposal); round 1 runs for due field gates.'))
  assert.equal(result.status, 'needs-human')
  assert.equal(result.reason, 'no-eligible-proposal')
  assert.match(result.next, /Stop conditions of the skill/)

  const bare = await run('docs', { ledger: answers({ 'stop-check-1': { status: 'needs-human' } }) })
  assert.equal(bare.result.reason, 'ledger stop-check needs a human')
})

test('a pause that clears after round 1 lets the run go on', async () => {
  const { result, steps } = await run({ thread: 'docs', rounds: 2 }, {
    ledger: answers({ 'stop-check-0': { stop: false, status: 'needs-human', reason: 'no-eligible-proposal' } }),
  })

  assert.deepEqual(steps, ['stop-check-0', 'round-1', 'stop-check-1', 'round-2', 'stop-check-2'])
  assert.equal(result.status, 'done')
})

test('a failed stop-check ends the run as blocked', async () => {
  const cases = [
    [new Error('harness_climb.py ledger stop-check failed: boom'), /^ledger stop-check gave status error: .*failed: boom$/],
    ['not json', /^ledger stop-check gave status error: ledger stop-check printed no JSON object$/],
    ['[]', /printed no JSON object/],
    [{ status: 'refused' }, /^ledger stop-check gave status refused$/],
  ]
  for (const [answer, reason] of cases) {
    const { result, steps } = await run({ thread: 'docs', rounds: 2 }, { ledger: answers({ 'stop-check-1': answer }) })
    assert.deepEqual(steps, ['stop-check-0', 'round-1', 'stop-check-1'])
    assert.equal(result.status, 'blocked')
    assert.match(result.reason, reason)
    assert.match(result.next, /Inspect the T3 run/)
  }

  const first = await run('docs', { respond: noAgent, ledger: answers({ 'stop-check-0': new Error('no such file') }) })
  assert.deepEqual(first.steps, ['stop-check-0'])
  assert.equal(first.result.status, 'blocked')
})

test('a tilth round reads comparison-check after stop-check, and a due comparison ends the run', async () => {
  const args = { thread: 'tools', target: 'tilth', stateDir: '/home/u/dotfiles/.harness-climb/', rounds: 3 }
  const due = { status: 'needs-human', due: true, reason: 'powered comparison due: 4 merged rounds' }
  const { result, trace, steps, commands } = await run(args, { ledger: answers({ 'comparison-check-1': due }) })

  assert.deepEqual(steps, ['stop-check-0', 'round-1', 'stop-check-1', 'comparison-check-1'])
  assert.deepEqual(commands.at(-1).argv, ['ledger', 'comparison-check', '--thread', 'tools', '--target', 'tilth', '--state-dir', '/home/u/dotfiles/.harness-climb'])
  assert.match(trace.agents[0].prompt, /target `tilth`/)
  assert.equal(result.status, 'needs-human')
  assert.equal(result.reason, due.reason)
  assert.equal(result.state_dir, '/home/u/dotfiles/.harness-climb')
})

test('a failed tilth comparison-check blocks the run', async () => {
  const args = { thread: 'tools', target: 'tilth', stateDir: '/home/u/dotfiles/.harness-climb', rounds: 2 }
  const { result, steps } = await run(args, { ledger: answers({ 'comparison-check-1': new Error('failed: exit 2') }) })

  assert.deepEqual(steps, ['stop-check-0', 'round-1', 'stop-check-1', 'comparison-check-1'])
  assert.equal(result.status, 'blocked')
  assert.match(result.reason, /^ledger comparison-check gave status error: failed: exit 2$/)
})

test('a tilth STOP after a round ends the run without a comparison-check', async () => {
  const args = { thread: 'tools', target: 'tilth', stateDir: '/home/u/dotfiles/.harness-climb', rounds: 2 }
  const { result, steps } = await run(args, { ledger: answers({ 'stop-check-1': { status: 'stopped', reason: 'blocked: gate' } }) })

  assert.deepEqual(steps, ['stop-check-0', 'round-1', 'stop-check-1'])
  assert.equal(result.status, 'stopped')
  assert.equal(result.reason, 'blocked: gate')
})

test('a tilth run continues when both checks pass', async () => {
  const args = { thread: 'tools', target: 'tilth', stateDir: '/home/u/dotfiles/.harness-climb', rounds: 2 }
  const { result, steps } = await run(args)

  assert.deepEqual(steps, ['stop-check-0', 'round-1', 'stop-check-1', 'comparison-check-1', 'round-2', 'stop-check-2', 'comparison-check-2'])
  assert.equal(result.status, 'done')
})

test('a failed round agent blocks the run and names the round', async () => {
  const { result, steps } = await run({ thread: 'docs', rounds: 3 }, {
    respond: ({ opts }) => {
      if (opts.label === 'round-2') throw new Error('thread crashed')
      return round()
    },
  })

  assert.deepEqual(steps, ['stop-check-0', 'round-1', 'stop-check-1', 'round-2'])
  assert.equal(result.status, 'blocked')
  assert.equal(result.reason, 'round 2 agent failed: thread crashed')
  assert.equal(result.results.length, 1)
  assert.match(result.next, /Inspect the T3 run/)
})

test('JSON string args and padded thread names are accepted', async () => {
  const json = await run('{"thread":"docs","rounds":2}')
  assert.equal(json.result.status, 'done')
  assert.equal(json.result.results.length, 2)

  for (const args of ['  docs  ', { thread: ' docs ' }]) {
    const { result } = await run(args)
    assert.equal(result.thread, 'docs', JSON.stringify(args))
  }
})

test('invalid args block the run before any step starts', async () => {
  const cases = [
    [undefined, /thread/],
    ['Bad Thread', /thread/],
    [{ thread: 'docs', target: 'other' }, /target "other"/],
    [{ thread: 'docs', rounds: 0 }, /rounds 0/],
    [{ thread: 'docs', rounds: 6 }, /rounds 6/],
    [{ thread: 'docs', rounds: 1.5 }, /rounds 1.5/],
    [{ thread: 'tools', target: 'tilth' }, /needs stateDir/],
    [{ thread: 'docs', stateDir: 42 }, /stateDir 42 is not a safe absolute path/],
    [{ thread: 'docs', stateDir: '/' }, /not a safe absolute path/],
    [{ thread: 'docs', stateDir: 'relative/.harness-climb' }, /not a safe absolute path/],
    [{ thread: 'docs', stateDir: '/home/u/../etc' }, /not a safe absolute path/],
    [{ thread: 'docs', stateDir: '/home/u/./etc' }, /not a safe absolute path/],
    [{ thread: 'docs', stateDir: '/home/u/.t3/worktrees//dotfiles/t3-x' }, /not a safe absolute path/],
    [{ thread: 'docs', stateDir: '/home/u/dot files' }, /not a safe absolute path/],
    [{ thread: 'docs', stateDir: '/home/u/.t3/worktrees/dotfiles/t3-x/.harness-climb' }, /inside a worktree/],
    [{ thread: 'docs', stateDir: '/home/u/Dev/dotfiles/.claude/worktrees/feature' }, /inside a worktree/],
    [{ thread: 'docs', stateDir: '/home/u/Dev/dotfiles/.worktrees/feature/.harness-climb' }, /inside a worktree/],
    ['{not json', /not valid JSON/],
    [['docs'], /thread name or an object/],
  ]
  for (const [args, pattern] of cases) {
    const { result, steps } = await run(args, { respond: noAgent })
    assert.deepEqual(steps, [], JSON.stringify(args))
    assert.equal(result.status, 'blocked', JSON.stringify(args))
    assert.match(result.error, pattern, JSON.stringify(args))
    assert.match(result.usage, /t3 workflow start harness-climb/)
  }
})

test('the default state directory is in the main checkout, even when the project is a linked worktree', async () => {
  for (const root of ['/home/u/.t3/worktrees/dotfiles/t3-abc', '/home/u/Dev/dotfiles/.claude/worktrees/feature', '/home/u/Dev/dotfiles/.worktrees/feature']) {
    const { result, trace, commands } = await run('docs', { root, project: '/home/u/Dev/dotfiles' })
    assert.equal(result.status, 'done', root)
    assert.equal(result.state_dir, '/home/u/Dev/dotfiles/.harness-climb', root)
    assert.match(trace.agents[0].prompt, /--state-dir \/home\/u\/Dev\/dotfiles\/\.harness-climb /, root)
    assert.ok(commands.every((c) => c.argv.at(-1) === '/home/u/Dev/dotfiles/.harness-climb'), root)
  }
})

test('the default state directory gets the same checks as an explicit one', async () => {
  for (const [project, pattern] of [['/srv/worktrees/dotfiles', /inside a worktree/], ['/home/u/dot files', /not a safe absolute path/]]) {
    const { result, steps } = await run('docs', { respond: noAgent, root: project, project })
    assert.deepEqual(steps, [], project)
    assert.equal(result.status, 'blocked', project)
    assert.match(result.error, pattern, project)
  }
})
