#!/usr/bin/env bash
# analyze.sh <domain|all> <target> [harness] — tool-efficiency analytics digests.
# Domains: tool-usage error-forensics fix-recommendations permission-friction
#          mcp-health token-economics grounding
# Target: a tool name (Bash, Read), a Bash command prefix, an MCP server name
#         for mcp-health, or '%' to scan everything.
# Harness: all (default) | claude | codex | omp | cursor | copilot
# SESSIONS_DB selects an existing package-compatible database without refresh.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=skills/session-analytics/scripts/report-lib.sh
source "$SCRIPT_DIR/../../session-analytics/scripts/report-lib.sh"
# shellcheck source=skills/tool-efficiency/scripts/cohort-lib.sh
source "$SCRIPT_DIR/cohort-lib.sh"

usage() {
    sed -n '2,8p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 2
}

[[ $# -ge 2 ]] || usage
DOMAIN="$1"
TARGET="$2"
HARNESS="${3:-all}"
T="${TARGET//\'/\'\'}" # SQL-quote the target

# hf [alias.] — harness predicate fragment; empty when harness=all
hf() { [[ "$HARNESS" == all ]] || printf "AND %sharness = '%s'" "${1:-}" "${HARNESS//\'/\'\'}"; }

case "$DOMAIN" in
    tool-usage|error-forensics|fix-recommendations|permission-friction|mcp-health|token-economics|grounding|all) ;;
    *) echo "Unknown domain: $DOMAIN" >&2; usage ;;
esac

cohort_init || exit $?
cohort_audit
run() { cohort_query "$1"; }

d_tool_usage() {
    echo "## Tool Usage: $TARGET  (harness=$HARNESS)"
    echo
    echo "### Frequency (top 20 tools, all)"
    run "SELECT tool_name, count(*) AS uses,
                round(count(*) * 100.0 / sum(count(*)) OVER (), 1) AS pct_of_all
         FROM tool_uses WHERE 1=1 $(hf)
         GROUP BY tool_name ORDER BY uses DESC LIMIT 20;"
    echo
    echo "### Weekly trend for the target"
    run "SELECT date_trunc('week', timestamp::DATE) AS week, count(*) AS uses
         FROM tool_uses WHERE tool_name = '$T' $(hf)
         GROUP BY week ORDER BY week;"
    echo
    echo "### Project distribution"
    run "SELECT regexp_extract(cwd, '.*/([^/]+)\$', 1) AS project, count(*) AS uses
         FROM tool_uses WHERE tool_name = '$T' $(hf)
         GROUP BY project ORDER BY uses DESC LIMIT 10;"
    if [[ "$TARGET" == Bash ]]; then
        echo
        echo "### Task fit: top Bash command prefixes"
        run "SELECT split_part(bash_cmd, ' ', 1) AS cmd_prefix, count(*) AS uses
             FROM tool_uses WHERE tool_name = 'Bash' AND bash_cmd IS NOT NULL $(hf)
             GROUP BY cmd_prefix ORDER BY uses DESC LIMIT 20;"
    fi
}

d_error_forensics() {
    echo "## Error Forensics: $TARGET  (harness=$HARNESS)"
    echo
    echo "### Error rate: target vs baseline"
    run "WITH target AS (
             SELECT count(*) AS total,
                    count(tr.tool_use_id) AS calls_with_results,
                    count(*) - count(tr.tool_use_id) AS missing_results,
                    coalesce(sum(CASE WHEN tr.is_error='true' THEN 1 ELSE 0 END), 0) AS errors
             FROM tool_uses tu LEFT JOIN tool_results tr ON tu.harness = tr.harness AND tu.sessionId = tr.sessionId AND tu.tool_use_id = tr.tool_use_id
             WHERE tu.tool_name LIKE '$T' $(hf tu.)
         ),
         baseline AS (
             SELECT count(*) AS total,
                    count(tr.tool_use_id) AS calls_with_results,
                    count(*) - count(tr.tool_use_id) AS missing_results,
                    coalesce(sum(CASE WHEN tr.is_error='true' THEN 1 ELSE 0 END), 0) AS errors
             FROM tool_uses tu LEFT JOIN tool_results tr ON tu.harness = tr.harness AND tu.sessionId = tr.sessionId AND tu.tool_use_id = tr.tool_use_id
             WHERE 1=1 $(hf tu.)
         )
         SELECT 'target' AS scope, total, calls_with_results, missing_results, errors,
                round(errors*100.0/nullif(calls_with_results,0),1) AS error_pct FROM target
         UNION ALL
         SELECT 'baseline', total, calls_with_results, missing_results, errors,
                round(errors*100.0/nullif(calls_with_results,0),1) FROM baseline;"
    echo
    echo "### Recurring error signatures"
    run "SELECT substr(tr.content, 1, 150) AS error, count(*) AS occ
         FROM tool_uses tu LEFT JOIN tool_results tr ON tu.harness = tr.harness AND tu.sessionId = tr.sessionId AND tu.tool_use_id = tr.tool_use_id
         WHERE tu.tool_name LIKE '$T' AND tr.is_error = 'true' $(hf tu.)
         GROUP BY error ORDER BY occ DESC LIMIT 15;"
    if [[ "$TARGET" == "%" ]]; then
        echo
        echo "### Error rate by tool (>=5 calls)"
        run "SELECT tu.tool_name, count(*) AS total,
                    count(tr.tool_use_id) AS calls_with_results,
                    count(*) - count(tr.tool_use_id) AS missing_results,
                    sum(CASE WHEN tr.is_error='true' THEN 1 ELSE 0 END) AS errors,
                    round(sum(CASE WHEN tr.is_error='true' THEN 1 ELSE 0 END)*100.0/nullif(count(tr.tool_use_id),0),1) AS error_pct
             FROM tool_uses tu LEFT JOIN tool_results tr ON tu.harness = tr.harness AND tu.sessionId = tr.sessionId AND tu.tool_use_id = tr.tool_use_id
             WHERE 1=1 $(hf tu.)
             GROUP BY tu.tool_name HAVING count(tr.tool_use_id) >= 5
             ORDER BY errors DESC LIMIT 20;"
    fi
    echo
    echo "Note: <5 target calls = insufficient signal."
}

d_fix_recommendations() {
    echo "## Fix Recommendations (raw signal): $TARGET  (harness=$HARNESS)"
    echo
    echo "### High-error tools (>=40% errors, >=3 calls) — swap or fix call shape"
    run "SELECT tu.tool_name, count(*) AS calls,
                count(tr.tool_use_id) AS calls_with_results,
                count(*) - count(tr.tool_use_id) AS missing_results,
                sum(CASE WHEN tr.is_error='true' THEN 1 ELSE 0 END) AS errors,
                round(sum(CASE WHEN tr.is_error='true' THEN 1 ELSE 0 END)*100.0/nullif(count(tr.tool_use_id),0),1) AS error_pct
         FROM tool_uses tu LEFT JOIN tool_results tr ON tu.harness = tr.harness AND tu.sessionId = tr.sessionId AND tu.tool_use_id = tr.tool_use_id
         WHERE tu.tool_name LIKE '$T' $(hf tu.)
         GROUP BY tu.tool_name
         HAVING count(tr.tool_use_id) >= 3
            AND sum(CASE WHEN tr.is_error='true' THEN 1 ELSE 0 END)*100.0/count(tr.tool_use_id) >= 40
         ORDER BY error_pct DESC, calls DESC LIMIT 15;"
    echo
    echo "### Allowlist adds (prefixes denied >=2 times; claude-dominant signal)"
    run "SELECT split_part(bash_cmd, ' ', 1) AS cmd_prefix, count(*) AS uses,
                count(tr.tool_use_id) AS calls_with_results,
                count(*) - count(tr.tool_use_id) AS missing_results,
                sum(CASE WHEN tr.is_error='true' AND tr.content LIKE 'Permission%' THEN 1 ELSE 0 END) AS denied
         FROM tool_uses tu LEFT JOIN tool_results tr ON tu.harness = tr.harness AND tu.sessionId = tr.sessionId AND tu.tool_use_id = tr.tool_use_id
         WHERE tu.tool_name = 'Bash' AND tu.bash_cmd IS NOT NULL $(hf tu.)
         GROUP BY cmd_prefix
         HAVING sum(CASE WHEN tr.is_error='true' AND tr.content LIKE 'Permission%' THEN 1 ELSE 0 END) >= 2
         ORDER BY denied DESC LIMIT 15;"
    echo
    echo "### Raw-bash that should route to a dedicated tool/skill"
    run "SELECT
             CASE
                 WHEN bash_cmd LIKE 'find %' OR bash_cmd LIKE '% find %' THEN 'find -> tilth_search'
                 WHEN bash_cmd LIKE 'grep %' OR bash_cmd LIKE 'egrep %' OR bash_cmd LIKE 'rg %' THEN 'grep/rg -> tilth_search'
                 WHEN bash_cmd LIKE 'cat %' AND bash_cmd NOT LIKE '%>%' THEN 'cat -> tilth_read'
                 WHEN bash_cmd LIKE 'sed %' OR bash_cmd LIKE '%sed -i%' THEN 'sed -> tilth_write'
                 WHEN bash_cmd LIKE '%python3%json%' THEN 'python3 json -> jq'
                 WHEN bash_cmd LIKE '%git add%' AND bash_cmd LIKE '%git commit%' THEN 'git add+commit -> /commit'
                 ELSE NULL
             END AS swap,
             count(*) AS uses
         FROM tool_uses tu
         WHERE tu.tool_name = 'Bash' AND tu.bash_cmd IS NOT NULL $(hf tu.)
         GROUP BY swap HAVING swap IS NOT NULL
         ORDER BY uses DESC;"
    echo
    echo "### MCP servers — repair (high error) or retire (idle)"
    run "SELECT split_part(mc.tool_name, '__', 2) AS server,
                count(*) AS calls,
                count(tr.tool_use_id) AS calls_with_results,
                count(*) - count(tr.tool_use_id) AS missing_results,
                sum(CASE WHEN tr.is_error='true' THEN 1 ELSE 0 END) AS errors,
                round(sum(CASE WHEN tr.is_error='true' THEN 1 ELSE 0 END)*100.0/nullif(count(tr.tool_use_id),0),1) AS error_pct
         FROM mcp_calls mc LEFT JOIN tool_results tr ON mc.harness = tr.harness AND mc.sessionId = tr.sessionId AND mc.tool_use_id = tr.tool_use_id
         WHERE 1=1 $(hf mc.)
         GROUP BY server ORDER BY error_pct DESC, calls ASC LIMIT 20;"
    echo
    echo "Advisory only: sections with <2 rows = insufficient signal; empty denial data on codex/omp is missing signal, not zero friction."
}

d_permission_friction() {
    echo "## Permission Friction: $TARGET  (harness=$HARNESS; claude-dominant signal)"
    echo
    echo "### Bash result coverage"
    run "SELECT count(*) AS calls, count(tr.tool_use_id) AS calls_with_results,
                count(*) - count(tr.tool_use_id) AS missing_results
         FROM tool_uses tu LEFT JOIN tool_results tr
           ON tu.harness = tr.harness AND tu.sessionId = tr.sessionId AND tu.tool_use_id = tr.tool_use_id
         WHERE tu.tool_name = 'Bash' $(hf tu.);"
    echo
    echo "### Denial categories"
    run "SELECT
             CASE
                 WHEN bash_cmd LIKE '%python3%' THEN 'python3 inline'
                 WHEN bash_cmd LIKE 'find %' OR bash_cmd LIKE '% find %' THEN 'find (use tilth_search)'
                 WHEN bash_cmd LIKE 'grep %' OR bash_cmd LIKE 'egrep %' THEN 'grep (use tilth_search)'
                 WHEN bash_cmd LIKE 'sed %' OR bash_cmd LIKE '%sed -i%' THEN 'sed (use tilth_write)'
                 WHEN bash_cmd LIKE 'cd %' AND bash_cmd LIKE '%git%' THEN 'cd+git (use wt-git)'
                 WHEN bash_cmd LIKE '%git add%&&%git commit%' THEN 'git add+commit (use /commit)'
                 ELSE 'other: ' || substr(bash_cmd, 1, 40)
             END AS category,
             count(*) AS denials
         FROM tool_uses tu LEFT JOIN tool_results tr ON tu.harness = tr.harness AND tu.sessionId = tr.sessionId AND tu.tool_use_id = tr.tool_use_id
         WHERE tu.tool_name = 'Bash' AND tr.is_error = 'true'
           AND tr.content LIKE 'Permission to use Bash%' $(hf tu.)
         GROUP BY category ORDER BY denials DESC;"
    echo
    echo "### Allowlist gaps (>=5 uses, ordered by denials)"
    run "SELECT split_part(bash_cmd, ' ', 1) AS cmd_prefix, count(*) AS uses,
                count(tr.tool_use_id) AS calls_with_results,
                count(*) - count(tr.tool_use_id) AS missing_results,
                sum(CASE WHEN tr.is_error='true' AND tr.content LIKE 'Permission%' THEN 1 ELSE 0 END) AS denied
         FROM tool_uses tu LEFT JOIN tool_results tr ON tu.harness = tr.harness AND tu.sessionId = tr.sessionId AND tu.tool_use_id = tr.tool_use_id
         WHERE tu.tool_name = 'Bash' AND tu.bash_cmd IS NOT NULL $(hf tu.)
         GROUP BY cmd_prefix HAVING count(tr.tool_use_id) >= 5
         ORDER BY denied DESC LIMIT 20;"
    echo
    echo "### Compound-command friction (pipes / && that get denied)"
    run "SELECT substr(bash_cmd, 1, 120) AS cmd, count(*) AS denials
         FROM tool_uses tu LEFT JOIN tool_results tr ON tu.harness = tr.harness AND tu.sessionId = tr.sessionId AND tu.tool_use_id = tr.tool_use_id
         WHERE tu.tool_name = 'Bash' AND tr.is_error = 'true'
           AND tr.content LIKE 'Permission to use Bash%'
           AND (bash_cmd LIKE '%|%' OR bash_cmd LIKE '%&&%') $(hf tu.)
         GROUP BY cmd ORDER BY denials DESC LIMIT 15;"
    echo
    echo "Empty results on codex/omp = insufficient signal, not zero friction."
}

d_mcp_health() {
    echo "## MCP Health: $TARGET  (harness=$HARNESS; claude-dominant signal)"
    echo
    echo "### Volume & errors for the target server"
    run "SELECT split_part(mc.tool_name, '__', 2) AS server,
                count(*) AS calls,
                count(tr.tool_use_id) AS calls_with_results,
                count(*) - count(tr.tool_use_id) AS missing_results,
                sum(CASE WHEN tr.is_error='true' THEN 1 ELSE 0 END) AS errors,
                round(sum(CASE WHEN tr.is_error='true' THEN 1 ELSE 0 END)*100.0/nullif(count(tr.tool_use_id),0),1) AS error_pct
         FROM mcp_calls mc
         LEFT JOIN tool_results tr ON mc.harness = tr.harness AND mc.sessionId = tr.sessionId AND mc.tool_use_id = tr.tool_use_id
         WHERE split_part(mc.tool_name, '__', 2) LIKE '$T' $(hf mc.)
         GROUP BY server ORDER BY calls DESC;"
    echo
    echo "### Method breakdown"
    run "SELECT split_part(mc.tool_name, '__', 3) AS method, count(*) AS calls
         FROM mcp_calls mc
         WHERE split_part(mc.tool_name, '__', 2) LIKE '$T' $(hf mc.)
         GROUP BY method ORDER BY calls DESC LIMIT 20;"
    echo
    echo "### Server leaderboard (idle detection)"
    run "SELECT split_part(tool_name, '__', 2) AS server,
                count(*) AS calls,
                count(DISTINCT (harness, sessionId)) AS sessions,
                max(timestamp)::DATE AS last_used
         FROM mcp_calls WHERE 1=1 $(hf)
         GROUP BY server ORDER BY calls DESC;"
}

d_token_economics() {
    echo "## Token Economics: $TARGET  (harness=$HARNESS)"
    echo
    echo "### Signal probe: usage payloads per harness (0 with_usage = insufficient signal)"
    run "SELECT harness,
                count(*) FILTER (WHERE json_extract(message, '\$.usage') IS NOT NULL) AS with_usage,
                count(*) AS total
         FROM raw_entries WHERE message IS NOT NULL $(hf)
         GROUP BY harness;"
    echo
    echo "### Token totals per session (per assistant turn, NOT per tool call)"
    echo "input_tokens: codex includes cached tokens; claude excludes cache reads (cache_read)"
    run "SELECT sessionId, harness,
             CASE harness WHEN 'codex' THEN 'incl_cache' ELSE 'excl_cache' END AS input_basis,
             sum(CAST(json_extract_string(message, '\$.usage.input_tokens') AS BIGINT)) AS input_tokens,
             sum(CAST(json_extract_string(message, '\$.usage.output_tokens') AS BIGINT)) AS output_tokens,
             sum(CAST(json_extract_string(message, '\$.usage.cache_read_input_tokens') AS BIGINT)) AS cache_read
         FROM raw_entries
         WHERE type IN ('assistant','token_usage') AND json_extract(message, '\$.usage') IS NOT NULL $(hf)
         GROUP BY sessionId, harness ORDER BY output_tokens DESC LIMIT 10;"
    echo
    echo "### Call-volume proxy (labelled NOT cost)"
    run "SELECT tool_name, count(*) AS calls
         FROM tool_uses WHERE tool_name LIKE '$T' $(hf)
         GROUP BY tool_name ORDER BY calls DESC LIMIT 15;"
    echo
    echo "Token volume only — never estimate dollars."
}

# d_grounding — how agents call the hallouminate `ground` tool. The target is
# ignored. Direct calls match every harness spelling of the tool name (claude
# `mcp__plugin_hallouminate_hallouminate__ground`, omp `mcp__hallouminate_ground`).
# Codex code mode nests MCP calls as `tools.<name>(...)` inside one `exec` call,
# so each nested call site in `bash_cmd` counts as one call.
# A harness counts only when the scoped data holds an MCP call for it, direct or
# nested, so a harness whose logs name none never reads as "never grounds".
d_grounding() {
    local site="tools\.[A-Za-z0-9_]+\("
    local kind="CASE
            WHEN lower(n) LIKE '%hallouminate%ground' THEN 'ground'
            WHEN lower(n) LIKE '%hallouminate%read_markdown' THEN 'read_markdown'
            WHEN lower(n) LIKE '%tilth_write' OR lower(n) IN ('edit', 'write', 'apply_patch', 'ast_edit') THEN 'edit'
            WHEN lower(n) LIKE '%tilth_read' OR lower(n) = 'read' THEN 'file_read'
            ELSE 'other' END"
    # k: one row per direct tool call or nested code-mode call, with its kind,
    # its turn (claude message id, else the call id), and its origin.
    # Code-mode calls come from splitting the exec code at each `tools.` token,
    # so a call nested in another call's arguments keeps its own row. Options
    # are read by key position; a non-literal argument leaves the corpus unknown.
    local gcte="WITH obs AS (
            SELECT harness FROM mcp_calls
            UNION SELECT harness FROM tool_uses
            WHERE tool_name = 'exec' AND regexp_matches(coalesce(bash_cmd, ''), 'tools\.mcp__[A-Za-z0-9_]+\(')
        ),
        meta AS (
            SELECT DISTINCT sessionId, mid, side, json_extract_string(blk, '\$.id') AS id
            FROM (SELECT sessionId, json_extract_string(message, '\$.id') AS mid,
                         coalesce(isSidechain, false) AS side,
                         unnest(json_extract(message, '\$.content[*]')) AS blk
                  FROM raw_entries WHERE harness = 'claude' AND type = 'assistant')
            WHERE json_extract_string(blk, '\$.type') = 'tool_use'
        ),
        subs AS (
            SELECT harness, sessionId FROM main.sessions WHERE parent_session_id IS NOT NULL
            UNION SELECT harness, sessionId FROM raw_entries
            WHERE harness <> 'claude' GROUP BY harness, sessionId HAVING bool_or(coalesce(isSidechain, false))
        ),
        calls AS (SELECT * FROM tool_uses WHERE harness IN (SELECT harness FROM obs)),
        ev AS (
            SELECT harness, sessionId, tool_use_id, timestamp, tool_name AS n,
                   coalesce(input::VARCHAR, '') AS txt, false AS nested,
                   json_extract(input, '\$.top_files') IS NOT NULL AS set_top,
                   json_extract(input, '\$.snippet_chars') IS NOT NULL AS set_snip,
                   try_cast(json_extract_string(input, '\$.snippet_chars') AS INTEGER) AS snip,
                   CASE WHEN json_extract_string(input, '\$.corpus') IS NOT NULL THEN 'set' ELSE 'missing' END AS corpus_arg
            FROM calls WHERE NOT (tool_name = 'exec' AND regexp_matches(coalesce(bash_cmd, ''), '$site'))
            UNION ALL
            SELECT harness, sessionId, tool_use_id, timestamp,
                   regexp_extract(f, '^([A-Za-z0-9_]+)\(', 1), f, true,
                   regexp_matches(f, '[{,]\s*top_files\s*:'),
                   regexp_matches(f, '[{,]\s*snippet_chars\s*:'),
                   try_cast(regexp_extract(f, '[{,]\s*snippet_chars\s*:\s*([0-9]+)', 1) AS INTEGER),
                   CASE WHEN regexp_matches(f, '[{,]\s*corpus\s*:\s*(null|undefined)\s*[,}]') THEN 'missing'
                        WHEN regexp_matches(f, '[{,]\s*corpus\s*[:,}]') THEN 'set'
                        WHEN regexp_matches(f, '^[A-Za-z0-9_]+\(\s*\{[^}]*\.\.\.[A-Za-z_\$]') THEN 'unknown'
                        WHEN regexp_matches(f, '^[A-Za-z0-9_]+\(\s*\{') THEN 'missing'
                        ELSE 'unknown' END
            FROM (SELECT harness, sessionId, tool_use_id, timestamp,
                         unnest(string_split_regex(bash_cmd, 'tools\.')[2:]) AS f
                  FROM calls WHERE tool_name = 'exec' AND regexp_matches(coalesce(bash_cmd, ''), '$site'))
            WHERE regexp_matches(f, '^[A-Za-z0-9_]+\(')
        ),
        k AS (
            SELECT ev.*, $kind AS kind, coalesce(m.mid, ev.tool_use_id) AS turn,
                   CASE WHEN ev.harness = 'claude' THEN CASE WHEN m.side THEN 'subagent' ELSE 'main' END
                        WHEN sb.sessionId IS NOT NULL THEN 'subagent' ELSE 'main' END AS origin
            FROM ev
            LEFT JOIN meta m ON ev.harness = 'claude' AND m.sessionId = ev.sessionId AND m.id = ev.tool_use_id
            LEFT JOIN subs sb ON sb.harness = ev.harness AND sb.sessionId = ev.sessionId
        ),
        g AS (SELECT harness, sessionId, count(*) AS n FROM k WHERE kind = 'ground' GROUP BY harness, sessionId)"
    echo "## Grounding: hallouminate ground  (harness=$HARNESS)"
    echo
    echo "### Excluded harnesses: no MCP call recorded in scope (insufficient signal)"
    run "$gcte SELECT DISTINCT harness FROM scoped_sessions
         WHERE harness NOT IN (SELECT harness FROM obs) ORDER BY harness;"
    echo
    echo "### Volume and session reach (pct of sessions with tool calls)"
    run "$gcte, t AS (SELECT DISTINCT harness, sessionId FROM tool_uses)
         SELECT s.harness, count(*) AS sessions, count(t.sessionId) AS sessions_with_tools,
                count(g.sessionId) AS sessions_grounding,
                round(count(g.sessionId) * 100.0 / nullif(count(t.sessionId), 0), 1) AS pct_grounding,
                coalesce(sum(g.n), 0) AS ground_calls
         FROM scoped_sessions s
         LEFT JOIN t ON t.harness = s.harness AND t.sessionId = s.sessionId
         LEFT JOIN g ON g.harness = s.harness AND g.sessionId = s.sessionId
         WHERE s.harness IN (SELECT harness FROM obs) GROUP BY s.harness ORDER BY s.harness;"
    echo
    echo "### Origin: main thread or sub-agent (claude sidechain, codex sub-agent rollout)"
    run "$gcte SELECT harness, origin, count(*) AS calls, count(DISTINCT sessionId) AS sessions
         FROM k WHERE kind = 'ground' GROUP BY harness, origin ORDER BY harness, origin;"
    echo
    echo "### Concentration: calls per grounding session"
    run "$gcte
         SELECT harness, CASE WHEN n = 1 THEN '1' WHEN n <= 3 THEN '2-3' WHEN n <= 10 THEN '4-10' ELSE '11+' END AS calls_per_session,
                count(*) AS sessions, sum(n) AS calls
         FROM g GROUP BY harness, calls_per_session ORDER BY harness, min(n);"
    echo
    echo "### Batching: ground turns, calls in turns with 2+ grounds, ground turns followed by another ground turn"
    run "$gcte, turns AS (
             SELECT harness, sessionId, origin, turn, min(timestamp) AS ts,
                    count(*) FILTER (WHERE kind = 'ground') AS ng
             FROM k GROUP BY harness, sessionId, origin, turn),
         seq AS (SELECT *, lead(ng) OVER (PARTITION BY harness, sessionId, origin ORDER BY ts, turn) AS next_ng FROM turns)
         SELECT harness, origin, count(*) FILTER (WHERE ng > 0) AS ground_turns,
                coalesce(sum(ng) FILTER (WHERE ng >= 2), 0) AS calls_in_multi_ground_turns,
                count(*) FILTER (WHERE ng > 0 AND next_ng > 0) AS followed_by_ground_turn
         FROM seq GROUP BY harness, origin HAVING count(*) FILTER (WHERE ng > 0) > 0
         ORDER BY harness, origin;"
    echo
    echo "### Wiki reads after the first ground turn (read_markdown, or a file read under a hit directory or .hallouminate/wiki)"
    echo "A read in the same turn or exec as the first ground has no known order, so it counts only in read_in_first_ground_turn."
    run "$gcte, fg AS (SELECT harness, sessionId, min(timestamp) AS t0, arg_min(turn, timestamp) AS turn0
                FROM k WHERE kind = 'ground' GROUP BY harness, sessionId),
         hits AS (
             SELECT DISTINCT harness, sessionId, regexp_replace(p, '/[^/]+\$', '') AS dir
             FROM (SELECT k.harness, k.sessionId,
                          unnest(list_concat(
                              regexp_extract_all(tr.content, '(?:^|[^A-Za-z0-9_./-])(/[^\\s\"\\\\]+\.md)', 1),
                              regexp_extract_all(tr.content, '\"(/[^\"\\\\]+\.md)\"', 1))) AS p
                   FROM k JOIN tool_results tr
                     ON tr.harness = k.harness AND tr.sessionId = k.sessionId AND tr.tool_use_id = k.tool_use_id
                   WHERE k.kind = 'ground')
             WHERE regexp_replace(p, '/[^/]+\$', '') <> ''),
         reads AS (
             SELECT r.harness, r.sessionId, r.kind, r.turn = fg.turn0 AS same_turn
             FROM k r JOIN fg ON fg.harness = r.harness AND fg.sessionId = r.sessionId
                             AND (r.timestamp >= fg.t0 OR r.turn = fg.turn0)
             WHERE r.kind = 'read_markdown'
                OR (r.kind = 'file_read' AND (r.txt LIKE '%.hallouminate/wiki/%'
                    OR EXISTS (SELECT 1 FROM hits h WHERE h.harness = r.harness AND h.sessionId = r.sessionId
                               AND (contains(r.txt, '\"' || h.dir || '/') OR contains(r.txt, '''' || h.dir || '/')))))),
         rs AS (SELECT harness, sessionId,
                       bool_or(NOT same_turn AND kind = 'file_read') AS via_file,
                       bool_or(NOT same_turn AND kind = 'read_markdown') AS via_md,
                       bool_or(same_turn) AS same
                FROM reads GROUP BY harness, sessionId)
         SELECT fg.harness, count(*) AS grounding_sessions,
                count(*) FILTER (WHERE rs.via_file OR rs.via_md) AS read_wiki_after,
                count(*) FILTER (WHERE rs.via_file) AS via_file_read,
                count(*) FILTER (WHERE rs.via_md) AS via_read_markdown,
                count(*) FILTER (WHERE rs.same) AS read_in_first_ground_turn
         FROM fg LEFT JOIN rs ON rs.harness = fg.harness AND rs.sessionId = fg.sessionId
         GROUP BY fg.harness ORDER BY fg.harness;"
    echo
    echo "### Output tuning: calls that set result caps, and the corpus argument (unknown = dynamic argument)"
    run "$gcte SELECT harness, origin, count(*) AS calls,
               count(*) FILTER (WHERE set_top) AS set_top_files,
               count(*) FILTER (WHERE set_snip) AS set_snippet_chars,
               count(*) FILTER (WHERE snip <= 1) AS snippet_chars_le_1,
               count(*) FILTER (WHERE corpus_arg = 'missing') AS no_corpus,
               count(*) FILTER (WHERE corpus_arg = 'unknown') AS corpus_unknown
        FROM k WHERE kind = 'ground' GROUP BY harness, origin ORDER BY harness, origin;"
    echo
    echo "### Order against the first edit in the session"
    run "$gcte, s AS (SELECT harness, min(timestamp) FILTER (WHERE kind = 'ground') AS fg,
                min(timestamp) FILTER (WHERE kind = 'edit') AS fe
             FROM k GROUP BY harness, sessionId)
         SELECT harness, count(*) FILTER (WHERE fg < fe) AS ground_before_edit,
                count(*) FILTER (WHERE fg = fe) AS same_call,
                count(*) FILTER (WHERE fg > fe) AS ground_after_edit,
                count(*) FILTER (WHERE fg IS NOT NULL AND fe IS NULL) AS ground_no_edit,
                count(*) FILTER (WHERE fg IS NULL AND fe IS NOT NULL) AS edit_no_ground
         FROM s GROUP BY harness ORDER BY harness;"
    echo
    echo "### Recurring ground errors (direct calls only)"
    run "$gcte SELECT k.harness, substr(regexp_replace(tr.content, '/home/[^ ]*', '<path>', 'g'), 1, 140) AS error, count(*) AS occ
         FROM k JOIN tool_results tr ON tr.harness = k.harness AND tr.sessionId = k.sessionId AND tr.tool_use_id = k.tool_use_id
         WHERE k.kind = 'ground' AND NOT k.nested AND tr.is_error = 'true'
         GROUP BY ALL ORDER BY occ DESC LIMIT 10;"
    echo
    echo "Limits: a nested code-mode count is of static call sites, so the codex count is an estimate."
    echo "It overcounts a call site that never runs and undercounts a call site in a loop."
    echo "Codex logs each runtime MCP call as an McpToolCall item with a status; the package does not normalize them yet (skillz-that-grillz#794)."
    echo "Until then, nested calls have no per-call result or error here."
    echo "Each direct omp call is its own turn, so omp batching is not detected."
    echo "A codex sub-agent is its own session; a claude sub-agent shares its parent session."
    echo "Tool results are truncated to 500 chars: counts describe habits, not result quality. <5 calls = insufficient signal."
}

case "$DOMAIN" in
    tool-usage)           d_tool_usage ;;
    error-forensics)      d_error_forensics ;;
    fix-recommendations)  d_fix_recommendations ;;
    permission-friction)  d_permission_friction ;;
    mcp-health)           d_mcp_health ;;
    token-economics)      d_token_economics ;;
    grounding)            d_grounding ;;
    all)
        d_tool_usage; echo
        d_error_forensics; echo
        d_fix_recommendations; echo
        d_permission_friction; echo
        d_mcp_health; echo
        d_token_economics; echo
        d_grounding
        ;;
    *) echo "Unknown domain: $DOMAIN" >&2; usage ;;
esac
