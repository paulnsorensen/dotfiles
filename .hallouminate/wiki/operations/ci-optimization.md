# CI optimization measurements

The measurement helper keeps CI wait separate from local command timing.
A local speedup cannot establish a shorter CI wait.[^cli]

`paulnsorensen/git-gouda` owns the `ci-optimize` and `build-optimize` skills and the helper.
This repository vendors them through `skills/_registry.yaml` and keeps no local copy.[^gouda]

## Import-only boundary

The `ci-optimize` helper, `scripts/ci_optimize.py`, imports captures; it does not run benchmarks or call GitHub.
Existing tools collect evidence under the user's command and credential policy.
This boundary keeps deterministic arithmetic separate from source edits and remote actions.[^cli]

Python's standard library supplies JSON parsing, timestamp arithmetic, and descriptive statistics.
The helper adds no runtime dependency or benchmark service.
It exposes four commands: `ci`, `local`, `from-hyperfine`, and `compare`.[^cli]

## CI wait and attempt identity

Full wait starts at run creation and ends at the latest selected job completion.
This includes pre-start delay without claiming that all delay is runner queue time.
Parallel job durations are diagnostics, not values to add for full wait.
The capture must retain every attempt-specific jobs page and explicit expected and selected job IDs.[^attempts]

Version 1 excludes reruns from primary wait comparison.
The verified capture contract has no independent attempt-creation anchor for a rerun.
Reusing the original creation time would include the gap before the rerun.
Job timings and exclusion reasons remain available for diagnosis.[^cli]

## Comparison limits

Failed, cancelled, timed-out, incomplete, and warmup records remain visible.
Only eligible observations enter successful-sample statistics.
Minimum sample counts are explicit; statistics describe observations, not causation.
Comparisons preserve revision provenance but require matching workload and validation identity.[^tests]

Environment, cache-state, and local-command changes require exact acknowledgement.
An acknowledgement cannot waive a different workflow, event, workload, or validation contract.
It also cannot prove that checks and artifacts remain equivalent.
The optimization workflow must verify those properties separately.[^tests]

## Provenance and the unknown token

Every capture template value must be a real value or the literal `unknown`. The helper's unknown check blocks that token, an empty string, or an absent value. A placeholder reminder sentence would still compare as a real value and mask a context difference.[^cli]

The capture example removes API fields that the normalizer does not need.
This limits stored metadata, but user-supplied context still requires a secret check.[^attempts]

`from-hyperfine` keeps the import-only boundary for Hyperfine users: it reads one export and writes a normalized local dataset, and it never runs the benchmarked command.[^cli]

A comparison report carries a `provenance` block per side: run identity for CI, revision and benchmark source for local. This lets a saved-percent claim trace back to the runs and command that produced it.[^tests]

## Skill approval and deployment

The skill separates a measurement run plan from approval of optimization edits.
A request to optimize does not approve an unspecified cache or workflow change.
Local commands, cache operations, costs, cleanup, installs, and remote actions need explicit run-plan authorization.[^skill]

The pressure test confirms that the skill leaves source unchanged before plan approval.
It also rejects faster CI results when required coverage or its artifact disappears.
This protects the validation contract rather than accepting any smaller number.[^skill]

The local `ci-optimize` and `build-optimize` copies are retired (2026-11-29).
`dots sync` vendors both skills from `paulnsorensen/git-gouda`.[^gouda]
While both copies existed, the assembler copied local files first and vendored files over them.
The deployed skill was a per-file mix: vendored files won, and local-only files survived.[^gouda]

The assembler retains nested directories and executable file attributes.
Thus, `skills/hill-climb/scripts/ratchet.py` becomes `exact_scripts/executable_ratchet.py` in source state.
Byte tests must use encoded source names, not deployed target names.[^assembly]

OMP and profile paths consume local skills through their own assembly paths.[^assembly]
PR #965 adds local-tree installation for configured CLI harnesses, including Codex, Cursor, and Copilot (Cursor removed 2026-12-11).
The installer uses the existing harness filters and excludes chezmoi-managed Claude targets during sync.
Local skills install after external skills, so local definitions retain priority.[^local-deploy]

The external registry cache must not control local installation.
Its digest includes the registry and harness list, but not local skill content.
An unchanged or empty external registry must still permit local skill updates.[^local-deploy]

The build-optimize skill reuses the sibling ci-optimize helper rather than maintaining a second measurement implementation.
A missing helper blocks comparison, not evidence collection.
Baseline evidence permits a concrete proposal; after-change evidence verifies the approved change.
This order prevents a circular prerequisite that requires the result before the edit.[^local-skill]

## Repository gates

This repository no longer tests or lints the helper.
The Bats wrapper, the Python unit suite, and both `lint-python` path entries left with the local skill on 2026-11-29.
Git-gouda PR #17 moves the unit suite to `.github/scripts/ci_optimize_tests/` in `paulnsorensen/git-gouda`.[^gates]

Related: [[just-check-read-only-gate]] records why generic task-runner defaults cannot replace this repository's verification policy.

[^cli]: `scripts/ci_optimize.py` in the git-gouda `ci-optimize` skill; `ci`, `local`, and `compare` commands.
[^attempts]: [GitHub attempt jobs endpoint](https://docs.github.com/en/rest/actions/workflow-jobs#list-jobs-for-a-workflow-run-attempt); [GitHub run attempt endpoint](https://docs.github.com/en/rest/actions/workflow-runs#get-a-workflow-run-attempt).
[^tests]: The helper unit suite in `paulnsorensen/git-gouda` exercises the CLI data and comparison contracts.
[^skill]: The `ci-optimize` skill definition in `paulnsorensen/git-gouda`; approval and validation-equivalence pressure scenarios, 2026-09-08.
[^gouda]: `skills/_registry.yaml`, `paulnsorensen/git-gouda` source; `.sync-lib.sh`, `_cz_copy_encoded` and `_cz_vendor_external_skills`.
[^assembly]: `.sync-lib.sh`, `_cz_encode_name` and `sync_claude_chezmoi_sources`; `tests/chezmoi-wiring.bats`, assembled payload test.
[^local-deploy]: `chezmoi/lib/install-external.sh`; `tests/skills-external.bats`; [PR #965](https://github.com/paulnsorensen/dotfiles/pull/965).
[^local-skill]: The `build-optimize` and `ci-optimize` skill definitions in `paulnsorensen/git-gouda`; baseline pressure evaluation, 2026-09-12.
[^gates]: [git-gouda PR #17](https://github.com/paulnsorensen/git-gouda/pull/17); `justfile`, `lint-python` recipe.

*Source: approved ci-optimize implementation contract and endpoint verification · Updated: 2026-11-29 · Supersedes: none*
