---
name: technical-html-artifact
model: inherit
description: >-
  Builds self-contained HTML explainers and diagrams for technical decisions.
  Use when asked to “walk me through this code in HTML”, “make an interactive diagram of this request”,
  “turn the diff into a review page”, “build an HTML what-if comparison”, “test this claim on a page”,
  or “make a page to send my choices back”. For maps of which services talk, with or without proposals,
  prefer interactive-system-diagram. Not for slide decks, live dashboards, standalone charts or text-only answers.
license: MIT
---

# Technical HTML artifact

Build one page around one question the reader can answer. Start with the answer or, for a prediction, the question.
For example: “Can I include this manifest without including the build output?” is more useful than “Git ignore rules”.
State on the page what the evidence cannot establish, next to the answer it qualifies.

## Choose the reader's task

Use the supplied inputs and output location. Otherwise save a descriptive HTML file in a fresh output directory
outside the tree being measured. Return its path. Ask only if a missing choice changes the answer or access.

Read the whole [pattern index](references/patterns.md). The task headings are starting points, not boundaries.
Choose one main pattern. Add another only if it resolves a specific ambiguity.
Use the pattern's action and evidence, not its example data or a fixed visual style.

| Reader needs to… | Start with | What the page must reveal |
| --- | --- | --- |
| Trace a system | B01 route, B02 split | Where this input went and which branch it skipped |
| Explain a mechanism | B07 prediction, B14 linked views | Which premise changes the result and why |
| Make a decision | B05 assumption, B08 reversal | The trade-off and the condition that changes the choice |
| Diagnose a problem | B03 replay, B09 cause | The first relevant event, not just the final error |
| Review a change | B28 baseline, B09 cause, B12 constants | The actual changed lines, their effect and what must not change |
| Check a claim | B26 evidence, B28 baseline | What was actually checked and what remains unknown |
| Return a choice | B18 cases, B10 handoff | The exact proposed change, including dependencies |

## Four evidence checks

Plan the checks before drawing. Get the expected answers independently of the page.
Do the source checks before writing the conclusion and the interaction check on the saved file.

1. **Pin both ends.** Record the input, entrypoint, units, relevant versions and baseline for each state.
   For code, record the revisions, local edits and relevant environment (such as locale) before generating the page.
   For supplied data, identify the snapshot and filters. Separate observations, estimates and hypothetical edits.
2. **Source every material claim.** Tie each arrow, attribution and number to a command result, trace, record or
   calculation. Mark assumptions on the page. A filename does not prove execution. A match does not prove a test ran.
   For a surprising link, change just the suspected cause in a scratch copy and check the effect when safe.
   If the evidence cannot separate two explanations, show both or mark the link unverified.
3. **Break the interaction.** Offline, use the visible label and the keyboard. Check the resulting verdict, highlighted path,
   marks and values against the source, not just the selected control. In memory or on a disposable copy, misdirect a label
   or shorten a bar without changing its number. The **same assertion** must pass on the original, fail for that defect,
   then pass on the untouched file. A timeout or broken test setup does not count.
   For a static page, compare a displayed mapping to the input. For example, swap a recorded edge's destination
   on a copy and check that the comparison rejects it. Never damage the deliverable.
4. **Check what stays fixed.** Name the intended change. Compare membership, multiplicity and effective values by stable ID,
   including defaults, in addition to totals. Two errors can cancel. If another input drifts, freeze it in a separate run
   or label the combined change. For one trace, match the input ID to each recorded hop and the final result.
   Exclude events from other requests and account for retries.

## Build and deliver

- Default to one offline HTML file with inline styles, system fonts and native controls. Use inline SVG for geometry;
  give the diagram a text equivalent. Keep positions and scales stable across states. Label endpoints, units and skipped steps.
  Put the explanation beside the change. Link to precise source locations or show the reproduction command and its limits.
- For two alternatives, adapt [the worked comparison](assets/compare.html). It uses B02 to show where Git stops
  and B12 to keep a sibling file in view. Replace the rules, result, labels and evidence together.
  For a diff, use real lines instead of a schematic replacement.
- For an editor, change a choice, copy the exact payload, parse it and compare IDs, values and dependencies to the selection.
  Try an invalid combination and a reset. A proposal is not an applied change.
- Escape supplied content as data. Check that markup displays literally and private values are absent from the saved source
  and exports. Avoid remote dependencies and hidden requests. Add script only for behavior that needs it.
  Keep the core answer readable without script, motion, hover or color.
- Check narrow and wide layouts, keyboard focus, offline loading and print. Label each printed state.
  For one script-free radio group with explicit labels and focus outlines on the labels, run
  [check-switch.cjs](scripts/check-switch.cjs) from a project with Playwright and Chromium.
  Alternatively set `PLAYWRIGHT_PATH` to the installed Playwright package directory. For a separate Chromium
  executable, set `CHROMIUM_PATH`. Pass each exact label and a unique result in right-arrow order, default first.
  The checker expects all results in print.
  With `SKILL` set to this skill's directory, try:

  ```sh
  node "$SKILL/scripts/check-switch.cjs" "$SKILL/assets/compare.html" \
    "Ignore directory" "Manifest ignored" "Ignore contents" "Manifest listed"
  ```

  This tests the switch and visible result text, not source accuracy, printed captions, contrast or chart geometry.
  Check those separately. For other controls, test the same defect and recovery in the available browser.
  Do not install tools or contact live systems without permission.
- Return the page, the answer and one action to try. Give a short evidence report: inputs, verified connection,
  defect caught and unchanged values. Name any failed, unrun or inapplicable check and why. Keep authoring notes off the page.

## Discipline

Do not call the artifact verified if any applicable check lacks evidence.
A screenshot, a passing suite that never opened the page, a checked radio or an unchanged sum is not enough.
Run the missing check or narrow the claim and tell the reader what remains unknown.
