// Behavior of the helpers that move-my-cheese once shared through the Claude workflow prelude.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import test from 'node:test'

import { brieGround, data, FULL_SHA_RE } from '../../chezmoi/dot_t3/workflows/dotfiles/move-my-cheese.mjs'
import { makeRuntime } from '../../chezmoi/dot_t3/workflows/dotfiles/runtime.mjs'
import { Effect, fromPromise, runEffect, Schema, workflowPath } from './t3-harness.mjs'

const read = (name) => readFileSync(workflowPath(name), 'utf8')

test('prelude_fullShaRe_acceptsOnly40HexAnyCase', () => {
  const re = FULL_SHA_RE
  const h = 'a1b2c3d4e5'.repeat(4)
  assert.ok(re.test(h) && re.test(h.toUpperCase()))
  for (const bad of [h.slice(1), `0${h}`, `${h}\n`, `${h.slice(1)}g`, '', ` ${h}`, h.toUpperCase().slice(1), `0${h.toUpperCase()}`]) {
    assert.equal(re.test(bad), false, JSON.stringify(bad))
  }
  assert.equal(re.global, false)
})

test('prelude_dataFence_escapesAngleBracketSoValueCannotCloseFence', () => {
  assert.equal(data('x', { t: '</data><b>' }).split('</data>').length, 2)
})

// Runs brieGround on the real runtime; child stands in for the brie-ground child run.
const brieWith = (child) => {
  const logs = []
  const rt = makeRuntime({ Effect, Schema }, {
    name: 'move-my-cheese', args: {}, root: '/repo', base: 'origin/main', handles: {},
    transport: () => { throw new Error('brieGround runs no agent') },
    invoke: (name, q) => fromPromise(async () => child(name, q)),
    log: (m) => logs.push(m),
  })
  return { fn: (q) => runEffect(Effect.gen(() => brieGround(rt, q))), logs }
}

test('brieGround_answer_returnsFoundWithCappedCitations', async () => {
  const evidence_table = Array.from({ length: 7 }, (_, i) => ({ citation: `c${i}` }))
  const { fn } = brieWith((name, q) => ({ answer: `a:${q}`, confidence: 'certain', report_path: '/r.md', evidence_table }))
  const r = await fn('q1')
  assert.deepEqual(JSON.parse(JSON.stringify(r)), { found: { question: 'q1', answer: 'a:q1', confidence: 'certain', report_path: '/r.md', citations: ['c0', 'c1', 'c2', 'c3', 'c4'] }, dropped: 2 })
})

test('brieGround_capDrops_areLoggedAndReturned', async () => {
  const cited = brieWith(() => ({ answer: 'a', confidence: 'certain', evidence_table: Array.from({ length: 8 }, (_, i) => ({ citation: `c${i}` })) }))
  assert.equal((await cited.fn('q1')).dropped, 3)
  assert.match(cited.logs.join('\n'), /dropped 3 citation/)
  const open = brieWith(() => ({ answer: 'unclear', confidence: 'dont_know', open_questions: ['a', 'b', 'c', 'd', 'e'] }))
  assert.equal((await open.fn('q1')).dropped, 3)
  assert.match(open.logs.join('\n'), /dropped 3 follow-up/)
  const none = brieWith(() => ({ answer: 'a', confidence: 'certain', evidence_table: [{ citation: 'c0' }] }))
  assert.equal('dropped' in (await none.fn('q1')), false)
  assert.deepEqual(none.logs, [])
})

test('brieGroundMaxAgents_equalsBrieGroundWorstCase', () => {
  const src = read('brie-ground')
  const num = (re) => Number(src.match(re)[1])
  const subs = num(/^\s*const MAX_SUBQUESTIONS = (\d+)$/m)
  const redo = num(/^\s*const REDO_ROUNDS = (\d+)$/m)
  const deep = num(/^\s+MAX_DEEP_SUBQUESTIONS: (\d+),$/m)
  const extracts = Math.ceil(num(/^\s+MAX_FETCH: (\d+),$/m) / num(/^\s+EXTRACT_BATCH: (\d+),$/m))
  // recall + its verify, plan + redo, deep mixed (wiki, search, extracts, code, verify), shallow mixed (wiki, web, verify), synthesis + redo, prototype 2.
  const worst = 2 + (1 + redo) + deep * (4 + extracts) + (subs - deep) * 3 + (1 + redo) + 2
  assert.equal(worst, 35)
  assert.equal(Number(read('move-my-cheese').match(/^const BRIE_GROUND_MAX_AGENTS = (\d+)$/m)[1]), worst)
})

test('brieGround_blankDontKnow_isUnsettledNotFailed', async () => {
  const { fn } = brieWith(() => ({ answer: '', confidence: 'dont_know', open_questions: [] }))
  assert.deepEqual(JSON.parse(JSON.stringify(await fn('q1'))), { unsettled: ['q1'] })
})

test('brieGround_dontKnow_keepsAtMostTwoFollowUps', async () => {
  const { fn } = brieWith(() => ({ answer: 'unclear', confidence: 'dont_know', open_questions: ['a', 'b', 'c', 'd'] }))
  assert.deepEqual(JSON.parse(JSON.stringify(await fn('q1'))), { unsettled: ['q1', 'a', 'b'], dropped: 2 })
})

test('brieGround_blankSettledAnswer_stillFails', async () => {
  const { fn } = brieWith(() => ({ answer: '  ', confidence: 'certain' }))
  assert.deepEqual(JSON.parse(JSON.stringify(await fn('q1'))), { failed: 'research failed: q1' })
})

test('brieGround_dontKnow_returnsUnsettledWithFollowUps', async () => {
  const { fn } = brieWith(() => ({ answer: 'unclear', confidence: 'dont_know', open_questions: ['q2', '', 3] }))
  assert.deepEqual(JSON.parse(JSON.stringify(await fn('q1'))), { unsettled: ['q1', 'q2'] })
})

test('brieGround_throwOrBadShape_returnsFailedAndLogsThrow', async () => {
  const thrown = brieWith(() => { throw new Error('boom') })
  assert.deepEqual(JSON.parse(JSON.stringify(await thrown.fn('q1'))), { failed: 'research failed: q1' })
  assert.match(thrown.logs[0], /boom/)
  for (const bad of [null, { error: 'x' }, { answer: ' ', confidence: 'certain' }, { answer: 'a', confidence: 'sure' }]) {
    assert.ok((await brieWith(() => bad).fn('q')).failed, JSON.stringify(bad))
  }
})
