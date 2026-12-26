// Offline harness for the dotfiles T3 workflows (chezmoi/dot_t3/workflows/dotfiles).
//
// It runs a workflow body on the real runtime.mjs with a small fake of the
// Effect API, so tests cover the runtime's naming, parallel, pipeline, and
// failure handling, not a stub of them. The fake follows the Effect rule the
// bodies depend on: a failed effect stops the generator and never throws into
// it, so a try/catch around `yield*` cannot catch it.
//
// createRuntime() and loadWorkflow() keep the shape of harness.mjs, so a test
// passes promise-returning `agent` and `workflow` stubs and reads `trace`.

import { fileURLToPath, pathToFileURL } from 'node:url'

import { makeRuntime, runPasses } from '../../chezmoi/dot_t3/workflows/dotfiles/runtime.mjs'
import { SchemaError, validate } from './harness.mjs'

export { SchemaError, validate }

export const WORKFLOW_DIR = new URL('../../chezmoi/dot_t3/workflows/dotfiles/', import.meta.url)
export const workflowPath = (name) => fileURLToPath(new URL(`${name}.mjs`, WORKFLOW_DIR))

// The payload of Effect.fail. A rejection with any other value is a defect.
class Fail {
  constructor(error) {
    this.error = error
  }
}

export class FakeEffect {
  constructor(run) {
    this.run = run
  }

  * [Symbol.iterator]() {
    return yield this
  }
}

const make = (run) => new FakeEffect(run)

export const Effect = {
  gen: (f) => make(async () => {
    const it = f()
    let input
    for (;;) {
      const step = it.next(input)
      if (step.done) return step.value
      if (!(step.value instanceof FakeEffect)) throw new TypeError(`a body yielded a non-effect: ${String(step.value)}`)
      // A failure rejects here and leaves the generator; it.throw() is never called.
      input = await step.value.run()
    }
  }),
  fn: (g) => (...args) => Effect.gen(() => g(...args)),
  succeed: (value) => make(async () => value),
  fail: (error) => make(async () => { throw new Fail(error) }),
  sync: (f) => make(async () => f()),
  map: (effect, f) => make(async () => f(await effect.run())),
  all: (effects, { concurrency = 1 } = {}) => make(async () => {
    const limit = concurrency === 'unbounded' ? Infinity : concurrency
    const results = new Array(effects.length)
    let next = 0
    const worker = async () => {
      while (next < effects.length) {
        const i = next++
        results[i] = await effects[i].run()
      }
    }
    await Promise.all(Array.from({ length: Math.min(limit, effects.length) }, worker))
    return results
  }),
  catch: (effect, f) => make(async () => {
    try {
      return await effect.run()
    } catch (x) {
      if (x instanceof Fail) return f(x.error).run()
      throw x
    }
  }),
  catchDefect: (effect, f) => make(async () => {
    try {
      return await effect.run()
    } catch (x) {
      if (x instanceof Fail) throw x
      return f(x).run()
    }
  }),
  tryPromise: ({ try: attempt, catch: onError }) => make(async () => {
    try {
      return await attempt(new AbortController().signal)
    } catch (e) {
      throw new Fail(onError(e))
    }
  }),
  isEffect: (v) => v instanceof FakeEffect,
}

// Resolves with the value, or rejects with the failure or defect.
export async function runEffect(effect) {
  try {
    return await effect.run()
  } catch (x) {
    throw x instanceof Fail ? x.error : x
  }
}

// Wraps a promise-returning stub as an effect whose rejection is a failure.
export const fromPromise = (f) => make(async () => {
  try {
    return await f()
  } catch (e) {
    throw new Fail(e)
  }
})

// A fake of the Effect Schema constructors runtime.mjs uses. decode() checks
// a value against the descriptor these build.
const describe = (kind, extra = {}) => ({
  kind,
  ...extra,
  check: (filter) => describe(kind, { ...extra, filters: [...(extra.filters || []), filter.filter] }),
})
export const Schema = {
  String: describe('string'),
  Number: describe('number'),
  Boolean: describe('boolean'),
  Null: describe('null'),
  Unknown: describe('unknown'),
  Struct: (fields) => describe('struct', { fields }),
  optional: (schema) => ({ optional: true, schema }),
  Array: (item) => describe('array', { item }),
  Literals: (values) => describe('literals', { values }),
  Record: (key, value) => describe('record', { key, value }),
  makeFilter: (filter) => ({ filter }),
}

export function decode(schema, value, path = '$') {
  const fail = (why) => { throw new SchemaError(`${path}: ${why}`) }
  const isObject = value !== null && typeof value === 'object' && !Array.isArray(value)
  switch (schema.kind) {
    case 'string': if (typeof value !== 'string') fail('expected string'); break
    case 'number': if (typeof value !== 'number') fail('expected number'); break
    case 'boolean': if (typeof value !== 'boolean') fail('expected boolean'); break
    case 'null': if (value !== null) fail('expected null'); break
    case 'unknown': break
    case 'literals': if (!schema.values.includes(value)) fail(`expected one of ${schema.values.join(', ')}`); break
    case 'array':
      if (!Array.isArray(value)) fail('expected array')
      value.forEach((item, i) => decode(schema.item, item, `${path}[${i}]`))
      break
    case 'record':
      if (!isObject) fail('expected object')
      for (const [k, v] of Object.entries(value)) decode(schema.value, v, `${path}.${k}`)
      break
    case 'struct':
      if (!isObject) fail('expected object')
      for (const [k, field] of Object.entries(schema.fields)) {
        if (field.optional) {
          if (Object.hasOwn(value, k)) decode(field.schema, value[k], `${path}.${k}`)
        } else {
          if (!Object.hasOwn(value, k)) fail(`${k} is required`)
          decode(field, value[k], `${path}.${k}`)
        }
      }
      break
    default: fail(`unknown schema kind ${schema.kind}`)
  }
  for (const filter of schema.filters || []) if (!filter(value)) fail('failed a filter')
}

// A fake T3 object that records every call. respond({ name, opts }) answers
// agent steps; invoke({ name, handle, payload }) answers child runs.
export function createFakeT3({ respond = () => { throw new Error('agent fixture missing') }, invoke, step } = {}) {
  const calls = { workflows: [], agents: [], invokes: [], titles: [], steps: [], pools: [] }
  const outcome = async (run) => {
    try {
      return { outcome: 'done', value: await run() }
    } catch (x) {
      return { outcome: 'failed', reason: x instanceof Fail ? x.error : x }
    }
  }
  const T3 = {
    workflow: (name, opts, body) => {
      calls.workflows.push({ name, opts, body })
      return { name }
    },
    agent: {
      try: (name, opts) => make(async () => {
        calls.agents.push({ name, opts })
        try {
          const value = await respond({ name, opts })
          if (opts.returns) decode(opts.returns, value)
          return { outcome: 'done', value, thread: { id: name } }
        } catch (e) {
          return { outcome: 'failed', reason: e instanceof Error ? e.message : String(e) }
        }
      }),
    },
    within: (pool, options, effect) => {
      calls.pools.push({ pool, options })
      return effect
    },
    invoke: (name, handle, payload) => make(async () => {
      calls.invokes.push({ name, handle, payload })
      if (!invoke) throw new Error('invoke fixture missing')
      return invoke({ name, handle, payload })
    }),
    title: (text) => make(async () => { calls.titles.push(text) }),
    step: {
      try: (name, opts, effect) => make(async () => {
        calls.steps.push({ name, opts })
        return outcome(() => (step ? step({ name, opts, effect }) : effect.run()))
      }),
    },
  }
  return { T3, calls }
}

// The same shape as harness.mjs createRuntime: promise-returning globals and
// a trace of agents, phases, and logs.
export function createRuntime({ respond = () => { throw new Error('agent fixture missing') } } = {}) {
  const trace = { agents: [], phases: [], logs: [] }
  const globals = {
    agent: async (prompt, opts = {}) => {
      const call = { prompt, opts, index: trace.agents.length }
      trace.agents.push(call)
      const response = await respond(call)
      if (opts.schema && response !== null) validate(response, opts.schema)
      return response
    },
    workflow: () => { throw new Error('workflow() is not supported in the offline harness') },
    phase: (name) => trace.phases.push(name),
    log: (message) => trace.logs.push(String(message)),
    args: undefined,
  }
  return { globals, trace }
}

// Throws on clock and random reads while a body runs: a body must replay
// the same way on every T3 restart.
async function sandboxed(run) {
  const { now } = Date
  const { random } = Math
  Date.now = () => { throw new Error('Date.now() is not available in workflow bodies') }
  Math.random = () => { throw new Error('Math.random() is not available in workflow bodies') }
  try {
    return await run()
  } finally {
    Date.now = now
    Math.random = random
  }
}

// The runtime context for promise-returning stubs (see createRuntime).
// ask(name, opts) answers a question with { choice, reason? } or null.
function contextFor(mod, overrides) {
  const missingAgent = () => { throw new Error('agent fixture missing') }
  const missingWorkflow = () => { throw new Error('workflow() is not supported in the offline harness') }
  const missingAsk = () => { throw new Error('ask fixture missing') }
  const missingExec = () => { throw new Error('exec fixture missing') }
  const exec = overrides.exec ?? missingExec
  const agent = overrides.agent ?? missingAgent
  const workflow = overrides.workflow ?? missingWorkflow
  const ask = overrides.ask ?? missingAsk
  return {
    name: mod.meta.name,
    args: overrides.args,
    root: overrides.root ?? '/repo',
    project: overrides.project,
    base: overrides.base ?? 'origin/main',
    handles: {},
    transport: (name, prompt, opts) => fromPromise(() => agent(prompt, opts, name)),
    invoke: (name, args) => fromPromise(() => workflow(name, args)),
    exec: (name, file, args, opts) => fromPromise(() => exec(file, args, opts, name)),
    ask: (name, opts) => fromPromise(() => ask(name, opts)),
    phase: overrides.phase,
    log: overrides.log,
  }
}

// Runs one pass of a body: what one Claude workflow run did.
export function runBody(mod, overrides = {}) {
  const rt = makeRuntime({ Effect, Schema }, contextFor(mod, overrides))
  return sandboxed(() => runEffect(Effect.gen(() => mod.body(rt))))
}

// Runs a whole T3 run: the body, then `next` passes while it returns args.
// Resolves with { result, logs }.
export function runAllPasses(mod, overrides = {}) {
  return sandboxed(() => runEffect(runPasses({ Effect, Schema }, mod, contextFor(mod, overrides))))
}

const modules = new Map()

// Loads a workflow module by path. run(overrides) runs its body.
export async function loadWorkflow(path) {
  if (!modules.has(path)) modules.set(path, import(pathToFileURL(path).href))
  const mod = await modules.get(path)
  return {
    meta: mod.meta,
    module: mod,
    run: (overrides = {}) => runBody(mod, overrides),
    runAll: (overrides = {}) => runAllPasses(mod, overrides),
  }
}
