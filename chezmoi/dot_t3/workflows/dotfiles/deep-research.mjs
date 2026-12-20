export const meta = {
  name: 'deep-research',
  description: 'Deep, multi-source, fact-checked research — runs the combined brie-ground engine (dynamic wiki + Tavily fan-out, prior-research reuse, adversarial verify, cited synthesis).',
  whenToUse: 'When the user wants a deep, multi-source, fact-checked research report on any topic. BEFORE starting it, check if the question is specific enough to research directly — if underspecified (e.g., "what car to buy" without budget/use-case/region), ask 2-3 clarifying questions to narrow scope. Then pass the refined question as args, weaving the answers in.',
  phases: [{ title: 'Delegate', detail: 'run the brie-ground engine on the question' }],
}

// Raise when a change to the body must not replay an unfinished run.
export const version = 1

// One implementation: the multi-angle fan-out, fetch, adversarial verify,
// and synthesis live in brie-ground as a per-sub-question "deep"
// escalation, hard-coded to Tavily. brie-ground starts fewer agents for a
// narrow question; its worst case is 35 agents (see its fan-out caps). This
// wrapper adds no agent of its own.
//
// The wrapper owns the deep-research entry contract: it reads the question,
// rejects a missing one with its own usage before any research starts, and
// turns a child failure into an error result that carries the question, so
// the caller can rerun with the same input.

const USAGE = 'Usage: t3 workflow start deep-research --input \'{"project":"<checkout>","args":"<question>"}\' --key <unique-key>. args is the question, or { question }.'

// Accepts a bare question, { question }, or that object sent as a JSON string.
function questionOf(input) {
  let value = input
  if (typeof value === 'string' && /^\s*\{/.test(value)) {
    try {
      value = JSON.parse(value)
    } catch {
      // A question that only starts with a brace stays text.
    }
  }
  if (value && typeof value === 'object' && !Array.isArray(value)) value = value.question
  return typeof value === 'string' ? value.trim() : ''
}

export function* body({ args, attempt, log, phase, workflow }) {
  const question = questionOf(args)
  if (!question) {
    log(`No question provided. ${USAGE}`)
    return { error: `No question provided. ${USAGE}` }
  }

  phase('Delegate')
  const run = yield* attempt(workflow('brie-ground', question))
  if (run.error !== undefined) {
    const reason = `brie-ground failed: ${(run.error && run.error.message) || run.error}`
    log(reason)
    return { error: `${reason}. Check that the dotfiles T3 workflows are deployed (dots sync), then rerun deep-research with the same question.`, question }
  }
  const result = run.value
  if (!result || typeof result !== 'object' || Array.isArray(result)) {
    log('brie-ground returned no result object.')
    return { error: 'brie-ground returned no result object. Rerun deep-research with the same question.', question }
  }
  return result
}
