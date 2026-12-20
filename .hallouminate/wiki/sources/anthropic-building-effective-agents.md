# Building effective agents

Anthropic's engineering article, published 2024-12-19 and last verified 2026-12-20, supports the claim that an evaluator-optimizer loop needs clear evaluation criteria, ground truth from the environment, and explicit stopping conditions.
Canonical source: [Building effective agents](https://www.anthropic.com/engineering/building-effective-agents)

## Evaluator-optimizer loops

The article defines the evaluator-optimizer workflow as one LLM call that generates a response while another evaluates it and gives feedback in a loop.[^eo]
It says the workflow fits "when we have clear evaluation criteria, and when iterative refinement provides measurable value".[^fit]

## Ground truth and stopping conditions for agents

The article says agents must "gain 'ground truth' from the environment at each step (such as tool call results or code execution)" to assess progress.[^gt]
It also says it is common to include "stopping conditions (such as a maximum number of iterations) to maintain control".[^gt]

## Relevance to the dotfiles loops

The article supports separating a repair loop that stops on passing acceptance from an optimization loop that compares candidates on a metric. It gives no controlled comparison of loops with one-pass work.
As of 2026-12-20 the old URL redirects to <https://www.anthropic.com/research/building-effective-agents>.[^redirect]

Used by: [[architecture/hill-climb-ratchet]].

[^eo]: Stored body `~/.local/share/cheese/paulnsorensen-dotfiles/research/behavioral-acceptance-ears-loops-refresh/raw/a05-anthropic.com.md:112`.
[^fit]: `raw/a05-anthropic.com.md:114` in the same research directory.
[^gt]: `raw/a05-anthropic.com.md:123`.
[^redirect]: `raw/a05-anthropic.com.md:5`.

_Source: <https://www.anthropic.com/engineering/building-effective-agents> · Updated: 2026-12-20 · Supersedes: none_
