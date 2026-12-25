# Cursor (retired)

The repo no longer supports Cursor. [PR #1813](https://github.com/paulnsorensen/dotfiles/pull/1813) records why the operator retired the editor on 2026-12-11: they no longer used it, and the Homebrew cask had changed to Grok Build. The operator removed the Grok Build cask on 2026-12-22. The old `cheese-grok` plugin challenged the reader’s claims but resisted doing the work for them. Its four skills and four commands are recoverable without reinstalling Cursor.[^1]

## What was removed

- The `ap` Cursor render target (`agent-profile/agent_profile/renderers/cursor.py`).
- The `cheese-grok` plugin under `cursor/plugins/` and its chezmoi installer (`install-cursor-plugin.sh` and `run_onchange_after_install-cursor-plugins.sh.tmpl`).
- The Cursor backend of the MCP sync in `agents/mcp/{lib,sync}.sh`.
- The `cursor` and `cursor-cli` Homebrew casks.
- The `theme/cursor/` theme file.
- Cursor as a skill-install target.

## What stays

- `/cursor/` stays in `.gitignore` and in `SYNC_SKIP_LIST`. The main checkout can still hold old Cursor runtime data, and sync must not link it into `$HOME`.
- The session-analytics skills still read historical Cursor transcripts. An external package provides that support.
- The shared `skills/grok-codebase/` outlived the Cursor copy, but was removed on 2026-12-22 for lack of use.[^2] See [[../architecture/agent-vs-skill-tiering]].
- `ap apply-compiled` still protects a user’s `.cursor/mcp.json` under the home target if an old snapshot lists it. That protection does not enable a Cursor renderer or preserve obsolete generated agents.[^3]

## How aggressive were the cheese-grok skills?

The Cursor skills varied from a quiet tour to a refusal to draft. These were instructions for the assistant, not measurements of how reliably a model followed them.

- **`/tour` — explain and stop.** In one session, give the project’s purpose, map its modules, then trace the requested feature function by function. Cite every claim. No saved notes, quiz, unsolicited risks or refactors. Past 10,000 tokens of tool output, summarize and ask whether to continue or switch to `/grok-codebase`.[^4]
- **`/grok-codebase` — test understanding.** Map building blocks, entry points, infrastructure and outbound calls in that order. Trace one request end to end. Save progress under `.cheese/grok/<repo>/`. Aim for 30,000 tokens of tool output before the quiz. Ask permission before quizzing.[^5]
- **`/read-mode-probe` — investigate, don’t fix.** Choose one question: what must hold and where can it break, where a value goes, how an error is handled, which paths run most often, or where the security boundaries are. Number and cite findings. Mark direct evidence `high`, an incomplete trace `med` and suspicion `low`. Suggest the next probes. Even when asked for a fix, ask to leave probe mode and wait.[^6]
- **`/design-doc` — require a human draft.** Refuse to start critique until the author supplies context, the problem, 3–5 measurable goals, 3–5 real exclusions, two credible alternatives plus doing nothing, and at least one risk specific to this project. The assistant could point out a missing kind of risk, not fill in the decision.[^7]

The **quiz** targeted the weakest area first. A wrong answer cost two confidence levels and triggered a lesson. Even “I think” or “maybe” cost one. Partial recall held steady. A specific answer with a file and line raised confidence and question difficulty. Three strong answers in a row retired that topic. The quiz ended when all four were done, the user stopped, or about 30 minutes passed.[^8]

## What the four commands demanded

The Cursor commands were reusable prompts. They asked the assistant to find counterexamples and omissions, not to make the draft sound more polished.

- **`/reading-probes`** asked for the strongest evidence against a hypothesis, the file that most contradicted a pattern, the introducing commit versus current intent, a seemingly important but unused function, the first two checks of a claim, or what a maintainer would miss in the user’s summary. Pick one. The last prompt forbade both agreement and rewriting.[^9]
- **`/hostile-editor`** had four steps in order. Quote every sentence that could go into another project’s design unchanged. Quote unmeasurable goals, negated goals posing as exclusions and straw-man alternatives. Pick the single weakest paragraph and ask exactly three questions so the author can rewrite it. Identify one missing risk specific to this system. No softened feedback or replacement draft.[^10]
- **`/tighten`** listed each hedge by line number and exact phrase, with a verdict: delete, replace with a specific claim, or keep. More than three hedges per 100 lines triggered a recommendation for a second pass. The author chose the cuts.[^11]
- **`/mental-model`** could scaffold blank sections in `docs/mental-model.md` or append a dated notes heading. It listed the blanks and suggested the next one. It could neither tidy earlier notes nor fill in answers, **even if asked**. The author had to explain the system in at most seven building blocks.[^12]

The **design-doc workflow** used the human draft, hostile critique, one requested fact at a time, a hedge audit, a human-drawn diagram, then a readiness check including rejection reasons and open questions. The assistant could transcribe the author’s diagram into Mermaid. Unlike `/mental-model`, the skill had an exception: if the user insisted after one explanation, it allowed a draft with a dated warning naming the AI-written sections. The always-on rule did not state that exception.[^7][^13]

## What Reader mode could block

The Cursor **reader-companion** rule defaulted to Ask or Plan, required explicit permission to edit and a `file:line` citation for each code claim, and preferred the author’s mental model to inference. It discouraged vague qualifiers. The separate legacy **Reader mode** denied `edit_file`, `write_file` and `tilth_write` and limited terminal command prefixes. Its instruction was to leave the mode before editing. Saving study notes or scaffolding a document required a writable context.[^13]

The Cursor hooks checked sensitive files, destructive shell commands and Git operations, then logged session end. Only the destructive-command hook specified `failClosed`. These settings do not prove the editor enforced a sandbox. The separate auto-review policy required a manual install.[^14]

## Recover the deleted Cursor skills without reinstalling Cursor

The last pre-removal source used here is the base of PR #1813. To inspect the exact prompts, list the plugin files and read one from Git. This leaves the checkout and live settings alone.

```sh
rev=1346d858e24f8645fbb935e3959dfde96ec3bd1b
plugin=cursor/plugins/local/cheese-grok
git ls-tree -r --name-only "$rev" -- "$plugin"
git show "$rev:$plugin/commands/hostile-editor.md"
```

For all 25 files, including the design template, quiz bank, rules and hooks, extract the plugin into a new temporary directory. Keep it separate from the ignored `cursor/` runtime tree. Review the old tool names and permissions before reuse. The old installer and IDE wiring are documented in `.hallouminate/wiki/harnesses/cursor.md` at the same revision.[^1]

```sh
out=$(mktemp -d) && git archive "$rev" "$plugin" | tar -xf - -C "$out"
```

_Source: PR #1813 and cheese-grok 0.1.0 at `1346d858`. Plugin paths below are relative to `cursor/plugins/local/cheese-grok/` at that revision. · Updated: 2026-12-12_

[^1]: `.cursor-plugin/plugin.json:1-5`, `README.md:7-33`; pre-removal `.hallouminate/wiki/harnesses/cursor.md:3-33`.
[^2]: Shared `skills/grok-codebase/SKILL.md:1-18` in the repo root, at `d4a40370`.
[^3]: Current `agent-profile/agent_profile/merged_settings_preservation.py:31-40`, `agent-profile/agent_profile/apply_compiled.py:154-171,276-288`, `agent-profile/tests/test_compile_apply_preservation.py:51-102`.
[^4]: `skills/tour/SKILL.md:17-57,73-81`.
[^5]: `skills/grok-codebase/SKILL.md:19-47,184-216`.
[^6]: `skills/read-mode-probe/SKILL.md:11-23,32-84,86-118`.
[^7]: `skills/design-doc/SKILL.md:18-55,75-121`, `skills/design-doc/templates/00X-template.md:1-84`.
[^8]: `skills/grok-codebase/QUIZ.md:6-48,217-231`.
[^9]: `commands/reading-probes.md:3-37`.
[^10]: `commands/hostile-editor.md:3-31`.
[^11]: `commands/tighten.md:3-24`.
[^12]: `commands/mental-model.md:3-38`.
[^13]: `rules/reader-companion.mdc:1-46`, `modes/reader.json:5-27`.
[^14]: `hooks.json:3-38`, `agent-autonomy/README.md:7-22`.
