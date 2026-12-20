import assert from 'node:assert/strict'
import test from 'node:test'

import { createRuntime, loadWorkflow, workflowPath } from './t3-harness.mjs'

const path = workflowPath('harness-climb')

const ok = { exit: 0, status: 'ok', stop: false }
const round = (extra = {}) => ({ round: 7, step: 9, pr_urls: [], summary: 'round summary', stop_check: ok, ...extra })
const labels = (trace) => trace.agents.map(({ opts }) => opts.label)

async function run(args, respond, extra = {}) {
  const workflow = await loadWorkflow(path)
  const { globals, trace } = createRuntime({ respond })
  const result = await workflow.run({ ...globals, args, ...extra })
  return { result, trace }
}

test('a bare thread name runs one dotfiles round in a fresh worktree with the state in the project', async () => {
  const { result, trace } = await run('docs', () => round({ pr_urls: ['https://example.test/pr/1'] }))

  assert.deepEqual(labels(trace), ['round-1'])
  const [{ prompt, opts }] = trace.agents
  assert.equal(opts.isolation, 'worktree')
  assert.equal(opts.model, 'opus')
  assert.equal(opts.effort, 'high')
  assert.match(prompt, /\/harness-climb/)
  assert.match(prompt, /one round of thread `docs` with target `dotfiles`/)
  assert.match(prompt, /--state-dir \/repo\/\.harness-climb/)
  assert.match(prompt, /ledger stop-check --thread docs --target dotfiles --state-dir \/repo\/\.harness-climb/)
  assert.doesNotMatch(prompt, /comparison-check/)
  assert.match(prompt, /Do not ask questions/)
  assert.match(prompt, /including ledger proposal-check and ledger blocked/)

  assert.equal(result.status, 'done')
  assert.equal(result.thread, 'docs')
  assert.equal(result.target, 'dotfiles')
  assert.equal(result.state_dir, '/repo/.harness-climb')
  assert.deepEqual(result.pr_urls, ['https://example.test/pr/1'])
  assert.deepEqual(result.rounds, [{ index: 1, round: 7, step: 9, pr_urls: ['https://example.test/pr/1'], summary: 'round summary' }])
})

test('rounds runs one agent per round while ledger stop-check allows another', async () => {
  const { result, trace } = await run({ thread: 'docs', rounds: 3 }, ({ opts }) => round({ round: Number(opts.label.slice(-1)) }))

  assert.deepEqual(labels(trace), ['round-1', 'round-2', 'round-3'])
  assert.match(trace.agents[1].prompt, /round 2 of at most 3/)
  assert.equal(result.status, 'done')
  assert.deepEqual(result.rounds.map((r) => r.round), [1, 2, 3])
})

test('a STOP file ends the run, whether stop-check wrote it or found it', async () => {
  for (const stop_check of [
    { exit: 0, status: 'ok', stop: true, reason: 'diminishing-returns' },
    { exit: 0, status: 'stopped', reason: 'needs-human: taste' },
  ]) {
    const { result, trace } = await run({ thread: 'docs', rounds: 3 }, () => round({ stop_check }))
    assert.deepEqual(labels(trace), ['round-1'])
    assert.equal(result.status, 'stopped')
    assert.equal(result.reason, stop_check.reason)
    assert.match(result.next, /\/repo\/\.harness-climb\/docs\/STOP/)
  }
})

test('a proposal pause from stop-check ends the run as needs-human', async () => {
  const stop_check = { exit: 1, status: 'needs-human', stop: false, reason: 'no-eligible-proposal' }
  const { result, trace } = await run({ thread: 'docs', rounds: 2 }, () => round({ stop_check }))

  assert.deepEqual(labels(trace), ['round-1'])
  assert.equal(result.status, 'needs-human')
  assert.equal(result.reason, 'no-eligible-proposal')
})

test('a failed stop-check ends the run as blocked', async () => {
  for (const stop_check of [{ exit: 2, status: 'error' }, { exit: 1, status: 'refused' }]) {
    const { result } = await run({ thread: 'docs', rounds: 2 }, () => round({ stop_check }))
    assert.equal(result.status, 'blocked')
    assert.match(result.reason, /stop-check gave exit \d and status/)
  }
})

test('a tilth round also reports comparison-check, and a due comparison ends the run', async () => {
  const args = { thread: 'tools', target: 'tilth', stateDir: '/home/u/dotfiles/.harness-climb/', rounds: 3 }
  const comparison_check = { exit: 1, status: 'needs-human', reason: 'powered comparison due: 4 merged rounds' }
  const { result, trace } = await run(args, () => round({ comparison_check }))

  assert.deepEqual(labels(trace), ['round-1'])
  const { prompt } = trace.agents[0]
  assert.match(prompt, /target `tilth`/)
  assert.match(prompt, /ledger stop-check --thread tools --target tilth --state-dir \/home\/u\/dotfiles\/\.harness-climb\n/)
  assert.match(prompt, /ledger comparison-check --thread tools --target tilth --state-dir \/home\/u\/dotfiles\/\.harness-climb/)
  assert.equal(result.status, 'needs-human')
  assert.equal(result.reason, comparison_check.reason)
  assert.equal(result.state_dir, '/home/u/dotfiles/.harness-climb')
})

test('a tilth round without a comparison-check result blocks the run', async () => {
  const args = { thread: 'tools', target: 'tilth', stateDir: '/home/u/dotfiles/.harness-climb', rounds: 2 }
  const { result, trace } = await run(args, () => round())

  assert.deepEqual(labels(trace), ['round-1'])
  assert.equal(result.status, 'blocked')
  assert.match(result.reason, /comparison-check/)
})

test('a tilth round continues when both checks pass', async () => {
  const args = { thread: 'tools', target: 'tilth', stateDir: '/home/u/dotfiles/.harness-climb', rounds: 2 }
  const { result, trace } = await run(args, () => round({ comparison_check: { exit: 0, status: 'ok' } }))

  assert.deepEqual(labels(trace), ['round-1', 'round-2'])
  assert.equal(result.status, 'done')
})

test('a failed round agent blocks the run and names the round', async () => {
  const { result, trace } = await run({ thread: 'docs', rounds: 3 }, ({ opts }) => {
    if (opts.label === 'round-2') throw new Error('thread crashed')
    return round()
  })

  assert.deepEqual(labels(trace), ['round-1', 'round-2'])
  assert.equal(result.status, 'blocked')
  assert.match(result.reason, /round 2 agent failed: thread crashed/)
  assert.equal(result.rounds.length, 1)
})

test('JSON string args are parsed', async () => {
  const { result } = await run('{"thread":"docs","rounds":2}', () => round())
  assert.equal(result.status, 'done')
  assert.equal(result.rounds.length, 2)
})

test('invalid args block the run before any agent starts', async () => {
  const cases = [
    [undefined, /thread/],
    ['Bad Thread', /thread/],
    [{ thread: 'docs', target: 'other' }, /target "other"/],
    [{ thread: 'docs', rounds: 0 }, /rounds 0/],
    [{ thread: 'docs', rounds: 6 }, /rounds 6/],
    [{ thread: 'docs', rounds: 1.5 }, /rounds 1.5/],
    [{ thread: 'tools', target: 'tilth' }, /needs stateDir/],
    [{ thread: 'docs', stateDir: 'relative/.harness-climb' }, /not a safe absolute path/],
    [{ thread: 'docs', stateDir: '/home/u/../etc' }, /not a safe absolute path/],
    [{ thread: 'docs', stateDir: '/home/u/dot files' }, /not a safe absolute path/],
    [{ thread: 'docs', stateDir: '/home/u/.t3/worktrees/dotfiles/t3-x/.harness-climb' }, /inside a worktree/],
    ['{not json', /not valid JSON/],
    [['docs'], /thread name or an object/],
  ]
  for (const [args, pattern] of cases) {
    const { result, trace } = await run(args, () => { throw new Error('no agent expected') })
    assert.equal(trace.agents.length, 0, JSON.stringify(args))
    assert.equal(result.status, 'blocked', JSON.stringify(args))
    assert.match(result.error, pattern, JSON.stringify(args))
    assert.match(result.usage, /t3 workflow start harness-climb/)
  }
})

test('the default state directory is refused when the project is a linked worktree', async () => {
  const root = '/home/u/.t3/worktrees/dotfiles/t3-abc'
  const { result, trace } = await run('docs', () => { throw new Error('no agent expected') }, { root })

  assert.equal(trace.agents.length, 0)
  assert.equal(result.status, 'blocked')
  assert.match(result.error, /linked worktree/)

  const explicit = await run({ thread: 'docs', stateDir: '/home/u/Dev/dotfiles/.harness-climb' }, () => round(), { root })
  assert.equal(explicit.result.status, 'done')
  assert.match(explicit.trace.agents[0].prompt, /--state-dir \/home\/u\/Dev\/dotfiles\/\.harness-climb/)
})
