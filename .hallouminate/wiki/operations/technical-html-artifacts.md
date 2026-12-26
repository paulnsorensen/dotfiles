# Technical HTML artifacts

A technical HTML artifact helps a reader inspect a decision, trace a code path
or send choices back to an agent. Start with the question the reader needs to
answer. A diagram of service connections and a walkthrough of a single request
answer different questions, even when they describe the same system.

In [Using Claude Code: The unreasonable effectiveness of HTML](../sources/the-unreasonable-effectiveness-of-html.md),
Thariq Shihipar describes how a page lets readers compare alternatives and
return feedback to an agent.[^article]
Use the `technical-html-artifact` skill to turn a recurring question into an
offline HTML walkthrough. It does not replace required Markdown documents.

## When to reuse a pattern

Start with the [technical HTML field guide](../../../docs/technical-html-artifacts.html).
Collection A keeps worked examples, including unusual one-offs.
Record the reader's question, the steps that reveal the answer and the limit
of the evidence. Keep a template or an authoring recipe separate from the
examples it could help produce.

Promote a pattern to B only when it helps with two distinct reader tasks.
For example, replay can explain why a job finishes late or why a word lands
far from the centre of a word cloud. Both results hide failed attempts.
Two versions of the same queue demo would not show that the pattern transfers
to another task.[^guide]

## Four evidence checks for a technical HTML artifact

The `technical-html-artifact` skill groups the field guide patterns by six
reader tasks. The installed skill includes a short index and a working Git
comparison because the checkout with the full guide may not be available.
Read all six sections. A diff review can need a baseline, a cause and a
check on what did not change. Those patterns sit in three different sections.
State what the evidence cannot prove on the page itself.[^skill]

1. Pin the inputs, versions and relevant environment on both sides.
2. Source every material claim. Mark assumptions. A file name alone cannot
   place a call in a trace. Test a surprising link by changing just the
   suspected cause in a disposable copy when possible.
3. Break the interaction in memory. Confirm the same check passes before
   the break, fails for the expected reason and passes again after reload.
4. Compare unchanged items by identity, including computed defaults.
   Check totals separately.

A test can click a radio directly and pass even if its label points to
the wrong result. The Git comparison tests check that binding even without
a browser. With Playwright, the switch checker tries each visible label,
Tab and arrow keys. It then redirects a label in memory. Only a stale
result counts as catching the defect, not a timeout. After a reload, the
checker tests the print layout from each selection. All results must appear.
It does not verify the facts or the chart scale.[^switch]

The skillz cases pair requests that differ in one decision. For example,
changing the comparison base can turn a regression into an empty diff.
Keep shared evidence in one family so the pair cannot straddle training
and holdout. A valid case file is not a passing model trial.[^cases]

Each task has a good page and a page with one wrong fact. The local grader
reads the saved HTML against the staged input. It does not run page scripts.
If the submitted page is not valid UTF-8, it scores zero. If the staged input
is not valid UTF-8, the grader reports a setup error instead.
For example, two requests can both return 200. The grader can reject a wrong
return time, but finding the right values does not prove that the diagram
connects them correctly. The model judge checks those connections and the
author’s evidence for any test claims.[^grading]

## Compare design options or review a diff

A comparison puts the same criteria beside each option. For example, if two
designs move a retry from a client to a worker, show who retries, what happens
on timeout and which choice the reviewer still needs to make.

A code review starts with the real diff instead. Attach each finding to the
changed lines and distinguish the consequence from the suggested fix.
A diagram can explain why a change matters, but it cannot show which lines
actually changed.[^article]

## Explain a code path with a diagram and annotated snippets

A code walkthrough follows one input from the entry point to a visible result.
For a rate limiter, show where the request arrives, where the code checks the
budget and which branch rejects the request. Put the relevant code excerpt
beside each step. Label assumptions instead of inventing a missing link.[^article]

The existing `interactive-system-diagram` skill answers a narrower question:
which systems communicate, and how do those connections change by proposal?
It uses one diagram with overview, map and detail views. Each connection needs
a source for its state in each proposal. A group connection summarizes its
members rather than claiming independent evidence.[^diagram]

Use [[architecture/agents-dir]] for the executable template and its checks.
The topology skill excludes static flowcharts, schemas, data charts and
before-and-after pull request walkthroughs.[^scope]

## Trace a test plan back to its inputs

An HTML walkthrough of a test plan needs both the reference commit and the
state of the checkout. At a clean `44e6b69a`, `qjust check --plan` selected
three Bats files against the branch point, two against the parent and none
against the same commit. Adding the walkthrough itself changes the input.[^plan]

Check each unexpected connection before drawing it. The selector read
`website/content/docs/**` in a cleanup test as `docs/**`. Replacing just that
sample path in memory removed the cleanup test from the HTML matches.[^match]

Separate test selection from browser evidence. None of those tests opened
the guide. A browser check clicked **Equal mix** and verified that the lead
switched from A to B. Pointing the label at **By type** in memory made that
same check fail. A file count alone cannot show that the control works.[^browser]

## Check what stays fixed in a what-if comparison

A fair technical HTML comparison checks the inputs that should stay fixed,
not just the outcome. In the shard experiment, eight and nine batches of test
files both peaked at 103.570 seconds of test weight. One file held that entire
weight. Splitting it into two hypothetical parts let a ninth batch lower the
peak from 101.490 to 90.235. These weights do not measure elapsed time.[^shards]

Recomputing defaults changed more than the split. The scheduler uses the median
weight for 12 unlisted files. Replacing one row with two raised that median
from 1.915 to 1.920. The total rose from 811.580 to 811.640. Give those files
their original weights explicitly to isolate the split.[^median]

As in the test-plan walkthrough, pin the inputs, verify the connection and
break one interaction. Check the bars against the scheduler's assignments.
A shorter bar can leave the printed number correct. Also check each unchanged
weight: two errors can cancel in the total.[^shards]

## Return a decision to the agent

An interactive HTML editor needs a way to return the reader's work. For a
feature flag review, let the reader inspect dependencies and choose values.
Export the selection as a prompt or structured data for review. A changed
control only shows a choice; it is not evidence that the change was applied.[^article]

Shihipar suggests trying a one-off request first. If the same question recurs,
the repeatable pattern includes the evidence the reader needs and the result
they can take away, not just a colour scheme.[^article]

[^guide]: [Keep the failed attempt](../../../docs/technical-html-artifacts.html#b03), examples A29 and A30.
[^article]: [Shihipar's playbook on HTML output](../sources/the-unreasonable-effectiveness-of-html.md), technical examples and custom editors.
[^skill]: `skills/technical-html-artifact/SKILL.md:15-59`; `skills/technical-html-artifact/references/patterns.md:1-52`.
[^switch]: `skills/technical-html-artifact/scripts/check-switch.cjs:7-72`; `tests/technical-html-artifact.test.mjs:73-93`; `tests/technical-html-artifact.browser.mjs:29-63`.
[^cases]: `skills/technical-html-artifact/evals/evals.json:256-299`; `tests/technical-html-artifact.test.mjs:96-131`.
[^grading]: `skills/technical-html-artifact/evals/autoimprove.json:6-12`; `skills/technical-html-artifact/evals/gates/page.py:222-312`; `tests/technical-html-artifact.test.mjs:133-217`.
[^diagram]: `skills/interactive-system-diagram/SKILL.md:17-21,32-37`; `skills/interactive-system-diagram/references/widget-scaffold.md:60-67,94-96`.
[^scope]: `skills/interactive-system-diagram/SKILL.md:4-7,45-65`.
[^plan]: `docs/check-plan.html:132-155,224-228`; `tests/lib/affected.py:130-153`.
[^match]: `docs/check-plan.html:207-216`; `tests/lib/affected.py:156-168`; `tests/wt-sweep.bats:1080`.
[^browser]: `docs/check-plan.html:218-222`; `docs/technical-html-artifacts.html:858-876`.
[^shards]: `docs/shard-balance.html:108-195,203-214`; `tests/lib/shard.sh:50-61`; `tests/run-tests.sh:117-143` at `365835a8`.
[^median]: `docs/shard-balance.html:166-201`; `tests/shard-weights.tsv:1-12,69-70` and `tests/lib/shard.sh:24-47,64-77` at `365835a8`.

_Source: [[sources/the-unreasonable-effectiveness-of-html]], the dotfiles HTML and topology skills, the local check walkthrough and the shard experiment · Updated: 2026-12-26 · Supersedes: sourcing only surprising links_
