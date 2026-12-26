# Pick a pattern by reader task

B numbers identify reusable patterns. Each pair of A numbers points to two distinct worked examples in the dotfiles
field guide (`docs/technical-html-artifacts.html`, anchors such as `#b01` and `#a01`). The guide is optional.
Use the actions below even when the guide is not installed. The examples are not evidence for a new claim.

## Trace a system

- **B01 · Trace one route** (A01, A03). Fix the map. Highlight only the hops for a named input and label the final output.
- **B02 · Find the first split** (A07, A64). Align two runs by checkpoint. Mark the first different decision and the steps never reached.
- **B04 · Keep the scene in view** (A17, A03). Keep a landmark visible while the reader changes focus. Let them return to the original view.
- **B24 · Keep parallel outcomes separate** (A08, A69). Follow each branch to its own outcome. Do not infer that the others finished when one succeeds.

## Explain a mechanism

- **B07 · Predict, then check** (A11, A41). Let the reader commit to a guess, change one variable, then reveal the result.
- **B11 · Find a second signal** (A37, A35). Hold the ambiguous reading in view. Add an observation that separates two explanations.
- **B14 · Link the selection across views** (A15, A57). Drive the diagram, calculation and caption from one selection. Echo its name in the result.
- **B21 · Swap the order, keep both inputs** (A21, A86). Start from the same state. Replay both orders and isolate which output depends on order.
- **B22 · Keep the summary, change the shape** (A76, A87). Find two samples with the same summary. Reveal the individual values, sequence or outliers that change the decision.

## Make a decision

- **B05 · Test the assumption** (A53, A12). Change one premise against the same evidence. Show whether the conclusion survives.
- **B08 · Say when to reconsider** (A18, A16). Pair the recommendation with a concrete condition that would reverse it. Let the reader try both sides.
- **B12 · Show what stays put** (A32, A41). Align stable identities. Mark only what moved and name a specific unchanged item.
- **B19 · Measure how much delay fits** (A66, A78). Draw the latest safe finish. Use up the remaining slack, then cross the deadline.
- **B25 · Compare total cost, not counts** (A85, A95). Keep the goal fixed. Price each step or miss, sum by alternative and compare with the unweighted count.

## Diagnose a problem

- **B03 · Keep the failed attempt** (A29, A30). Replay the rejected attempts for one ID. Show how they explain the final result or a gap.
- **B06 · Name the clock** (A22, A14). Put start, end and unit next to the interval. Distinguish elapsed time from work, waiting or a share of samples.
- **B09 · Pin the blocker to its cause** (A24, A04). Attach the finding to the line or event that causes it. Show what a proposed fix must preserve.
- **B16 · Separate retry from stop** (A40, A59). Show the retry condition on the return path and name the owner of a terminal failure.
- **B23 · Check what undo leaves behind** (A22, A73). Compare the state after rollback with the original target. List the residue, not just the reverted setting.
- **B27 · Count what still holds a slot** (A103, A107). List the owners still counted against capacity. Show exactly when another item fits.

## Check a claim

- **B13 · Mark what the scale skips** (A33, A56). Label the omitted range at the break. Restore a continuous scale before measuring distances.
- **B15 · Check the model against a measurement** (A27, A58). Pair a prediction with an independent observation for the same input and unit. Show the signed error.
- **B17 · Show what the count is out of** (A28, A60). Keep the numerator visible. Change the eligible population and recompute the share.
- **B20 · Rebuild a running total** (A67, A79). Start at a baseline. Apply signed deltas in order and reconcile the final value.
- **B26 · Separate missing evidence from failure** (A91, A96). Distinguish no record, a named check with no run, and an observed failure. Give each a next step.
- **B28 · Choose the version to compare against** (A108, A109). Hold the draft still and switch the reference version. Explain what an empty comparison means.
- **B29 · Check whether combining groups reverses the result** (A110, A111). Compare within groups and overall. Reweight to a common mix before attributing a reversal.

## Return a choice

- **B18 · Try one edit on several cases** (A61, A62). Apply one edit to the same set of cases, including an awkward one. Show what would break.
- **B10 · Hand back the edit** (A20, A49). Preview the exact payload with stable identifiers. Separate accepted edits, warnings and dependencies.
