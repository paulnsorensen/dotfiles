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
# ignored: the tool name pattern covers every harness spelling (claude
# `mcp__plugin_hallouminate_hallouminate__ground`, omp `mcp__hallouminate_ground`).
# A harness counts only when the scoped data holds at least one MCP call for it,
# so a harness whose logs name no MCP calls never reads as "never grounds".
d_grounding() {
    local g="tool_name LIKE '%hallouminate%ground'"
    local obs="harness IN (SELECT harness FROM mcp_calls)"
    echo "## Grounding: hallouminate ground  (harness=$HARNESS; harnesses with recorded MCP calls only)"
    echo
    echo "### Excluded harnesses: no MCP call recorded in scope (insufficient signal)"
    run "SELECT DISTINCT harness FROM scoped_sessions
         WHERE harness NOT IN (SELECT harness FROM mcp_calls) ORDER BY harness;"
    echo
    echo "### Volume and session reach (all scoped sessions, with or without tool calls)"
    run "WITH g AS (SELECT harness, sessionId, count(*) AS n FROM tool_uses WHERE $g AND $obs GROUP BY harness, sessionId)
         SELECT s.harness, count(*) AS sessions,
                count(g.n) AS sessions_grounding,
                round(count(g.n) * 100.0 / count(*), 1) AS pct_grounding,
                coalesce(sum(g.n), 0) AS ground_calls
         FROM scoped_sessions s LEFT JOIN g USING (harness, sessionId)
         WHERE s.$obs GROUP BY s.harness ORDER BY sessions DESC;"
    echo
    echo "### Concentration: calls per grounding session"
    run "WITH g AS (SELECT harness, sessionId, count(*) AS n FROM tool_uses WHERE $g AND $obs $(hf) GROUP BY harness, sessionId)
         SELECT CASE WHEN n = 1 THEN '1' WHEN n <= 3 THEN '2-3' WHEN n <= 10 THEN '4-10' ELSE '11+' END AS calls_per_session,
                count(*) AS sessions, sum(n) AS calls
         FROM g GROUP BY 1 ORDER BY min(n);"
    echo
    echo "### Chaining: ground calls within 60s of the previous ground in the session"
    run "WITH g AS (SELECT try_cast(timestamp AS TIMESTAMP) AS t,
                lag(try_cast(timestamp AS TIMESTAMP)) OVER (PARTITION BY harness, sessionId ORDER BY timestamp) AS pt
             FROM tool_uses WHERE $g AND $obs $(hf))
         SELECT count(*) AS calls,
                count(*) FILTER (WHERE pt IS NOT NULL AND date_diff('second', pt, t) <= 60) AS within_60s
         FROM g;"
    echo
    echo "### Output tuning: calls that set snippet_chars, and calls with no corpus"
    run "SELECT count(*) AS calls,
                count(*) FILTER (WHERE json_extract_string(input, '\$.snippet_chars') IS NOT NULL) AS set_snippet_chars,
                count(*) FILTER (WHERE try_cast(json_extract_string(input, '\$.snippet_chars') AS INTEGER) <= 1) AS snippet_chars_le_1,
                count(*) FILTER (WHERE json_extract_string(input, '\$.corpus') IS NULL) AS no_corpus
         FROM tool_uses WHERE $g AND $obs $(hf);"
    echo
    echo "### Next tool after a ground call (top 8)"
    run "WITH t AS (SELECT tool_name, lead(tool_name) OVER (PARTITION BY harness, sessionId ORDER BY timestamp) AS nxt
             FROM tool_uses WHERE $obs $(hf))
         SELECT regexp_replace(nxt, '^mcp__(plugin_)?', '') AS next_tool, count(*) AS n
         FROM t WHERE $g GROUP BY 1 ORDER BY n DESC LIMIT 8;"
    echo
    echo "### Order against the first edit in the session"
    run "WITH s AS (SELECT min(timestamp) FILTER (WHERE $g) AS fg,
                min(timestamp) FILTER (WHERE tool_name LIKE '%tilth_write' OR tool_name IN ('Edit', 'Write')) AS fe
             FROM tool_uses WHERE $obs $(hf) GROUP BY harness, sessionId)
         SELECT count(*) FILTER (WHERE fg < fe) AS ground_before_edit,
                count(*) FILTER (WHERE fg > fe) AS ground_after_edit,
                count(*) FILTER (WHERE fg IS NOT NULL AND fe IS NULL) AS ground_no_edit,
                count(*) FILTER (WHERE fg IS NULL AND fe IS NOT NULL) AS edit_no_ground
         FROM s;"
    echo
    echo "### Recurring ground errors"
    run "SELECT substr(regexp_replace(tr.content, '/home/[^ ]*', '<path>', 'g'), 1, 140) AS error, count(*) AS occ
         FROM tool_uses tu JOIN tool_results tr ON tu.harness = tr.harness AND tu.sessionId = tr.sessionId AND tu.tool_use_id = tr.tool_use_id
         WHERE tu.$g AND tu.$obs AND tr.is_error = 'true' $(hf tu.)
         GROUP BY error ORDER BY occ DESC LIMIT 10;"
    echo
    echo "Counts describe habits, not result quality: tool results are truncated to 500 chars. <5 calls = insufficient signal."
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
