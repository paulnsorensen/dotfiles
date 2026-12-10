-- Unbatched read metric: one row per Claude tool turn (one assistant message.id
-- with tool calls). value is 1.0 when the turn sends exactly one call, every
-- call in it is tilth_read or tilth_search, and the previous tool turn of its
-- context was read-only too. Otherwise value is 0.0. The field gate averages
-- value per session, so a lower mean means fewer unbatched read turns.
-- The previous turn comes from the parentUuid chain, so parallel sub-agent
-- contexts inside one session do not mix. The chain stops at a compaction
-- boundary, so the first tool turn after a compaction has no previous turn.
-- Every key includes sessionId, because a branched session copies message ids
-- and uuids from its source session. Each session keeps its full turn history.
-- A walk stops at the first tool turn or at the chain root. It never takes
-- more steps than its session has rows, because an acyclic chain visits each
-- row at most once. So no valid chain is cut, and a malformed cyclic chain
-- still ends. A turn on a cyclic chain with no tool turn has no previous turn.
-- Codex logs carry no per-turn call grouping, so only Claude rows get a value.
-- The query has no semicolon so a gate file can embed it as its targeted_query.
WITH RECURSIVE
asst AS (
    SELECT r.uuid, r.parentUuid, r.sessionId, r.message,
           json_extract_string(r.message, '$.id') AS mid,
           try_cast(r.timestamp AS TIMESTAMPTZ) AS ts
    FROM raw_entries r
    WHERE r.harness = 'claude' AND r.type = 'assistant' AND r.uuid IS NOT NULL
      AND json_extract_string(r.message, '$.id') IS NOT NULL
),
calls AS (
    SELECT a.sessionId, a.mid, json_extract_string(b, '$.id') AS tool_use_id,
           regexp_replace(lower(json_extract_string(b, '$.name')), '^mcp__tilth__', '') AS tool
    FROM asst a, unnest(json_extract(a.message, '$.content[*]')) AS u(b)
    WHERE json_type(json_extract(a.message, '$.content')) = 'ARRAY'
      AND json_extract_string(b, '$.type') = 'tool_use'
),
turn AS (
    SELECT sessionId, mid, count(DISTINCT tool_use_id) AS calls,
           bool_and(tool IN ('tilth_read', 'tilth_search')) AS read_only
    FROM calls GROUP BY sessionId, mid
),
head AS (
    SELECT a.sessionId, a.mid, min(a.ts) AS ts,
           arg_min(a.parentUuid, a.ts) AS parent
    FROM asst a JOIN turn t USING (sessionId, mid) GROUP BY a.sessionId, a.mid
),
node AS (
    SELECT r.sessionId, r.uuid, any_value(r.parentUuid) AS parent,
           any_value(json_extract_string(r.message, '$.id')) FILTER (WHERE r.type = 'assistant') AS mid
    FROM raw_entries r WHERE r.harness = 'claude' AND r.uuid IS NOT NULL GROUP BY r.sessionId, r.uuid
),
size AS (
    SELECT sessionId, count(*) AS nodes FROM node GROUP BY sessionId
),
walk AS (
    SELECT h.sessionId, h.mid AS start_mid, h.parent AS at, 0 AS depth, s.nodes AS max_depth
    FROM head h JOIN size s USING (sessionId) WHERE h.parent IS NOT NULL
    UNION ALL
    SELECT w.sessionId, w.start_mid, n.parent, w.depth + 1, w.max_depth
    FROM walk w JOIN node n ON n.sessionId = w.sessionId AND n.uuid = w.at
    WHERE w.depth < w.max_depth AND n.parent IS NOT NULL
      AND NOT (n.mid IS NOT NULL AND n.mid <> w.start_mid
               AND EXISTS (SELECT 1 FROM turn t WHERE t.sessionId = w.sessionId AND t.mid = n.mid))
),
prev AS (
    SELECT w.sessionId, w.start_mid AS mid, arg_min(n.mid, w.depth) AS prev_mid
    FROM walk w
    JOIN node n ON n.sessionId = w.sessionId AND n.uuid = w.at
    JOIN turn t ON t.sessionId = w.sessionId AND t.mid = n.mid
    WHERE n.mid <> w.start_mid
    GROUP BY w.sessionId, w.start_mid
)
SELECT 'claude' AS harness, h.sessionId, h.ts, t.calls, t.read_only,
       CASE WHEN t.read_only AND t.calls = 1 AND coalesce(p.read_only, false) THEN 1.0 ELSE 0.0 END AS value
FROM head h
JOIN turn t USING (sessionId, mid)
LEFT JOIN prev pv USING (sessionId, mid)
LEFT JOIN turn p ON p.sessionId = pv.sessionId AND p.mid = pv.prev_mid
