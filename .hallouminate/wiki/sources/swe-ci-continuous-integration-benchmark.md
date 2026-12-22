# SWE-CI: Evaluating Agent Capabilities in Maintaining Codebases via Continuous Integration

The SWE-CI authors' arXiv preprint (cs.SE, version 4), fetched 2026-12-20, supports the claim that coding agents often break previously passing tests during long, multi-round maintenance loops.
Canonical source: [SWE-CI: Evaluating Agent Capabilities in Maintaining Codebases via Continuous Integration](https://arxiv.org/abs/2603.03823)

## What the SWE-CI benchmark measures

SWE-CI is a repository-level benchmark built on the continuous-integration loop. It has 100 tasks. Each task comes from a real repository with an average of 233 days and 71 consecutive commits of history between a base commit and a target commit.[^abstract]
An Architect agent and a Programmer agent run dozens of rounds that generate requirements, edit code, and run tests until the target commit's tests pass.[^intro]
Its EvoScore metric weights later rounds more heavily, so early edits that keep the code easy to change score higher.[^evoscore]

## Regression findings across iterations

The paper reports that most of 20 models keep a zero-regression rate below 0.25. Only the two Claude Opus models exceed 0.5. Zero-regression rate is the share of samples in which no previously passing test fails during the whole run.[^regress]
Regression rate rises with iteration count for 12 of 20 models, while regression magnitude falls for 11 of 20. The authors only conjecture the cause: late rounds turn to trial and error on harder requirements.[^trend]
Most models solve fewer than half of the tasks by the end.[^solved]

## Limits for this repository

- SWE-CI measures test regressions, not code structure, duplication, or complexity.
- It evaluates models inside a loop and has no one-pass arm, so it does not show whether loops beat one-pass work.
- It is a preprint. Models and harnesses differ from the dotfiles skills and agents.

Used by: [[architecture/hill-climb-ratchet]].

[^abstract]: Abstract, arXiv:2603.03823; stored body `~/.local/share/cheese/paulnsorensen-dotfiles/research/behavioral-acceptance-ears-loops-refresh/raw/b01-arxiv.md:8`.
[^intro]: Section 1, <https://arxiv.org/html/2603.03823v4>; stored body `raw/b06-arxiv.md:22` in the same research directory.
[^evoscore]: Section 2.3, `raw/b06-arxiv.md:59-65`.
[^regress]: Observation 3, `raw/b06-arxiv.md:141`.
[^trend]: Observation 4, `raw/b06-arxiv.md:147-149`.
[^solved]: Observation 7, `raw/b06-arxiv.md:239-245`.

_Source: <https://arxiv.org/abs/2603.03823> · Updated: 2026-12-20 · Supersedes: none_
