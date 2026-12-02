# MCP schema loading: the per-harness token tax

The `harnesses` field on an `agents/mcp/registry.yaml` entry is not just a
*compatibility* lever (does this MCP make sense here) — it is a **per-request
token-budget** lever. The reason is that harnesses differ in *when* they send
an MCP server's tool schemas to the model.

## June 2026: Claude deferred tool schemas

Measured and sourced in the 2026-06 research artifact under
`.cheese/research/mcp-schema-loading/`:

| Harness | MCP tool-schema loading | Consequence |
|---|---|---|
| **Claude Code** | **Lazy / deferred by default** since v2.1.x (2026-01-14). Only tool *names* enter context at session start; full JSON schemas fetched on demand via `ToolSearch`. `ENABLE_TOOL_SEARCH` controls it (`true`/`false`/`auto`/`auto:N`); `alwaysLoad: true` opts a server out. Disabled on Vertex / non-first-party `ANTHROPIC_BASE_URL`. | A big MCP set costs ~names-only until used (~85% schema-token cut). |
| **Codex CLI** | **Eager** — lazy load is an open FR (#9266, #14507), unshipped. | Full schema cost every request. |
| **Cursor** | **Eager** + hard 40-tool cap (tools 41+ silently dropped). | Full cost + invisible tools past 40. |
| **Copilot CLI** | **Eager** — compaction-based context mgmt, no deferral. | Full cost; large sets trigger compaction loops. |

At the time, the other three `ap` render targets sent the configured schemas on
every request, even when the model called no tools.

### 2026-12 update: most harnesses now defer, and tilth loads up front

The table above is the 2026-06 state. By 2026-12, most harnesses defer MCP
tools behind a tool search. A deferred tilth tool caused schema errors: in 14
days, 45 of 231 Claude sessions called a tilth tool before its schema loaded
(244 errors). The registry opts Tilth out of deferral where the harness supports it:

| Harness | Defers? | tilth opt-out in this repo |
|---|---|---|
| Claude Code | yes | `alwaysLoad: true` in `chezmoi/.chezmoidata/claude.yaml`. `chezmoi/lib/claude-mcp-reconcile.sh` passes the key through. |
| Codex | yes, when the model supports search | `omit_tools_from: ["deferred"]` in `codex.yaml`. Codex 0.166.0 rejects an unknown value. Strict third-party code-mode-only sessions ignore the key. |
| Pi | configurable | `toolExposure: direct` per tool in `chezmoi/dot_pi/private_agent/mcp.json` |
| Antigravity | yes | per-tool `tools.<tool>.eager: true` in `agy.yaml`; no per-server key |
| Copilot CLI | yes | `"deferTools": "never"` in `chezmoi/private_dot_copilot/mcp-config.json.tmpl` |
| OpenCode | no deferral found | none needed; tilth sets `codemode: false` |
| Cursor CLI | yes, per a forum staff post | no opt-out found |
| OMP | no | tilth is not an OMP MCP |

Sources: Claude <https://code.claude.com/docs/en/mcp>; Codex
`codex-rs/config/src/mcp_types.rs` and `codex-rs/core/src/tools/spec_plan.rs`;
Pi `packages/coding-agent/docs/mcp.md`; Antigravity
<https://antigravity.google/docs/mcp>; Copilot
<https://docs.github.com/en/copilot/concepts/agents/copilot-cli/tool-search>.
Up-front tools use schema tokens on every request. Tilth runs in nearly every
coding session, so that cost replaces a tool search.

Antigravity names each eager tool separately. The installed Tilth binary
(`0.0.0-experimental+654ca3b`) reports only `tilth_read`, `tilth_search`, and
`tilth_write` over MCP with `--mcp --edit`. Check `tools/list` before adding or
removing names in `agy.yaml`.

T3 agents read the installed harness config, not the registry in the checkout.
After deployment, start a new session to check the initial tool declarations.
A successful read after discovery does not verify eager loading.

## Why this drives registry membership

A harness that loads an unused MCP tool up front pays for its schema on every
request. A harness that defers it still adds a candidate for discovery. The
`harnesses` list controls both compatibility and token cost.

Measured tool-schema footprint of the full MCP set, **after the 2026-06 tool-surface
trim** (~55k tokens; the three trimmed servers carry their pre-trim count in parens):

| MCP | tools | tokens | share |
|---|---|---|---|
| todoist | ~45 | ~38,000 | 69% |
| serena | 9 (was 12) | ~4,050 | 7% |
| tilth | 7 | ~3,500 | 6% |
| tavily | 5 | ~2,100 | 4% |
| hallouminate | 8 (was 9)¹ | ~2,050 | 4% |
| context7 | 2 | ~1,200 | 2% |

In June 2026, the trims reduced the eager coding set on Codex, Cursor, and
Copilot from about 22.8k to 17.05k tokens per request. This excludes the savings
from removing Todoist.

¹ The hallouminate `globalize_markdown` drop (9→8, ~250 tokens) ships separately
upstream and is **not** applied by this repo's config; the table row above already
reflects that post-upstream count, and once it lands it brings the eager set to
~16.8k.

On Claude the trim is token-neutral (deferred via `ToolSearch`) but still removes
broken/redundant tools from the candidate pool.

## The Todoist decision (worked example)

Todoist alone is **62%** of the footprint and is irrelevant to coding. It is
scoped out of every harness with an explicit empty membership list:

```yaml
todoist:
  ...
  harnesses: []   # renders into nothing
```

`harnesses: []` (empty, **not** absent) is the mechanism: in
`agent-profile/agent_profile/renderers/base.py`, `item_harnesses` falls back to
the default set (`_MCP_DEFAULT`) only when `harnesses` is *missing* (`None`); an
explicit empty list projects to zero harnesses. The entry stays in the registry
(documented, reversible) but renders nowhere.

Todoist is not lost: the **`todo` profile** (`profiles/todo/profile.yaml`)
defines it **inline** in its own `mcps:` block, independent of the registry
default — so the closed-world productivity session still gets it while every
coding harness sheds the 38k tokens.

## Takeaways for future edits

- Check whether the target harness loads the server up front or defers it.
- Put an MCP that you use infrequently in a dedicated profile with inline
  `mcps:`. See the Todoist example and [[agents-dir]].

See [[agents-dir]] for the registry's `harnesses` field, [[agent-profile]] for
how renderers project it per harness, and [[../harnesses/index]] for each
harness's native config surface.
