// Registers the dotfiles workflows with T3 Code. ~/.t3/workflows/dotfiles.ts
// calls register() with the T3 globals.
//
// Start one with:
//   t3 workflow start <name> --input '{"project":"<checkout>","args":<args>}' --key <unique-key>
// A child workflow (brie-ground, age-fanout) is registered before its callers
// only for readability: the runtime looks up handles when a run calls one.

import * as ageFanout from './age-fanout.mjs'
import * as brieGround from './brie-ground.mjs'
import * as deepResearch from './deep-research.mjs'
import * as harnessClimb from './harness-climb.mjs'
import * as hillClimbThreads from './hill-climb-threads.mjs'
import * as moveMyCheese from './move-my-cheese.mjs'
import * as sessionReport from './session-report.mjs'
import * as triageSweep from './triage-sweep.mjs'
import { registerAll } from './runtime.mjs'

export const MODULES = [ageFanout, brieGround, deepResearch, harnessClimb, hillClimbThreads, moveMyCheese, sessionReport, triageSweep]

export function register(apis) {
  return registerAll(apis, MODULES)
}
