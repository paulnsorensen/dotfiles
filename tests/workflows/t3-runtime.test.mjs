import assert from 'node:assert/strict'
import { execFile } from 'node:child_process'
import { mkdtemp, readFile, readdir, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { promisify } from 'node:util'
import test from 'node:test'

import {
  AGENT_LIMIT, AGENT_POOL, CLAUDE_INSTANCE, MAX_PASSES, MODELS, ROLE_DEFAULTS, WORKTREE_RE,
  agentOptions, briefFor, decodeArgs, hash, makeRuntime, modelFor, newState, registerAll, resolveProject, runPasses, runWorkflow,
  t3Transport, toSchema,
} from '../../chezmoi/dot_t3/workflows/dotfiles/runtime.mjs'
import { Effect, SchemaError, Schema, WORKFLOW_DIR, createFakeT3, decode, fromPromise, runEffect } from './t3-harness.mjs'

const repo = resolve(import.meta.dirname, '../..')
const run = promisify(execFile)
const ctx = { name: 'wf', root: '/repo', base: 'origin/main' }

// A runtime whose agents answer through respond(name, prompt, opts).
function runtime(respond, extra = {}, state) {
  const calls = []
  const rt = makeRuntime({ Effect, Schema }, {
    ...ctx,
    transport: (name, prompt, opts) => fromPromise(async () => {
      calls.push({ name, prompt, opts })
      return respond(name, prompt, opts)
    }),
    invoke: (name, args, step) => fromPromise(async () => {
      calls.push({ name, args, step })
      return extra.child ? extra.child(name, args) : { ok: true }
    }),
    ...extra,
  }, state)
  return { rt, calls }
}
const go = (rt, body) => runEffect(Effect.gen(() => body(rt)))

test('toSchema converts the JSON Schema subset the workflows use', () => {
  const schema = toSchema(Schema, {
    type: 'object',
    required: ['id', 'kind', 'items'],
    properties: {
      id: { type: 'string', pattern: '^[a-z]+$' },
      kind: { type: 'string', enum: ['a', 'b'] },
      count: { type: 'integer' },
      items: { type: 'array', items: { type: 'boolean' }, minItems: 1, maxItems: 2 },
      meta: { type: 'object' },
      none: { type: 'null' },
    },
  })
  decode(schema, { id: 'abc', kind: 'a', items: [true], count: 3, meta: { any: 1 }, none: null })
  decode(schema, { id: 'abc', kind: 'b', items: [false, true] })
  for (const bad of [
    { id: 'ABC', kind: 'a', items: [true] },
    { id: 'abc', kind: 'c', items: [true] },
    { id: 'abc', kind: 'a', items: [] },
    { id: 'abc', kind: 'a', items: [true, true, true] },
    { id: 'abc', kind: 'a', items: [true], count: 1.5 },
    { id: 'abc', items: [true] },
    { id: 'abc', kind: 'a', items: ['yes'] },
  ]) {
    assert.throws(() => decode(schema, bad), SchemaError, JSON.stringify(bad))
  }
  assert.equal(toSchema(Schema, undefined), Schema.Unknown)
})

test('agentOptions maps model, effort, worktree isolation, title, and schema onto T3 agent options', () => {
  const schema = { type: 'object', required: ['ok'], properties: { ok: { type: 'boolean' } } }
  const plain = agentOptions(Schema, ctx, 'Do X.', { label: 'step:1' })
  assert.deepEqual(plain.model, { instanceId: CLAUDE_INSTANCE, model: MODELS.opus })
  assert.equal(plain.project, '/repo')
  assert.equal(plain.title, 'wf: step:1')
  assert.equal(plain.timeout, '2 hours')
  assert.equal(plain.returns, undefined)
  assert.equal(plain.workspace, undefined)

  const full = agentOptions(Schema, ctx, 'Do Y.', { label: 'b', model: 'haiku', effort: 'low', isolation: 'worktree', schema })
  assert.deepEqual(full.model, { instanceId: CLAUDE_INSTANCE, model: MODELS.haiku, options: [{ id: 'effort', value: 'low' }] })
  assert.deepEqual(full.workspace, { type: 'worktree', baseRef: 'origin/main', startFromOrigin: true })
  decode(full.returns, { ok: true })
  assert.throws(() => decode(full.returns, { ok: 'yes' }), SchemaError)
  assert.match(full.brief, /t3_submit_output/)
  assert.ok(full.brief.includes(JSON.stringify(schema)))

  assert.throws(() => agentOptions(Schema, ctx, 'x', { label: 'c', model: 'gpt' }), /unknown model/)
  assert.throws(() => agentOptions(Schema, ctx, 'x', { label: 'c', effort: 'huge' }), /unknown effort/)
  assert.throws(() => agentOptions(Schema, ctx, 'x', { label: 'c', isolation: 'container' }), /unknown isolation/)
})

test('an agent runs in the registered project and its brief names a linked checkout', () => {
  const linked = { ...ctx, root: '/wt/feature', project: '/repo' }
  const plain = agentOptions(Schema, linked, 'Read X.', { label: 'read' })
  assert.equal(plain.project, '/repo')
  assert.match(plain.brief, /checkout \/wt\/feature/)
  assert.match(plain.brief, /git -C \/wt\/feature/)
  const isolated = agentOptions(Schema, linked, 'Edit X.', { label: 'edit', isolation: 'worktree' })
  assert.equal(isolated.project, '/repo')
  assert.doesNotMatch(isolated.brief, /\/wt\/feature/)
  const same = agentOptions(Schema, { ...ctx, project: '/repo' }, 'Read X.', { label: 'read' })
  assert.doesNotMatch(same.brief, /git -C/)
})

test('a call that names only a role gets the model and effort of the role; the call can override both', () => {
  const effort = (value) => [{ id: 'effort', value }]
  assert.deepEqual(modelFor({ agentType: 'explorer' }), { instanceId: CLAUDE_INSTANCE, model: MODELS.sonnet, options: effort('medium') })
  assert.deepEqual(modelFor({ agentType: 'reviewer', model: 'opus' }).options, effort('high'))
  assert.deepEqual(modelFor({ agentType: 'runner', model: 'haiku', effort: 'low' }), { instanceId: CLAUDE_INSTANCE, model: MODELS.haiku, options: effort('low') })
  assert.throws(() => modelFor({ agentType: 'expolrer' }), /unknown role "expolrer"/)
})

test('the role defaults match agents/registry.yaml, and every role a workflow names has one', async () => {
  const registry = await readFile(resolve(repo, 'agents/registry.yaml'), 'utf8')
  for (const [role, { model, effort }] of Object.entries(ROLE_DEFAULTS)) {
    if (role === 'Plan') continue
    const entry = registry.match(new RegExp(`^  ${role}:\\n((?:(?:    .*)?\\n)+)`, 'm'))?.[1]
    assert.ok(entry, `${role} is not in the registry`)
    assert.equal(entry.match(/^ {6}claude: (\S+)$/m)?.[1], model, `${role} model`)
    assert.equal(entry.match(/^ {4}effort: (\S+)$/m)?.[1], effort, `${role} effort`)
  }
  const { MODULES } = await import(new URL('register.mjs', WORKFLOW_DIR).href)
  for (const { meta } of MODULES) {
    const source = await readFile(new URL(`${meta.name}.mjs`, WORKFLOW_DIR), 'utf8')
    for (const [, role] of source.matchAll(/agentType: '([^']+)'/g)) assert.ok(Object.hasOwn(ROLE_DEFAULTS, role), `${meta.name}: ${role}`)
  }
})

test('decodeArgs parses JSON text, keeps other text, and reports broken JSON', () => {
  assert.deepEqual(decodeArgs('{"a":1}'), { value: { a: 1 } })
  assert.deepEqual(decodeArgs('why {x}?'), { value: 'why {x}?' })
  assert.deepEqual(decodeArgs({ a: 1 }), { value: { a: 1 } })
  const broken = decodeArgs('{x} means what?')
  assert.equal(broken.value, '{x} means what?')
  assert.match(broken.error, /does not parse/)
})

test('the brief names the role contract and states the read-only limit only for read-only roles', () => {
  const explorer = briefFor('wf', 'Find X.', { agentType: 'explorer' })
  assert.match(explorer, /~\/\.claude\/agents\/explorer\.md/)
  assert.match(explorer, /read-only/)
  // Some read-only roles write a report, so the brief bans source edits and allows the named artifacts.
  assert.match(explorer, /Write only the artifact files that the task names/)
  assert.doesNotMatch(explorer, /delete files/)
  assert.ok(explorer.includes('Find X.'))
  const coder = briefFor('wf', 'Fix X.', { agentType: 'coder' })
  assert.match(coder, /agents\/coder\.md/)
  assert.doesNotMatch(coder, /read-only/)
  assert.doesNotMatch(briefFor('wf', 'Plain.'), /Role:/)
})

test('the T3 transport runs each agent in the shared pool and turns a failed step into a failure', async () => {
  const { T3, calls } = createFakeT3({ respond: ({ name }) => {
    if (name === 'bad') throw new Error('turn died')
    return { ok: true }
  } })
  const send = t3Transport({ T3, Effect, Schema }, ctx)
  const schema = { type: 'object', required: ['ok'], properties: { ok: { type: 'boolean' } } }
  assert.deepEqual(await runEffect(send('good', 'p', { label: 'good', schema })), { ok: true })
  await assert.rejects(runEffect(send('bad', 'p', { label: 'bad' })), /agent bad failed: turn died/)
  assert.deepEqual(calls.pools, [{ pool: AGENT_POOL, options: { limit: AGENT_LIMIT } }, { pool: AGENT_POOL, options: { limit: AGENT_LIMIT } }])
  assert.deepEqual(calls.agents.map((a) => a.name), ['good', 'bad'])
})

test('a repeated label gets a ~N step name; concurrent calls with one label fail; a missing label fails', async () => {
  const { rt, calls } = runtime(() => 'ok')
  await go(rt, function* ({ agent }) {
    yield* agent('a', { label: 'same' })
    yield* agent('b', { label: 'same' })
  })
  assert.deepEqual(calls.map((c) => c.name), ['same', 'same~2'])

  const slow = runtime(() => new Promise((r) => setTimeout(() => r('ok'), 5)))
  const results = await go(slow.rt, function* ({ agent, parallel }) {
    return yield* parallel([() => agent('x', { label: 'dup' }), () => agent('y', { label: 'dup' })])
  })
  assert.deepEqual(results, ['ok', null])
  assert.equal(slow.calls.length, 1)

  const bare = runtime(() => 'ok')
  await assert.rejects(go(bare.rt, function* ({ agent }) { return yield* agent('x', {}) }), /needs a label/)
})

test('a long step name is cut and keeps a hash', async () => {
  const { rt, calls } = runtime(() => 'ok')
  await go(rt, function* ({ agent }) { yield* agent('p', { label: 'x'.repeat(300) }) })
  assert.equal(calls[0].name.length, 120)
  assert.match(calls[0].name, /#[0-9a-f]{8}$/)
})

test('parallel and pipeline turn a failed item into null and keep order', async () => {
  const { rt } = runtime((name) => {
    if (name.startsWith('bad')) throw new Error('no')
    return name
  })
  const out = await go(rt, function* ({ agent, parallel, pipeline }) {
    const p = yield* parallel([
      () => agent('', { label: 'one' }),
      () => agent('', { label: 'bad-two' }),
      function* () { return `${yield* agent('', { label: 'three' })}!` },
      () => 4,
    ])
    const q = yield* pipeline(['a', 'b', 'c'],
      (v) => (v === 'b' ? null : agent('', { label: `s1:${v}` })),
      function* (v, original) { return original === 'c' ? yield* agent('', { label: 'bad-c' }) : `${v}+` })
    return { p, q }
  })
  assert.deepEqual(out.p, ['one', null, 'three!', 4])
  assert.deepEqual(out.q, ['s1:a+', null, null])
})

test('attempt and orElse catch failures and thrown errors; a bare failure ends the body', async () => {
  const { rt } = runtime((name) => {
    // A repeat of the label 'bad' runs as step 'bad~2'.
    if (name.startsWith('bad')) throw new Error('agent broke')
    return 'fine'
  })
  const out = await go(rt, function* ({ agent, attempt, orElse, gen }) {
    const ok = yield* attempt(agent('', { label: 'good' }))
    const failed = yield* attempt(agent('', { label: 'bad' }))
    const thrown = yield* attempt(gen(function* () { throw new Error('boom') }))
    const fallback = yield* orElse(agent('', { label: 'bad' }), (e) => `fallback: ${e.message}`)
    return { ok, failed: failed.error.message, thrown: thrown.error.message, fallback }
  })
  assert.deepEqual(out, { ok: { value: 'fine' }, failed: 'agent broke', thrown: 'boom', fallback: 'fallback: agent broke' })

  let after = false
  await assert.rejects(go(rt, function* ({ agent }) {
    try {
      yield* agent('', { label: 'bad' })
    } catch {
      // A failed effect never throws into the generator.
      return 'caught'
    }
    after = true
  }), /agent broke/)
  assert.equal(after, false)
})

test('workflow() names a child run by its arguments and fails on a run that did not complete', async () => {
  const { rt, calls } = runtime(() => null, {
    child: (name, args) => {
      if (args === 'fail') throw new Error('brie-ground stopped: no')
      return { answer: args }
    },
  })
  const out = await go(rt, function* ({ workflow, attempt }) {
    const first = yield* workflow('brie-ground', 'q1')
    const failed = yield* attempt(workflow('brie-ground', 'fail'))
    return { first, failed: failed.error.message }
  })
  assert.deepEqual(out, { first: { answer: 'q1' }, failed: 'brie-ground stopped: no' })
  assert.equal(calls[0].step, `workflow:brie-ground:${hash(JSON.stringify('q1'))}`)
})

test('ask maps a T3 Option answer to the answer or null', async () => {
  const answers = { yes: { _tag: 'Some', value: { choice: 'approve' } }, none: { _tag: 'None' } }
  const T3 = { ask: (name) => Effect.succeed(answers[name]) }
  const Option = { isNone: (o) => o._tag === 'None' }
  const rt = makeRuntime({ Effect, Schema, T3, Option }, { ...ctx, transport: () => Effect.succeed(null), invoke: () => Effect.succeed(null) })
  assert.deepEqual(await go(rt, function* ({ ask }) { return yield* ask('yes', {}) }), { choice: 'approve' })
  assert.equal(await go(rt, function* ({ ask }) { return yield* ask('none', {}) }), null)
})

test('a later pass reuses agents an earlier pass ran with the same prompt and options', async () => {
  const sent = []
  const mod = {
    meta: { name: 'loop' },
    * body({ agent, args }) {
      const shared = yield* agent('survey', { label: 'survey' })
      const own = yield* agent(`act on ${args}`, { label: 'act' })
      return { shared, own, args }
    },
    * next(rt, result) {
      return result.args === 'one' ? 'two' : undefined
    },
  }
  const transport = (name, prompt) => fromPromise(async () => { sent.push(name); return prompt })
  const { result } = await runEffect(runPasses({ Effect, Schema }, mod, { ...ctx, args: 'one', transport, invoke: () => Effect.succeed(null) }))
  assert.deepEqual(result, { shared: 'survey', own: 'act on two', args: 'two' })
  assert.deepEqual(sent, ['survey', 'act', 'act~2'])
})

test('a fresh call runs again in a later pass', async () => {
  const sent = []
  const mod = {
    meta: { name: 'loop' },
    * body({ agent, args }) { return { head: yield* agent('read the head', { label: 'recon', fresh: true }), args } },
    * next(rt, result) { return result.args === 'one' ? 'two' : undefined },
  }
  const transport = (name) => fromPromise(async () => { sent.push(name); return sent.length })
  const { result } = await runEffect(runPasses({ Effect, Schema }, mod, { ...ctx, args: 'one', transport, invoke: () => Effect.succeed(null) }))
  assert.deepEqual(result, { head: 2, args: 'two' })
  assert.deepEqual(sent, ['recon', 'recon~2'])
})

test('a run starts no agent past its limit, and the work done so far stays', async () => {
  const { rt, calls } = runtime((name) => name, { maxAgents: 2 })
  const out = await go(rt, function* ({ agent, parallel }) {
    return yield* parallel(['a', 'b', 'c'].map((label) => () => agent('', { label })))
  })
  assert.deepEqual(out, ['a', 'b', null])
  assert.equal(calls.length, 2)
  assert.ok(rt.logs.some((l) => /agent c not started: this run reached its limit of 2 agents/.test(l)))
})

test('a run stops asking for more passes at the pass limit', async () => {
  let passes = 0
  const mod = { meta: { name: 'endless' }, * body() { passes++; return passes }, * next() { return 'again' } }
  const { result } = await runEffect(runPasses({ Effect, Schema }, mod, { ...ctx, transport: () => Effect.succeed(null), invoke: () => Effect.succeed(null) }))
  assert.equal(result, MAX_PASSES)
})

test('a pass does not reuse an agent call it repeats itself', async () => {
  const state = newState()
  const { rt, calls } = runtime(() => 'ok', {}, state)
  await go(rt, function* ({ agent }) {
    yield* agent('same', { label: 'poll' })
    yield* agent('same', { label: 'poll' })
  })
  assert.deepEqual(calls.map((c) => c.name), ['poll', 'poll~2'])
})

const moduleOf = (body, extra = {}) => ({ meta: { name: 'wf' }, version: 1, body, ...extra })

test('runWorkflow returns blocked when the project does not resolve', async () => {
  const { T3, calls } = createFakeT3({ step: () => { throw new Error('project must be an absolute path to a git checkout') } })
  const out = await runEffect(runWorkflow({ T3, Effect, Schema }, moduleOf(function* () { return 'never' }), { project: 'rel' }, {}))
  assert.deepEqual(out, { status: 'blocked', error: 'wf: project must be an absolute path to a git checkout' })
  assert.deepEqual(calls.titles, ['wf: ""'])
})

test('runWorkflow adds the body log to a top-level object result but not to a child result', async () => {
  const { T3 } = createFakeT3({ step: () => ({ root: '/repo', project: '/repo', base: 'origin/main' }) })
  const mod = moduleOf(function* ({ log, root, base }) { log('hello'); return { root, base } })
  const top = await runEffect(runWorkflow({ T3, Effect, Schema }, mod, { project: '/repo', args: 'q' }, {}))
  assert.deepEqual(top, { root: '/repo', base: 'origin/main', _log: ['hello'] })
  const child = await runEffect(runWorkflow({ T3, Effect, Schema }, mod, { project: '/repo', child: true }, {}))
  assert.deepEqual(child, { root: '/repo', base: 'origin/main' })
})

test('registerAll registers every module with one payload, its version, and its question kinds', () => {
  const { T3, calls } = createFakeT3()
  const handles = registerAll({ T3, Effect, Schema }, [
    moduleOf(function* () {}),
    { meta: { name: 'asker' }, version: 3, asks: { approval: 'Approve?' }, * body() {} },
  ])
  assert.deepEqual(Object.keys(handles), ['wf', 'asker'])
  assert.deepEqual(calls.workflows.map((w) => [w.name, w.opts.version, w.opts.asks]), [['wf', 1, undefined], ['asker', 3, { approval: 'Approve?' }]])
  const { payload } = calls.workflows[0].opts
  decode(payload, { project: '/repo' })
  decode(payload, { project: '/repo', args: { any: 'thing' }, base: 'origin/main', child: true })
  assert.throws(() => decode(payload, { args: 'q' }), SchemaError)
})

// Runs a registered workflow body the way T3 does: through its handle's payload.
async function runRegistered(name, input, fixtures) {
  const { register } = await import(new URL('register.mjs', WORKFLOW_DIR).href)
  const project = { root: '/repo', project: '/repo', base: 'origin/main' }
  const { T3, calls } = createFakeT3({ ...fixtures, step: ({ name: step }) => (step === 'project' ? project : fixtures.step(step)) })
  register({ T3, Effect, Schema })
  const { body, opts } = calls.workflows.find((w) => w.name === name)
  decode(opts.payload, input)
  return { result: await runEffect(body(input)), calls }
}

test('a registered body starts its child run through T3 and reports a child that fails', async () => {
  const input = { project: '/repo', args: 'why?', maxAgents: 5 }
  const good = await runRegistered('deep-research', input, { invoke: () => ({ outcome: 'completed', value: { answer: 42 } }) })
  assert.equal(good.result.answer, 42)
  const [child] = good.calls.invokes
  assert.deepEqual(child.handle, { name: 'brie-ground' })
  assert.deepEqual(child.payload, { project: '/repo', base: 'origin/main', child: true, args: 'why?', maxAgents: 5 })
  const bad = await runRegistered('deep-research', input, { invoke: () => ({ outcome: 'failed', reason: 'cancelled' }) })
  assert.match(bad.result.error, /brie-ground failed: brie-ground failed: cancelled/)
  assert.equal(bad.result.question, 'why?')
})

test('a registered body keeps its code step results when its agent step fails', async () => {
  const { result, calls } = await runRegistered('session-report', { project: '/repo', args: { reports: ['tools'] } }, {
    step: () => '| tools |',
    respond: () => { throw new Error('turn died') },
  })
  assert.match(result.error, /analysis failed/)
  assert.deepEqual(result.tables, [{ report: 'tools', table: '| tools |' }])
  assert.ok(result._log.some((l) => /turn died/.test(l)))
  assert.equal(calls.agents[0].opts.model.model, MODELS.sonnet)
})

test('runWorkflow refuses a maxAgents that is not a positive integer', async () => {
  const { T3 } = createFakeT3({ step: () => ({ root: '/repo', project: '/repo', base: 'origin/main' }) })
  for (const maxAgents of [0, -1, 1.5]) {
    const out = await runEffect(runWorkflow({ T3, Effect, Schema }, moduleOf(function* () { return 'never' }), { project: '/repo', maxAgents }, {}))
    assert.deepEqual(out, { status: 'blocked', error: 'wf: maxAgents must be a positive integer' })
  }
})

test('exec runs a command as a named code step and returns its stdout', async () => {
  const seen = []
  const rt = makeRuntime({ Effect, Schema }, {
    ...ctx,
    exec: (name, file, args, opts) => fromPromise(async () => { seen.push({ name, file, args, opts }); return 'out' }),
  })
  assert.equal(await runEffect(rt.exec('step:a', '~/bin/tool', ['x'], { timeout: 5 })), 'out')
  assert.equal(await runEffect(rt.exec('step:a', 'tool')), 'out')
  assert.deepEqual(seen.map((s) => s.name), ['step:a', 'step:a~2'])
  assert.deepEqual(seen[0], { name: 'step:a', file: '~/bin/tool', args: ['x'], opts: { timeout: 5 } })
  assert.throws(() => rt.exec('', 'tool'), /needs a label/)
})

test('the T3 exec step runs the command in the checkout and fails with its error text', async () => {
  const { T3, calls } = createFakeT3()
  const { t3Exec } = await import('../../chezmoi/dot_t3/workflows/dotfiles/runtime.mjs')
  const send = t3Exec({ T3, Effect, Schema }, { ...ctx, root: repo })
  assert.equal((await runEffect(send('where', 'pwd', [], {}))).trim(), repo)
  assert.equal(await runEffect(send('echo', 'node', ['-e', 'process.stdout.write("hi")'], {})), 'hi')
  await assert.rejects(runEffect(send('bad', 'node', ['-e', 'process.stderr.write("boom"); process.exit(3)'], {})), /failed: .*boom/)
  assert.equal(await runEffect(send('paused', 'node', ['-e', 'process.stdout.write("{}"); process.exit(1)'], { okCodes: [1] })), '{}')
  await assert.rejects(runEffect(send('crashed', 'node', ['-e', 'process.stderr.write("Traceback"); process.exit(1)'], { okCodes: [1] })), /failed: exit 1: Traceback$/)
  await assert.rejects(runEffect(send('other', 'node', ['-e', 'process.exit(3)'], { okCodes: [1] })), /failed: exit 3$/)
  await assert.rejects(runEffect(send('missing', '/no/such/tool', [], { okCodes: [1] })), /failed: .*ENOENT/)
  await assert.rejects(runEffect(send('stdout', 'node', ['-e', 'process.stdout.write("x".repeat(900) + "{\\"status\\":\\"error\\"}"); process.exit(2)'], {})), /failed: exit 2: x+\{"status":"error"\}$/)
  await assert.rejects(runEffect(send('slow', 'node', ['-e', 'process.stdout.write("partial"); setInterval(() => {}, 1000)'], { timeout: 1500 })), /failed: timed out after 1500 ms/)
  assert.ok(calls.steps.length >= 9)
})

test('the runtime exposes the main checkout as project, or root when the context has none', () => {
  assert.equal(makeRuntime({ Effect, Schema }, { ...ctx, root: '/wt/feature', project: '/main' }).project, '/main')
  assert.equal(makeRuntime({ Effect, Schema }, ctx).project, '/repo')
})

test('resolveProject finds the checkout root, its registered project, and the origin default branch', async (t) => {
  const dir = await mkdtemp(join(tmpdir(), 't3-project-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  const git = (...args) => run('git', args, { cwd: dir })
  await git('init', '-q', '-b', 'trunk')
  await git('-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-q', '--allow-empty', '-m', 'init')
  await git('update-ref', 'refs/remotes/origin/trunk', 'HEAD')
  await assert.rejects(resolveProject(dir), /cannot find origin\/HEAD/)
  await git('symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/trunk')
  const main = (await git('rev-parse', '--show-toplevel')).stdout.trim()
  assert.deepEqual(await resolveProject(dir), { root: main, project: main, base: 'origin/trunk' })
  assert.deepEqual(await resolveProject(dir, 'origin/trunk'), { root: main, project: main, base: 'origin/trunk' })
  await assert.rejects(resolveProject(dir, 'origin/missing'))
  await assert.rejects(resolveProject('relative/path'), /absolute path/)

  // T3 starts agents only in a registered project, which is the main checkout
  // of a linked worktree, so a worktree resolves to its main checkout.
  const wtParent = await mkdtemp(join(tmpdir(), 't3-linked-'))
  t.after(() => rm(wtParent, { recursive: true, force: true }))
  await git('worktree', 'add', '-q', '-b', 'feature', join(wtParent, 'feature'))
  const linked = (await run('git', ['rev-parse', '--show-toplevel'], { cwd: join(wtParent, 'feature') })).stdout.trim()
  assert.deepEqual(await resolveProject(join(wtParent, 'feature')), { root: linked, project: main, base: 'origin/trunk' })
})

test('the worktree pattern matches T3 worktrees and not Claude ones', () => {
  assert.match('/home/u/.t3/worktrees/dotfiles/t3-1f198c92', WORKTREE_RE)
  assert.doesNotMatch('/home/u/repo/.claude/worktrees/agent-1', WORKTREE_RE)
  assert.doesNotMatch('/home/u/.t3/worktrees/dotfiles', WORKTREE_RE)
  assert.doesNotMatch('relative/worktrees/a/b', WORKTREE_RE)
  for (const tail of ['/', '/inner', '\n/etc', ' x', ';id']) assert.doesNotMatch(`/home/u/.t3/worktrees/dotfiles/t3-1${tail}`, WORKTREE_RE, JSON.stringify(tail))
})

test('the runtime models are the T3 Claude favorites', async () => {
  const t3 = await readFile(resolve(repo, 'chezmoi/.chezmoidata/t3.yaml'), 'utf8')
  assert.match(t3, new RegExp(`^\\s+${CLAUDE_INSTANCE}:\\n\\s+driver: ${CLAUDE_INSTANCE}$`, 'm'))
  for (const model of Object.values(MODELS)) {
    assert.ok(t3.includes(`{provider: ${CLAUDE_INSTANCE}, model: ${model}}`), `${model} is not a T3 favorite`)
  }
})

// Blank out comments and string or template literals, so a scan sees only code.
function codeOnly(source) {
  return source
    .replace(/\/\*[\s\S]*?\*\//g, '')
    .replace(/\/\/.*$/gm, '')
    .replace(/`(?:\\[\s\S]|[^`\\])*`/g, '``')
    .replace(/'(?:\\.|[^'\\\n])*'/g, "''")
    .replace(/"(?:\\.|[^"\\\n])*"/g, '""')
}

test('every registered module has the module shape and replay-safe code', async () => {
  const { MODULES } = await import(new URL('register.mjs', WORKFLOW_DIR).href)
  const files = (await readdir(WORKFLOW_DIR)).filter((f) => f.endsWith('.mjs') && !['runtime.mjs', 'register.mjs'].includes(f)).sort()
  assert.deepEqual(MODULES.map((m) => `${m.meta.name}.mjs`).sort(), files)
  const generator = Object.getPrototypeOf(function* () {}).constructor
  for (const mod of MODULES) {
    const { name } = mod.meta
    assert.ok(typeof mod.meta.description === 'string' && mod.meta.description.trim(), `${name}: meta.description`)
    assert.ok(Number.isInteger(mod.version) && mod.version >= 1, `${name}: version`)
    assert.ok(mod.body instanceof generator, `${name}: body must be a generator function`)
    if (mod.next !== undefined) assert.ok(mod.next instanceof generator, `${name}: next must be a generator function`)
    const source = await readFile(new URL(`${name}.mjs`, WORKFLOW_DIR), 'utf8')
    assert.doesNotMatch(source, /^\s*import\s[^;]*?from\s+['"](?!\.\/)/m, `${name}: imports from outside the workflow folder`)
    const code = codeOnly(source)
    for (const banned of ['process', 'require', 'setTimeout', 'setInterval', 'fetch', 'console', 'await', 'async', 'budget']) {
      assert.doesNotMatch(code, new RegExp(`(?<![.\\w$])${banned}(?![\\w$])`), `${name}: uses ${banned}`)
    }
    assert.doesNotMatch(code, /Date\.now|Math\.random|new Date\(\)/, `${name}: reads the clock or a random number`)
  }
})
