# Using Claude Code: The unreasonable effectiveness of HTML

Thariq Shihipar's Claude Code playbook, published by Anthropic on May 20, 2026,
describes using HTML instead of Markdown when a reader needs to inspect a design,
compare code changes or return a choice to the agent.[^playbook]

Canonical source: [Using Claude Code: The unreasonable effectiveness of HTML](https://claude.dev/blog/using-claude-code-the-unreasonable-effectiveness-of-html/)

## Why the author uses HTML

Shihipar prefers HTML for long, generated documents that he reviews more often
than he edits by hand. He wanted to follow the agent's decisions instead of skimming long plans.
A page can keep the main argument in view while the reader opens supporting
material, follows a diagram or compares alternatives side by side.[^playbook]

The author acknowledges that Markdown often costs fewer tokens. His argument
concerns attention and ease of review. The article reports personal experience,
not a measured improvement in comprehension or a requirement to replace
Markdown.[^playbook]

## Technical examples from Claude Code

The Claude Code examples start with the reader's task. Shihipar describes
asking the agent to use local files, Git history and connected tools as inputs.
The result can take several forms:[^playbook]

- **Planning:** Compare candidate approaches against their trade-offs. Keep the
  resulting plan and explorations available to the person or agent verifying
  the implementation.
- **Code review:** Put findings beside the changed lines in the actual diff.
  Use a flow diagram to explain the part of the change that needs context.
- **Learning:** Trace a rate limiter through its implementation. Combine a
  diagram, annotated excerpts and the cases that can surprise the reader.
- **Prototyping:** Let the reader try values on the component itself rather
  than describe the desired effect in prose.

## What a custom HTML editor returns

A temporary HTML editor lets the reader manipulate a particular set of data.
For example, the reader can reorder issues, change flags or annotate a diff.
Shihipar closes the loop with an export: copy the resulting values as JSON
or turn the selection into a prompt to paste into Claude Code. Moving a control
is not the same as changing a repository file.[^playbook]

## When a pattern earns a skill

Shihipar suggests trying a direct request for an HTML file before packaging a
recurring task as a skill. The reusable part is what the reader needs to do.
The article links to a [gallery of examples](https://github.com/anthropics/html-effectiveness).[^playbook]

For the distinction between these examples and the diagram skill in dotfiles,
see [[operations/technical-html-artifacts]].

[^playbook]: [Thariq Shihipar, Claude Code playbook](https://claude.dev/blog/using-claude-code-the-unreasonable-effectiveness-of-html/), especially “Getting started”, “Use cases” and “Frequently asked questions”.

_Source: <https://claude.dev/blog/using-claude-code-the-unreasonable-effectiveness-of-html/> · Updated: 2026-12-24_
