// move-my-cheese in T3: next() asks the user at a gate and runs the answer as the next pass of the same run.
import assert from 'node:assert/strict'
import test from 'node:test'

import { asks, next } from '../../chezmoi/dot_t3/workflows/dotfiles/move-my-cheese.mjs'
import { aged, approveP1, builtConsolidation, consolidatePlan, detail, keepPlanRoutes, plain, planRoutes, run, sha } from './move-my-cheese.fixtures.mjs'

// Answers each question in turn and records it. An answer function receives the question.
const asker = (...answers) => {
  const asked = []
  const ask = (name, opts) => {
    asked.push({ name, ...opts })
    const answer = answers[asked.length - 1]
    if (answer === undefined) throw new Error(`unexpected question ${name}`)
    return typeof answer === 'function' ? answer(opts) : answer
  }
  return { ask, asked }
}
const count = (labels, label) => labels.filter((l) => l === label).length
const values = (q) => q.choices.map((c) => c.value)
const revise = { verdict: 'revise', chosen: 'P-1', concerns: ['split the helper'], guidance: '' }
const QUESTIONS = ['which helper wins?', 'keep the old name?']

test('approve executes the plan in the next pass: recon reads GitHub again, and survey and planning do not run twice', async () => {
  const { ask, asked } = asker({ choice: 'approve' })
  const { result, labels } = await run({ prs: [1, 2], mergeMethod: 'rebase' }, builtConsolidation(), null, ask)
  assert.equal(result.status, 'ready')
  assert.equal(asked.length, 1)
  const [q] = asked
  assert.match(q.name, /^approve:\d+$/)
  assert.equal(q.kind, 'approval')
  assert.ok(q.title.length < 200)
  assert.deepEqual(values(q), ['approve', 'revise', 'stop'])
  assert.equal(q.choices.find((c) => c.value === 'revise').requireReason, true)
  assert.match(q.data.digest, /^[0-9a-f]{16}$/)
  assert.ok(q.data.landing && q.data.estimate)
  for (const label of ['recon:index', 'recon:detail']) assert.equal(count(labels, label), 2, label)
  for (const label of ['survey:1', 'survey:2', 'tensions', 'plan:minimal']) assert.equal(count(labels, label), 1, label)
  assert.equal(count(labels, 'publish'), 1)
})

test('a PR that moves while the approval question is open is not built, reviewed, or merged', async () => {
  let moved = false
  const { ask } = asker(() => { moved = true; return { choice: 'approve' } })
  const routes = keepPlanRoutes([['recon:detail', () => ({ prs: [aged(1), moved ? aged(2, { head_sha: sha(2, 9) }) : aged(2)] })]])
  const { result, labels } = await run({ prs: [1, 2], land: true }, routes, null, ask)
  assert.equal(result.status, 'needs-replan')
  assert.match(result.reasons.join('; '), /#2/)
  assert.equal(labels.some((l) => /^(target|age|review|merge):/.test(l)), false)
})

test('revise passes the reason to one planner, and the run asks again on the revised plan', async () => {
  const { ask, asked } = asker({ choice: 'revise', reason: 'rename the summary' }, { choice: 'stop' })
  const routes = planRoutes([['plan:revise', consolidatePlan({ summary: 'combined' })], ['advise:plan:revise', approveP1]])
  const { result, labels, call } = await run({ prs: [1, 2] }, routes, null, ask)
  assert.equal(result.status, 'needs-approval')
  assert.equal(result.plan_source, 'revise')
  assert.equal(result.revision, 'rename the summary')
  assert.ok(call('plan:revise').prompt.includes(JSON.stringify('rename the summary')))
  assert.equal(asked.length, 2)
  assert.notEqual(asked[0].name, asked[1].name)
  assert.equal(labels.includes('publish'), false)
})

for (const [why, answer] of [['stop', { choice: 'stop' }], ['a timeout', null]]) {
  test(`${why} at the approval question ends with the needs-approval result`, async () => {
    const { ask, asked } = asker(answer)
    const { result, labels } = await run({ prs: [1, 2] }, builtConsolidation(), null, ask)
    assert.equal(result.status, 'needs-approval')
    assert.equal(asked.length, 1)
    assert.equal(labels.some((l) => l.startsWith('target:') || l === 'publish'), false)
  })
}

test('needs-input asks each open question and keys the answers by number; the planner decides a skipped question', async () => {
  const { ask, asked } = asker({ choice: 'answer', reason: 'the helper in #1' }, { choice: 'skip' }, { choice: 'stop' })
  const routes = planRoutes([
    ['plan:minimal', consolidatePlan({ open_questions: QUESTIONS })],
    ['plan:answers', consolidatePlan()],
    ['advise:plan:answers', approveP1],
  ])
  const { result, call } = await run({ prs: [1, 2] }, routes, null, ask)
  assert.equal(result.status, 'needs-approval')
  assert.equal(result.plan_source, 'answers')
  const [q1, q2] = asked
  assert.match(q1.name, /^input:\d+:1$/)
  assert.match(q2.name, /^input:\d+:2$/)
  assert.equal(q1.kind, 'input')
  assert.equal(q1.title, QUESTIONS[0])
  assert.deepEqual(values(q1), ['answer', 'skip'])
  assert.equal(q1.choices[0].requireReason, true)
  const planner = call('plan:answers').prompt
  assert.ok(planner.includes('"answer": "the helper in #1"'))
  assert.ok(planner.includes(`"question": "${QUESTIONS[1]}"`))
  assert.match(planner, /leaves this question to you/)
})

test('needs-input ends the run when a question times out', async () => {
  const routes = planRoutes([['plan:minimal', consolidatePlan({ open_questions: QUESTIONS })]])
  const { ask, asked } = asker({ choice: 'answer', reason: 'x' }, null)
  const { result, labels } = await run({ prs: [1, 2] }, routes, null, ask)
  assert.equal(result.status, 'needs-input')
  assert.equal(asked.length, 2)
  assert.equal(labels.includes('plan:answers'), false)
})

test('when the advisor cannot settle, the user picks a candidate and the next pass executes it', async () => {
  const { ask, asked } = asker((q) => ({ choice: q.choices[0].value }))
  const routes = builtConsolidation([['advise:plan:0', revise], ['advise:plan:1', revise]])
  const { result } = await run({ prs: [1, 2] }, routes, null, ask)
  assert.equal(result.status, 'ready')
  const [q] = asked
  assert.match(q.name, /^choose:\d+$/)
  assert.equal(q.kind, 'input')
  assert.deepEqual(values(q), [...q.data.candidates.map((c) => c.id), 'stop'])
  assert.match(q.choices[0].description, new RegExp(`^${q.data.candidates[0].angle}: approve, build this plan now and push it; merge nothing$`))
})

test('a picked candidate with open questions asks them, then asks for approval before it builds', async () => {
  const { ask, asked } = asker((q) => ({ choice: q.choices[0].value }), { choice: 'answer', reason: 'the helper in #1' }, { choice: 'answer', reason: 'yes' }, { choice: 'stop' })
  const routes = planRoutes([
    ['plan:answers', consolidatePlan()],
    ['advise:plan:answers', approveP1],
    ['advise:plan:0', revise], ['advise:plan:1', revise],
    ['plan:minimal', consolidatePlan({ open_questions: QUESTIONS })],
  ])
  const { result, labels } = await run({ prs: [1, 2] }, routes, null, ask)
  assert.equal(result.status, 'needs-approval')
  assert.deepEqual(asked.map((q) => q.name.replace(/\d+/, 'N')), ['choose:N', 'input:N:1', 'input:N:2', 'approve:N'])
  assert.match(asked[0].choices[0].description, /answer 2 open question\(s\), then approve/)
  assert.equal(labels.some((l) => l.startsWith('target:')), false)
})

test('the approval question says when the run merges', () => {
  const describe = (args) => step(args, { status: 'needs-approval', landing, digest: 'd' }, () => null).asked[0].choices[0].description
  assert.match(describe({}), /merge nothing/)
  assert.match(describe({ land: true }), /merge each PR when it is ready/)
})

// Drives next() with a stub ask; the stub returns without yielding, so one step finishes the generator.
const step = (args, result, answer) => {
  const asked = []
  const rt = { args, pass: 3, * ask(name, opts) { asked.push({ name, ...opts }); return answer(opts) } }
  return { value: next(rt, result).next().value, asked }
}
const landing = { inputs: [1, 2], plan: consolidatePlan() }

test('next carries caller flags from string args and replaces the plan args', () => {
  const args = JSON.stringify({ stacks: '7', land: true, auto: true, allowNoChecks: true, mergeMethod: 'merge', all: true, includeDrafts: true, expandStacks: false, research: true, answers: { 1: 'old' }, revise: 'old', plan: {}, approve: 'old' })
  const { value } = step(args, { status: 'needs-approval', landing, digest: 'd'.repeat(16) }, () => ({ choice: 'approve' }))
  assert.deepEqual(plain(value), {
    land: true, auto: true, allowNoChecks: true, mergeMethod: 'merge', all: true, includeDrafts: true, expandStacks: false, research: true,
    prs: [1, 2], plan: landing, approve: 'd'.repeat(16),
  })
})


test('next ends the run on any other result and declares its questions', () => {
  for (const result of [{ status: 'ready' }, { status: 'blocked', error: 'x' }, { status: 'needs-input', landing, questions: [] }, null]) {
    const { value, asked } = step({}, result, () => ({ choice: 'approve' }))
    assert.equal(value, undefined)
    assert.equal(asked.length, 0)
  }
  assert.deepEqual(Object.keys(asks).sort(), ['approval', 'input'])
  const long = step({}, { status: 'needs-input', landing, digest: 'f', questions: ['x'.repeat(300)] }, () => null)
  assert.ok(long.asked[0].title.length < 200)
  assert.equal(long.value, undefined)
})
