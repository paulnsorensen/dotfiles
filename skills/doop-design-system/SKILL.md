---
name: doop-design-system
model: inherit
description: >-
  Applies a product’s design system to a Doop canvas.
  Use when a user asks to design or change a screen, review a canvas, hand off a design, or apply tokens, components, guidelines, GitHub or Storybook imports, or a shared library.
---

# Doop design system

Use the requested canvas and the product's existing system. A visual match alone does
not show that a screen uses the same components or works in the shipped product.

## Discipline

| Rule | Real signal | Action |
| --- | --- | --- |
| Work only on the named target. | No canvas or Doop access is available. | Ask for the target, or give a brief checklist; do not invent or inspect other canvases. |
| Reuse before inventing. | A control looks right but is hand-copied. | Find its shipped component and use a linked instance. |
| Keep evidence at its boundary. | A screenshot looks correct. | Check rendered states, then mark interaction and accessibility unverified until tested in the product. |

## Work on a canvas

1. For live work, read the current `get_guide(topic:"doop-instructions")` first.
   Read the components guide when component behavior or library scope matters.
   Use `get_canvas` and `get_guidelines` to inspect the requested canvas, its
   pinned guidelines, existing components, and tokens or themes. Keep review-only
   requests read-only. If the target is unclear, ask before changing anything.
2. Identify the maintained source. A GitHub import pins style guidance derived
   from source; it does not bring in rendered controls. A Storybook import can
   bring in selected real rendered components, supported properties, source
   references, and themes. Imports capture CSS variations, but a story control
   that changes markup can leave the imported variant with default markup.
   Check the real component for content such as an error description. Do not
   infer behavior from either import.
3. Compose with linked shipped components through `<doop-use>`. Linked instances
   follow their canvas main; an unlinked hand-copy does not. Use supported
   properties, states, and themes. Use semantic role tokens as
   `var(--actual-name)` when that token exists; do not substitute raw values.
   Keep one-off page layout local. On a blank canvas, seed only the minimum
   shared tokens and primitives if no system exists.
4. Change only the requested frames and components. When work applies to one
   instance, set its properties instead of changing the canvas main. Replacing
   hand copies is explicit migration work; creating a linked main does not
   replace copies in unrelated frames. Test a new shared pattern with people
   before promoting it.
5. Inspect the task's actual states at narrow widths and in relevant themes with
   `get_frame_screenshot`. A screenshot checks appearance, not functional or
   accessibility conformance. For a form, check invalid, corrected, and saved
   states; test keyboard focus, error announcement, and recovery in the live
   rendered implementation.

A published library is a snapshot. Other canvases pull updates explicitly.
Do not publish, sync another canvas, or mark ready for development on a
person's behalf unless the request explicitly includes that action.

## Worked example

For a change-email form, inspect the canvas's field, error, button, and
confirmation patterns. Reuse the linked field and button in the invalid,
corrected, and save/confirmation states. Check that an invalid address remains
in the field with an inline error, then that a corrected address can save and
show confirmation. Check the error's actual text role, not only its color in a
screenshot. Check the error and confirmation at narrow width and in each
relevant theme. In the handoff, name the real component file and export, the
states inspected, and the product tests still needed: keyboard focus, error
announcement, correction, and save. If no live product test ran, label these
behaviors **unverified**.

## References

- [Doop import](https://doop.design/docs/import) and [components](https://doop.design/components)
- [Atlassian design tokens](https://atlassian.design/foundations/tokens/design-tokens)
- [GOV.UK contribution criteria](https://design-system.service.gov.uk/community/contribution-criteria/)
- [W3C conformance guidance](https://www.w3.org/WAI/WCAG22/Understanding/conformance)
