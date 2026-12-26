// Runs the dotfiles workflows on T3 Code.
//
// Each workflow body is a generator written against a small API: agent,
// parallel, pipeline, workflow, exec, phase, log, args, attempt, orElse,
// and gen. This module maps that API onto T3 primitives (agent.try, invoke,
// step.try, within, title). A body holds no I/O and no clock or random reads,
// so the T3 engine can replay it from the top after a restart.
//
// A module exports `meta` ({ name, description, ... }), `version` (an
// integer to raise when a body change must not replay an unfinished run),
// and `body(rt)`, a generator. It may export `next(rt, result)` to continue
// in the same run after a question to the user, and `asks` (question kinds).
//
// Rules for a body:
// - `yield*` every effect: agent(...), parallel(...), pipeline(...),
//   workflow(...), attempt(...), orElse(...), and helper generators.
// - A failed effect never throws into the generator. Use attempt(effect) to
//   branch on failure, or orElse(effect, handler) for a fallback value.
// - Every agent call needs a unique `label`. The label is the T3 step name.
//   A repeated label gets a `~N` suffix, but only when the earlier call with
//   that label has finished. Two concurrent calls with one label are a bug.

import { execFile } from 'node:child_process'
import { homedir } from 'node:os'
import { join } from 'node:path'

// Keep these on the newest Claude models in chezmoi/.chezmoidata/t3.yaml.
export const MODELS = {
  opus: 'claude-opus-5-6',
  sonnet: 'claude-sonnet-5-6',
  haiku: 'claude-haiku-5-5',
}
// A Claude workflow agent with no model and no role inherited the session
// model, which is opus in this setup. T3 would use the project default (a
// Codex model).
export const DEFAULT_MODEL = 'opus'
// The model and effort of each role. A Claude subagent read them from its role
// file; a T3 thread does not, so a call that names only the role gets them
// here. A test keeps them equal to agents/registry.yaml. Plan pins neither.
export const ROLE_DEFAULTS = {
  explorer: { model: 'sonnet', effort: 'medium' },
  researcher: { model: 'sonnet', effort: 'medium' },
  coder: { model: 'sonnet', effort: 'medium' },
  runner: { model: 'sonnet', effort: 'medium' },
  formatter: { model: 'sonnet', effort: 'medium' },
  reviewer: { model: 'opus', effort: 'high' },
  judge: { model: 'opus', effort: 'high' },
  Plan: {},
}
export const CLAUDE_INSTANCE = 'claudeAgent'
export const EFFORTS = ['low', 'medium', 'high', 'xhigh', 'max']
// One pool for every run on the server: each T3 agent is a full Claude process.
export const AGENT_POOL = 'dotfiles-agents'
export const AGENT_LIMIT = 8
export const AGENT_TIMEOUT = '2 hours'
// One run starts at most this many agents. The payload can lower or raise it
// with maxAgents. A child run has its own count.
export const RUN_AGENT_LIMIT = 1000
// Roles that had no write tools as Claude subagents. A T3 thread has every
// tool, and T3 has no read-only mode that runs unattended, so the brief states
// the limit.
export const READ_ONLY_ROLES = ['explorer', 'reviewer', 'judge', 'researcher', 'formatter', 'Plan']
const MAX_NAME = 120
// A worktree that a T3 agent step runs in: <T3 home>/worktrees/<project>/<name>.
export const WORKTREE_PATH_SRC = String.raw`\/[A-Za-z0-9._/@+-]+\/worktrees\/[A-Za-z0-9._@+-]+\/[A-Za-z0-9._@+-]+`
export const WORKTREE_RE = new RegExp(`^${WORKTREE_PATH_SRC}$`)

const isGenerator = (v) => v != null && typeof v.next === 'function' && typeof v.throw === 'function'
// Effect values are iterable so that `yield*` works; plain results are not.
const isEffectLike = (v) => v != null && typeof v === 'object' && !Array.isArray(v) && typeof v[Symbol.iterator] === 'function'

// FNV-1a, so a child workflow step name is stable for the same arguments.
export function hash(text) {
  let h = 0x811c9dc5
  for (let i = 0; i < text.length; i++) {
    h ^= text.charCodeAt(i)
    h = Math.imul(h, 0x01000193) >>> 0
  }
  return h.toString(16).padStart(8, '0')
}

export function errorText(e) {
  if (e instanceof Error) return e.message
  if (typeof e === 'string') return e
  try {
    return JSON.stringify(e)
  } catch {
    return String(e)
  }
}

// Decodes args that a caller sent as JSON text. Any other text stays as it is.
// Text that starts like JSON but does not parse comes back with an error, so a
// module that takes free text can use it and a strict module can refuse it.
export function decodeArgs(input) {
  if (typeof input !== 'string' || !/^\s*[{[]/.test(input)) return { value: input }
  try {
    return { value: JSON.parse(input) }
  } catch (e) {
    return { value: input, error: `args looks like JSON but does not parse (${e.message})` }
  }
}

// Converts the JSON Schema subset the workflows use into an Effect Schema.
// T3 checks agent results against it. Patterns, integer, and item counts
// become filters; the brief also carries the JSON Schema text.
export function toSchema(S, js) {
  if (!js || typeof js !== 'object') return S.Unknown
  const filter = (schema, ok) => schema.check(S.makeFilter(ok))
  if (js.enum) return S.Literals(js.enum)
  switch (js.type) {
    case 'string': {
      if (!js.pattern) return S.String
      const re = new RegExp(js.pattern)
      return filter(S.String, (v) => re.test(v))
    }
    case 'integer':
      return filter(S.Number, Number.isInteger)
    case 'number':
      return S.Number
    case 'boolean':
      return S.Boolean
    case 'null':
      return S.Null
    case 'array': {
      let schema = S.Array(toSchema(S, js.items))
      const { minItems: min, maxItems: max } = js
      if (min != null || max != null) {
        schema = filter(schema, (v) => (min == null || v.length >= min) && (max == null || v.length <= max))
      }
      return schema
    }
    case 'object': {
      if (!js.properties) return S.Record(S.String, S.Unknown)
      const required = new Set(js.required || [])
      const fields = {}
      for (const [key, child] of Object.entries(js.properties)) {
        const schema = toSchema(S, child)
        fields[key] = required.has(key) ? schema : S.optional(schema)
      }
      return S.Struct(fields)
    }
    default:
      return S.Unknown
  }
}

// The brief a T3 thread sees: the workflow and role framing, the task, and
// the result contract. checkout names a linked worktree when the thread
// starts in the main checkout instead.
export function briefFor(workflowName, prompt, opts = {}, checkout = null) {
  const parts = [`You are one agent step of the T3 workflow "${workflowName}". Do only the task below, then stop.`]
  const role = opts.agentType
  if (role) {
    parts.push(`Role: ${role}. First read ~/.claude/agents/${role}.md and follow it as your role contract. Its tool list and model lines do not apply here.`)
  }
  if (READ_ONLY_ROLES.includes(role)) {
    parts.push('This role is read-only for source. Do not create, edit, move, or delete source files. Write only the artifact files that the task names. Do not commit, push, merge, or change GitHub state.')
  }
  if (role === 'runner') {
    parts.push('This role runs commands. Run only the commands that the task names. Do not edit files and do not start other agents.')
  }
  if (checkout) {
    parts.push(`This run works on the checkout ${checkout}. Your thread starts in the main checkout of the same repository. Read files by absolute path under ${checkout}, and run git as git -C ${checkout}.`)
  }
  parts.push('Run in the foreground. Do not start background work that outlives this turn.')
  parts.push(String(prompt))
  if (opts.schema) {
    parts.push(`Submit the result with the t3_submit_output tool. It must match this JSON Schema:\n${JSON.stringify(opts.schema)}`)
  }
  return parts.join('\n\n')
}

export function modelFor(opts = {}) {
  const role = opts.agentType == null ? {} : ROLE_DEFAULTS[opts.agentType]
  if (!role) throw new Error(`unknown role "${opts.agentType}"; add it to ROLE_DEFAULTS`)
  const model = MODELS[opts.model ?? role.model ?? DEFAULT_MODEL]
  if (!model) throw new Error(`unknown model "${opts.model}"; use one of ${Object.keys(MODELS).join(', ')}`)
  const effort = opts.effort ?? role.effort
  const selection = { instanceId: CLAUDE_INSTANCE, model }
  if (effort != null) {
    if (!EFFORTS.includes(effort)) throw new Error(`unknown effort "${effort}"`)
    selection.options = [{ id: 'effort', value: effort }]
  }
  return selection
}

// Maps one agent call to T3 agent options. T3 starts a thread only in a
// registered project, so the thread runs in ctx.project (the main checkout)
// or in a new worktree of it.
export function agentOptions(S, ctx, prompt, opts = {}) {
  const project = ctx.project ?? ctx.root
  const linked = opts.isolation !== 'worktree' && ctx.root !== project ? ctx.root : null
  const options = {
    project,
    brief: briefFor(ctx.name, prompt, opts, linked),
    model: modelFor(opts),
    title: `${ctx.name}: ${opts.label}`.slice(0, 200),
    timeout: opts.timeout ?? AGENT_TIMEOUT,
  }
  if (opts.schema) options.returns = toSchema(S, opts.schema)
  if (opts.isolation === 'worktree') {
    options.workspace = { type: 'worktree', baseRef: ctx.base, startFromOrigin: true }
  } else if (opts.isolation != null) {
    throw new Error(`unknown isolation "${opts.isolation}"`)
  }
  return options
}

// The default transport: one T3 agent step inside the shared agent pool.
export function t3Transport({ T3, Effect, Schema }, ctx) {
  return (name, prompt, opts) => Effect.gen(function* () {
    const outcome = yield* T3.within(AGENT_POOL, { limit: AGENT_LIMIT },
      T3.agent.try(name, agentOptions(Schema, ctx, prompt, opts)))
    if (outcome.outcome !== 'done') return yield* Effect.fail(new Error(`agent ${opts.label} failed: ${outcome.reason}`))
    return outcome.value
  })
}

// The default child-workflow call: T3 invoke with the parent's project.
export function t3Invoke({ T3, Effect }, ctx) {
  return (name, args, step) => Effect.gen(function* () {
    const handle = ctx.handles?.[name]
    if (!handle) return yield* Effect.fail(new Error(`unknown workflow: ${name}`))
    const payload = { project: ctx.root, base: ctx.base, child: true }
    if (args !== undefined) payload.args = args
    if (ctx.maxAgents !== undefined) payload.maxAgents = ctx.maxAgents
    const ended = yield* T3.invoke(step, handle, payload)
    if (ended.outcome !== 'completed') return yield* Effect.fail(new Error(`${name} ${ended.outcome}: ${ended.reason}`))
    return ended.value
  })
}

const EXEC_TIMEOUT_MS = 10 * 60_000
const EXEC_MAX_BUFFER = 8 * 1024 * 1024

// Runs one command and resolves with its stdout. A leading ~/ in file means
// the home directory. An exit code in opts.okCodes also resolves, for a
// command that reports a state through its exit code; with no stdout it
// fails, so a crash keeps its stderr. Only module code names the command,
// never a payload.
export function runCommand(file, args = [], opts = {}) {
  const bin = file.startsWith('~/') ? join(homedir(), file.slice(2)) : file
  const okCodes = opts.okCodes ?? []
  const timeout = opts.timeout ?? EXEC_TIMEOUT_MS
  return new Promise((resolve, reject) => {
    execFile(bin, args, { cwd: opts.cwd, timeout, maxBuffer: EXEC_MAX_BUFFER }, (error, stdout, stderr) => {
      if (!error || (okCodes.includes(error.code) && String(stdout).trim())) return resolve(stdout)
      // Name the cause first: partial output of a command that timed out is not its error.
      const cause = typeof error.code === 'number' ? `exit ${error.code}`
        : error.code == null && error.killed ? `timed out after ${timeout} ms`
          : error.code == null && error.signal ? `killed by ${error.signal}`
            : error.message
      // Some commands print their error on stdout, so use its tail when stderr is empty.
      const output = (String(stderr).trim() || String(stdout).trim()).slice(-500)
      reject(new Error(`${file} ${args.join(' ')} failed: ${cause}${output ? `: ${output}` : ''}`))
    })
  })
}

// The default command call: one T3 code step. A code step costs no agent.
export function t3Exec({ T3, Effect, Schema }, ctx) {
  return (name, file, args, opts) => Effect.gen(function* () {
    const out = yield* T3.step.try(name, { returns: Schema.String },
      Effect.tryPromise({ try: () => runCommand(file, args, { cwd: ctx.root, ...opts }), catch: (e) => new Error(errorText(e)) }))
    if (out.outcome !== 'done') return yield* Effect.fail(new Error(`${name} failed: ${errorText(out.reason)}`))
    return out.value
  })
}

// The state one run shares across its passes: step names in use, the number
// of agents started, the results of finished agents, and the log.
export function newState() {
  return { pass: 1, agents: 0, used: new Map(), active: new Set(), memo: new Map(), logs: [], phases: [] }
}

// Builds the API a body uses. ctx: { name, args, root, project, base, handles,
// maxAgents?, transport?, invoke?, ask?, phase?, log? }. Tests pass their own
// transport, invoke, and ask; production uses the T3 ones.
//
// A later pass of the same run (see runWorkflow) reuses the result of an
// agent call that an earlier pass made with the same prompt and options. The
// user can take days to answer between passes, so a call that reads live state
// passes `fresh: true` and always runs again.
export function makeRuntime(apis, ctx, state = newState()) {
  const { Effect } = apis
  const transport = ctx.transport ?? t3Transport(apis, ctx)
  const invoke = ctx.invoke ?? t3Invoke(apis, ctx)
  const execute = ctx.exec ?? t3Exec(apis, ctx)
  const { used, active, memo } = state
  const maxAgents = ctx.maxAgents ?? RUN_AGENT_LIMIT
  const log = (message) => { state.logs.push(String(message)); ctx.log?.(message) }

  const toEffect = (v) => {
    if (isGenerator(v)) return Effect.gen(function* () { return yield* v })
    if (isEffectLike(v)) return v
    return Effect.succeed(v)
  }
  const gen = (f) => Effect.gen(f)
  const recover = (effect, onError) => Effect.catchDefect(
    Effect.catch(toEffect(effect), (e) => toEffect(onError(e))),
    (e) => toEffect(onError(e)))
  const attempt = (effect) => recover(Effect.map(toEffect(effect), (value) => ({ value })), (error) => ({ error }))
  const orNull = (effect) => recover(effect, (e) => {
    log(`a parallel item failed: ${errorText(e)}`)
    return null
  })

  // Names one step: the label, or label~N for a later sequential repeat.
  const claim = (label) => {
    if (active.has(label)) throw new Error(`step "${label}" is already running; give concurrent calls unique labels`)
    const count = (used.get(label) ?? 0) + 1
    used.set(label, count)
    let name = count === 1 ? label : `${label}~${count}`
    if (name.length > MAX_NAME) name = `${name.slice(0, MAX_NAME - 9)}#${hash(name)}`
    active.add(label)
    return name
  }
  const named = (label, run) => Effect.gen(function* () {
    const name = claim(label)
    const out = yield* attempt(run(name))
    active.delete(label)
    if (out.error !== undefined) return yield* Effect.fail(out.error instanceof Error ? out.error : new Error(errorText(out.error)))
    return out.value
  })

  const agent = (prompt, opts = {}) => Effect.gen(function* () {
    if (typeof opts.label !== 'string' || !opts.label) throw new Error('agent() needs a label: it names the T3 step')
    const key = JSON.stringify([String(prompt), opts])
    const cached = opts.fresh ? undefined : memo.get(key)
    if (cached && cached.pass < state.pass) return cached.value
    if (state.agents >= maxAgents) return yield* Effect.fail(new Error(`agent ${opts.label} not started: this run reached its limit of ${maxAgents} agents`))
    state.agents += 1
    const value = yield* named(opts.label, (name) => transport(name, prompt, opts))
    if (!memo.has(key)) memo.set(key, { pass: state.pass, value })
    return value
  })
  // Runs a command as a code step and returns its stdout. The label names the step.
  const exec = (label, file, args = [], opts = {}) => {
    if (typeof label !== 'string' || !label) throw new Error('exec() needs a label: it names the T3 step')
    return named(label, (name) => execute(name, file, args, opts))
  }
  const workflow = (name, args) => named(`workflow:${name}:${hash(JSON.stringify(args ?? null))}`,
    (step) => invoke(name, args, step))
  const parallel = (thunks) => Effect.all(
    thunks.map((thunk) => orNull(Effect.gen(function* () { return yield* toEffect(thunk()) }))),
    { concurrency: 'unbounded' })
  const pipeline = (items, ...stages) => Effect.all(items.map((original) => orNull(Effect.gen(function* () {
    let value = original
    for (const stage of stages) {
      if (value == null) return null
      value = yield* toEffect(stage(value, original))
    }
    return value
  }))), { concurrency: 'unbounded' })
  // Puts one multiple-choice question to the user. Returns { choice, reason? },
  // or null when the question times out or is withdrawn.
  const ask = (name, opts) => {
    if (ctx.ask) return toEffect(ctx.ask(name, opts))
    const { T3, Option } = apis
    return Effect.map(T3.ask(name, opts), (answer) => Option.isNone(answer) ? null : answer.value)
  }

  return {
    args: ctx.args,
    root: ctx.root,
    // The main checkout: the registered T3 project that holds root.
    project: ctx.project ?? ctx.root,
    base: ctx.base,
    pass: state.pass,
    maxAgents,
    agent,
    exec,
    workflow,
    parallel,
    pipeline,
    ask,
    gen,
    attempt,
    orElse: recover,
    phase: (title) => { state.phases.push(title); ctx.phase?.(title) },
    log,
    logs: state.logs,
    phases: state.phases,
  }
}

const git = (args, cwd) => new Promise((resolve, reject) => {
  execFile('git', args, { cwd, timeout: 15_000 }, (error, stdout) => error ? reject(error) : resolve(stdout.trim()))
})

// Checks the payload checkout, finds its registered T3 project, and finds
// the base ref for worktree agents. T3 registers the main checkout, so a
// linked worktree's project is the folder that holds the shared .git.
export async function resolveProject(checkout, base) {
  if (typeof checkout !== 'string' || !checkout.startsWith('/')) throw new Error('project must be an absolute path to a git checkout')
  const root = await git(['rev-parse', '--show-toplevel'], checkout)
  const common = await git(['rev-parse', '--path-format=absolute', '--git-common-dir'], root)
  const project = common.endsWith('/.git') ? common.slice(0, -'/.git'.length) : root
  if (base) {
    await git(['rev-parse', '--verify', '--quiet', `${base}^{commit}`], root)
    return { root, project, base }
  }
  const head = await git(['symbolic-ref', '--short', 'refs/remotes/origin/HEAD'], root).catch(() => '')
  if (!head) throw new Error('cannot find origin/HEAD; pass "base" in the payload, for example "origin/main"')
  return { root, project, base: head }
}

const isPlainObject = (v) => v !== null && typeof v === 'object' && !Array.isArray(v)
// A run with more passes than this returns its last result.
export const MAX_PASSES = 8

// Runs a module's body for one resolved project. A module with a `next`
// generator can continue in the same run: next(rt, result) asks the user and
// returns the args of the next pass, or undefined to finish.
export function runPasses(apis, mod, ctx) {
  const { Effect } = apis
  return Effect.gen(function* () {
    const state = newState()
    let args = ctx.args
    for (;;) {
      const rt = makeRuntime(apis, { ...ctx, args }, state)
      const result = yield* mod.body(rt)
      if (typeof mod.next !== 'function') return { result, logs: state.logs }
      if (state.pass >= MAX_PASSES) {
        rt.log(`pass limit of ${MAX_PASSES} reached: the run ends with this result and asks nothing more`)
        return { result, logs: state.logs }
      }
      const next = yield* mod.next(rt, result)
      if (next === undefined) return { result, logs: state.logs }
      args = next
      state.pass += 1
    }
  })
}

// The body of every registered workflow: resolve the project, run the
// module, and return its result. A top-level run adds the body log as
// `_log`; an invoked child returns its result unchanged.
export function runWorkflow(apis, mod, input, handles) {
  const { T3, Effect, Schema } = apis
  return Effect.gen(function* () {
    const summary = typeof input.args === 'string' ? input.args : JSON.stringify(input.args ?? '')
    yield* T3.title(`${mod.meta.name}: ${summary}`.slice(0, 200))
    const { maxAgents } = input
    if (maxAgents !== undefined && !(Number.isInteger(maxAgents) && maxAgents > 0)) {
      return { status: 'blocked', error: `${mod.meta.name}: maxAgents must be a positive integer` }
    }
    const resolved = yield* T3.step.try('project', { returns: Schema.Struct({ root: Schema.String, project: Schema.String, base: Schema.String }) },
      Effect.tryPromise({ try: () => resolveProject(input.project, input.base), catch: (e) => new Error(errorText(e)) }))
    if (resolved.outcome !== 'done') {
      return { status: 'blocked', error: `${mod.meta.name}: ${errorText(resolved.reason)}` }
    }
    const { result, logs } = yield* runPasses(apis, mod, { name: mod.meta.name, args: input.args, ...resolved.value, handles, maxAgents })
    return !input.child && logs.length && isPlainObject(result) ? { ...result, _log: logs } : result
  })
}

// Registers each workflow module with T3. Every workflow takes the same
// payload: { project, args?, base?, maxAgents?, child? }.
export function registerAll(apis, modules) {
  const { T3, Effect, Schema } = apis
  const payload = Schema.Struct({
    project: Schema.String,
    args: Schema.optional(Schema.Unknown),
    base: Schema.optional(Schema.String),
    maxAgents: Schema.optional(Schema.Number),
    child: Schema.optional(Schema.Boolean),
  })
  const handles = {}
  for (const mod of modules) {
    const options = { version: mod.version, payload }
    if (mod.asks) options.asks = mod.asks
    handles[mod.meta.name] = T3.workflow(mod.meta.name, options,
      Effect.fn(function* (input) { return yield* runWorkflow(apis, mod, input, handles) }))
  }
  return handles
}
