---
name: technical-html-artifact
model: inherit
description: >-
  Builds self-contained HTML explainers and diagrams for technical decisions.
  Use when asked to “walk me through this code in HTML”, “make an interactive diagram of this request”,
  “turn the diff into a review page”, “build an HTML what-if comparison”, or “make a page to send my choices back”.
  For a map of which services talk to each other across proposals, prefer interactive-system-diagram.
license: MIT
---

# Technical HTML artifact

Build one page around one question the reader can answer. Start with the answer or, for a prediction, the question.
For example: “Can I include this manifest without including the build output?” is more useful than “Git ignore rules”.

## Choose the reader's task

Use the supplied input, source and output location. Ask only if a missing choice changes the answer or what you can inspect.
If the reader needs plain text, a slide deck or an application, do not turn it into a page by default.

Read the matching section of [the pattern index](references/patterns.md).
Choose one main pattern. Add another only if it resolves a specific ambiguity.
Use the pattern's action and evidence, not its example data or a fixed visual style.

| Reader needs to… | Start with | What the page must reveal |
| --- | --- | --- |
| Trace a system | B01 route, B02 split | Where this input went and which branch it skipped |
| Explain a mechanism | B07 prediction, B14 linked views | Which premise changes the result and why |
| Make a decision | B05 assumption, B08 reversal | The trade-off and the condition that changes the choice |
| Diagnose a problem | B03 replay, B09 cause | The first relevant event, not just the final error |
| Check a claim | B26 evidence, B28 baseline | What was actually checked and what remains unknown |
| Return a choice | B18 cases, B10 handoff | The exact proposed change, including dependencies |

## Four evidence checks

Plan the checks before drawing. Get the expected answers independently of the page.
Do the source checks before writing the conclusion and the interaction check on the saved file.

1. **Pin both ends.** Record the input, entrypoint, units, relevant versions and baseline for each state.
   For code, include the compared revisions and whether the checkout had local edits. Generating the page can itself change a diff.
   For supplied data, identify the snapshot and filters. Separate observations, estimates and hypothetical edits.
2. **Verify surprising connections.** Trace each unexpected arrow, attribution or number to a specific result from the real command,
   trace or supplied record. Try the smallest safe counterexample in a scratch copy: change just the suspected cause and check the effect.
   If you cannot distinguish two explanations, show the alternatives or mark the link unverified. A file match is not a test run.
3. **Break the interaction.** Offline, use the visible label and the keyboard. Check the resulting verdict, highlighted path,
   marks and values against the source, not just the selected control. In memory or on a disposable copy, misdirect a label
   or shorten a bar without changing its number. The **same assertion** must pass on the original, fail for that defect,
   then pass on the untouched file. A timeout or broken test setup does not count.
   For a static page, corrupt the key mapping or annotation instead. Never damage the deliverable.
4. **Check what stays fixed.** Name the intended change. Compare membership, multiplicity and effective values by stable ID,
   including defaults, in addition to totals. Two errors can cancel. If another input drifts, freeze it in a separate run
   or label the combined change. For a single trace, reconcile the unchanged inputs and outputs at its boundaries.

## Build and deliver

- Default to one offline HTML file with inline styles, system fonts and native controls. Use inline SVG for geometry;
  give the diagram a text equivalent. Keep positions and scales stable across states. Label endpoints, units and skipped steps.
  Put the explanation beside the change. Link to precise source locations or show the reproduction command and its limits.
- For two alternatives, adapt [the worked comparison](assets/compare.html). It uses B02 to show where Git stops
  and B12 to keep a sibling file in view. Replace the rules, result, labels and evidence together.
  For a diff, use real lines instead of a schematic replacement. For an editor, preview the exact copyable output;
  check a round trip and distinguish a proposed edit from an applied one.
- Escape supplied content as data. Keep secrets out. Avoid remote dependencies and hidden requests.
  Add script only for behavior that needs it. Keep the core answer readable without script, motion, hover or color.
- Check narrow and wide layouts, keyboard focus, offline loading and print. For a script-free two-radio switch with separate
  labels, run [check-switch.cjs](scripts/check-switch.cjs) from a project with Playwright and Chromium already available.
  If the browser is installed separately, set `CHROMIUM_PATH` to its executable.
  The checker expects both results in print. Pass the file, then each exact label and a unique result for that state, default first.
  With `SKILL` set to this skill's directory, try:

  ```sh
  node "$SKILL/scripts/check-switch.cjs" "$SKILL/assets/compare.html" \
    "Ignore directory" "Manifest ignored" "Ignore contents" "Manifest listed"
  ```

  This checks the switch, not the facts or chart geometry. For other controls, use the same negative test in the available browser.
  Do not install tools or contact live systems without permission.
- Return the page, the answer and one action to try. Give a short evidence report: inputs, verified connection,
  defect caught and unchanged values. Name any failed, unrun or inapplicable check and why. Keep authoring notes off the page.

## Discipline

Do not call the artifact verified if any applicable check lacks evidence.
A screenshot, a passing suite that never opened the page, a checked radio or an unchanged sum is not enough.
Run the missing check or narrow the claim and tell the reader what remains unknown.
