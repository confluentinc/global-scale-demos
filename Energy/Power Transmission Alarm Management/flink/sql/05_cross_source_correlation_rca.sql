-- =============================================================================
-- v2_multisource / 05_cross_source_correlation_rca.sql
-- Runs on the UNIFIED `normalized_alarms` stream, so a single query now
-- correlates across all three domains at once:
--   (a) critical-incident count per Origin (5-min tumble) - same shape as
--       before, but now counts SCADA + PROTECTION + PLANT together.
--   (b) root-cause -> cascade correlation via a time-bounded self-join on
--       `correlation_key` (see the detailed note below on why this is a
--       self-join and not MATCH_RECOGNIZE, despite that being the more
--       obvious tool for the job) - correlation_key is what naturally
--       separates the two RCA patterns the business cares about:
--         correlation_key = circuit_id -> "did a line fault cause this?"
--         correlation_key = origin     -> "did an internal plant problem
--                                          cause this generation loss?"
--       ROOT = the lowest-causal-rank (rank 0) alarm in the cluster;
--       everything within 90s of it and ranked 1-2 is a consequence.
--   (c) cross-domain alarm flood detection (EEMUA 191: >10 alarms / 10 min
--       per Origin), now counting all three domains together.
--   (d) a second, genuinely BASIC MATCH_RECOGNIZE example (fixed two-step
--       pattern, no quantifiers at all) run directly on the single-domain
--       deduplicated_scada_alarms topic (02_deduplication.sql) instead of
--       normalized_alarms - detects two different breakers tripping at the
--       same station within 30 seconds, a real SCADA signature of a
--       possible BUS FAULT. Shown alongside (b)'s self-join to make the
--       point that MATCH_RECOGNIZE itself isn't broken on this platform -
--       only open-ended "consume everything within a window" patterns are.
--
-- Real constraint re-applied from 01b/02/03/04: no explicit key.format/
-- value.format WITH options - 'json-registry' is untested on this platform
-- and risks the same "Unsupported format" failure plain 'json' hit in
-- 01_source_tables.sql. Platform default (Avro + Schema Registry) is what's
-- confirmed working everywhere else in this project, so it's used here too.
-- =============================================================================

-- ---------------- (a) critical incident count per Origin ----------------
-- WHAT: one row per (5-minute window, origin), counting how many CRITICAL
-- alarms fired across all three domains together, which domains contributed
-- (domains_involved), and how many distinct devices/circuits were involved
-- (distinct_correlation_keys) - a station with 1 correlation_key firing 10
-- times looks very different operationally from 10 different correlation
-- keys each firing once.
--
-- EXAMPLE: in one 5-minute window, STN_A2 has a breaker trip (SCADA,
-- correlation_key=circuit A) and a DC supply fail (SCADA, correlation_key=
-- origin STN_A2) both at CRITICAL - this produces:
--   window_start=..., origin='STN_A2', critical_alarm_count=2,
--   domains_involved='SCADA', distinct_correlation_keys=2
-- - confirmed via real decoded output (key: window_start+origin, value: the
-- rest) on the live topic.
--
-- Real constraint: PRIMARY KEY (window_start, origin) columns must lead the
-- table schema in that exact order (same rule DISTRIBUTED BY hit in
-- 02_deduplication.sql) - window_end is pushed after them here instead of
-- sitting between, and the INSERT's SELECT list is reordered to match.
CREATE TABLE IF NOT EXISTS critical_incidents (
    window_start                TIMESTAMP_LTZ(3),
    origin                      STRING,
    window_end                  TIMESTAMP_LTZ(3),
    critical_alarm_count        BIGINT,
    domains_involved            STRING,
    distinct_correlation_keys   BIGINT,
    PRIMARY KEY (window_start, origin) NOT ENFORCED
)
WITH ('changelog.mode' = 'upsert');

INSERT INTO critical_incidents
SELECT window_start, origin, window_end,
       COUNT(*) AS critical_alarm_count,
       LISTAGG(DISTINCT source_domain, ', ') AS domains_involved,
       COUNT(DISTINCT correlation_key) AS distinct_correlation_keys
FROM TABLE(TUMBLE(TABLE normalized_alarms, DESCRIPTOR(event_ts), INTERVAL '5' MINUTES))
WHERE priority = 'CRITICAL'
GROUP BY window_start, window_end, origin;

-- ---------------- (b) cross-domain root-cause correlation ----------------
-- Real constraint - MATCH_RECOGNIZE does not work for this on this platform,
-- after 4 distinct attempts, each failing a different way:
--   1. `ROOT_correlation_key AS correlation_key` in MEASURES duplicated the
--      column PARTITION BY already surfaces automatically - "Columns
--      ambiguously defined". Fixed by dropping that MEASURES line.
--   2. PATTERN (ROOT CASCADE*) - greedy quantifier - was rejected outright:
--      "Greedy quantifiers are not allowed as the last element of a Pattern
--      yet". Tried CASCADE{0,20} (a bounded greedy quantifier) too, hoping
--      the restriction was only about unbounded stars - same rejection
--      either way, bounded or not.
--   3. Switched to the reluctant form Flink's own error message suggests,
--      PATTERN (ROOT CASCADE*?) - this compiles and runs, but reluctant
--      means "match as few as possible", and zero CASCADE rows is always a
--      valid (shortest) match - proven with an engineered test: a ROOT and
--      a CASCADE row 10 seconds apart (well inside the 90s window, correct
--      causal_rank values, same correlation_key) still came back
--      cascade_count=0 every time. Not a data problem - the pattern
--      structurally can never count a cascade.
--   4. The standard CEP idiom for "reluctant-scan-until-boundary"
--      (PATTERN (ROOT CASCADE*? BOUNDARY), BOUNDARY defined as NOT a
--      cascade, AFTER MATCH SKIP TO NEXT ROW so a BOUNDARY row that's
--      itself a new ROOT isn't lost) compiled, ran, and produced some real
--      output initially - but then completely stalled under real backlog
--      volume (zero growth for 90+ seconds while the source kept growing,
--      no error or warning). Likely SKIP TO NEXT ROW's overlapping-match
--      state doesn't scale on this engine at this data volume.
--
-- Replaced with a plain time-bounded self-join instead: a JOIN between
-- root rows (causal_rank = 0) and cascade rows (causal_rank IN (1,2)) on
-- matching correlation_key with the cascade's event_ts inside the 90-second
-- window after the root's - Flink recognizes this as a standard "interval
-- join" (both sides carry a real time attribute from normalized_alarms'
-- watermark), which has none of MATCH_RECOGNIZE's quantifier restrictions.
-- LEFT JOIN + COUNT(cascade.alarm_id) naturally gives cascade_count = 0 for
-- roots with no matching cascade, with no BOUNDARY-anchor trick needed.
--
-- The outer GROUP BY (one group per root) can re-emit an updated
-- cascade_count as more matching cascades arrive within the 90s window, so
-- the sink needs PRIMARY KEY + changelog.mode = 'upsert', keyed on the
-- root's own alarm_id (unique per root row).
--
-- WHAT: one row per root-cause alarm (causal_rank = 0), with a live count of
-- how many consequence alarms (causal_rank 1-2, same correlation_key)
-- followed it within 90 seconds.
--
-- EXAMPLE (verified on the live topic with an engineered test pair - a
-- causal_rank=0 root and a causal_rank=1 cascade, 10 seconds apart, same
-- correlation_key): the query produced
--   correlation_key='TESTCASCADE-002', root_event='TEST_ROOT_EVENT_3',
--   cascade_count=1, last_cascade_ts=<root_event_ts + 10s>
-- - i.e. it correctly found and counted the one real cascade. On real
-- production data (e.g. correlation_key='STN_B1', a DC_SUPPLY_FAIL root) this
-- naturally scales up to cascade_count=4+ when several consequence alarms
-- (breaker trips, protection lockouts, etc.) follow the same root within the
-- window.
CREATE TABLE IF NOT EXISTS correlated_incidents (
    root_alarm_id           STRING,
    correlation_key         STRING,
    root_source_domain      STRING,
    root_origin             STRING,
    root_event              STRING,
    root_sub_type           STRING,
    root_description        STRING,
    root_event_ts           TIMESTAMP_LTZ(3),
    root_recommended_action STRING,
    cascade_count            BIGINT,
    last_cascade_ts          TIMESTAMP_LTZ(3),
    PRIMARY KEY (root_alarm_id) NOT ENFORCED
)
WITH ('changelog.mode' = 'upsert');

INSERT INTO correlated_incidents
SELECT r.alarm_id, r.correlation_key, r.source_domain, r.origin, r.event, r.sub_type,
       r.description, r.event_ts, r.recommended_action,
       COUNT(c.alarm_id) AS cascade_count,
       MAX(c.event_ts)   AS last_cascade_ts
FROM (SELECT * FROM normalized_alarms WHERE causal_rank = 0) AS r
LEFT JOIN (SELECT * FROM normalized_alarms WHERE causal_rank IN (1, 2)) AS c
    ON r.correlation_key = c.correlation_key
   AND c.event_ts BETWEEN r.event_ts AND r.event_ts + INTERVAL '90' SECOND
GROUP BY r.alarm_id, r.correlation_key, r.source_domain, r.origin, r.event, r.sub_type,
         r.description, r.event_ts, r.recommended_action;

-- ---------------- (c) cross-domain alarm flood detection ----------------
-- Real constraint: LISTAGG(DISTINCT ...) failed here with "This function
-- does not support retraction" - isolated by testing the exact same
-- LISTAGG(DISTINCT ...) expression against a TUMBLE window (worked fine,
-- same as critical_incidents above) vs. this HOP (sliding) window (failed
-- every time, HAVING or not). Sliding windows are computed incrementally
-- with overlapping panes, which apparently requires a retraction-capable
-- accumulator internally, and LISTAGG doesn't implement one on this
-- platform. Since the whole point of HOP here is the EEMUA-191 "sliding
-- 10-minute lookback checked every minute" flood definition - downgrading
-- to TUMBLE would lose that - domains_involved is rebuilt from only
-- COUNT/CASE/CONCAT_WS (all retraction-safe, ordinary aggregates) instead:
-- one CASE per known domain checks "did this domain appear at all in the
-- window" via COUNT(CASE WHEN ... THEN 1 END) > 0, and CONCAT_WS skips any
-- NULL branches (domains that didn't appear) automatically.
--
-- WHAT: EEMUA 191's alarm flood definition - a rolling 10-minute lookback,
-- re-evaluated every minute (HOP), flags any origin producing more than 10
-- alarms across all domains in that window. This is the "operator is being
-- overwhelmed" signal, distinct from (a)'s fixed 5-minute critical-only
-- count.
--
-- EXAMPLE: STN_A1 produces 38 alarms (a mix of SCADA and PROTECTION) in one
-- rolling 10-minute window - this produces:
--   window_start=..., origin='STN_A1', alarm_count=38,
--   domains_involved='SCADA, PROTECTION', flood_status='ALARM_FLOOD_DETECTED'
-- - confirmed via real decoded output on the live topic. An origin with only
-- 6 alarms in its window never appears here at all (HAVING COUNT(*) > 10
-- drops it before it reaches the sink).
CREATE TABLE IF NOT EXISTS alarm_flood_alerts (
    window_start TIMESTAMP_LTZ(3), window_end TIMESTAMP_LTZ(3),
    origin STRING, alarm_count BIGINT, domains_involved STRING, flood_status STRING
);

INSERT INTO alarm_flood_alerts
SELECT window_start, window_end, origin, COUNT(*) AS alarm_count,
       CONCAT_WS(', ',
           CASE WHEN COUNT(CASE WHEN source_domain = 'SCADA' THEN 1 END) > 0 THEN 'SCADA' END,
           CASE WHEN COUNT(CASE WHEN source_domain = 'PROTECTION' THEN 1 END) > 0 THEN 'PROTECTION' END,
           CASE WHEN COUNT(CASE WHEN source_domain = 'PLANT' THEN 1 END) > 0 THEN 'PLANT' END
       ) AS domains_involved,
       'ALARM_FLOOD_DETECTED' AS flood_status
FROM TABLE(HOP(TABLE normalized_alarms, DESCRIPTOR(event_ts), INTERVAL '1' MINUTE, INTERVAL '10' MINUTES))
GROUP BY window_start, window_end, origin
HAVING COUNT(*) > 10;

-- ---------------- (d) basic MATCH_RECOGNIZE example: possible bus fault ----------------
-- A genuinely BASIC MATCH_RECOGNIZE query, deliberately kept simple, run
-- directly on deduplicated_scada_alarms (02_deduplication.sql) rather than
-- the unified normalized_alarms stream - a real utility SCADA use case:
-- when TWO DIFFERENT breakers at the SAME station trip within a short
-- window, that's a classic signature of a BUS FAULT or wide-area
-- disturbance (a busbar protection operation trips every breaker connected
-- to that bus at once), not two independent, unrelated equipment failures.
-- Flagging this pattern lets an operator immediately suspect the BUS itself
-- rather than dispatch two separate crews to investigate two "unrelated"
-- breaker trips.
--
-- This intentionally avoids every MATCH_RECOGNIZE pitfall found in (b)
-- above: the pattern is PATTERN (TRIP1 TRIP2) - two REQUIRED,
-- single-occurrence pattern variables with NO quantifier (*, +, ?) on
-- either one. Since there's no quantifier at all, "greedy quantifiers are
-- not allowed as the last element of a pattern" (the error that broke every
-- attempt in (b)) simply doesn't apply here - a fixed, bounded sequence
-- like this is exactly the kind of MATCH_RECOGNIZE query that works cleanly
-- on this platform. Pattern variables are named TRIP1/TRIP2 rather than
-- FIRST/SECOND to avoid any confusion with MATCH_RECOGNIZE's own
-- FIRST()/LAST() navigation functions.
CREATE TABLE IF NOT EXISTS possible_bus_fault_events (
    origin               STRING,
    first_breaker_key    STRING,
    first_equipment_tag  STRING,
    first_trip_ts        TIMESTAMP_LTZ(3),
    second_breaker_key   STRING,
    second_equipment_tag STRING,
    second_trip_ts       TIMESTAMP_LTZ(3)
);

-- WHAT: partitions deduplicated_scada_alarms by origin (station), scans in
-- event_ts order, and looks for two BREAKER_TRIPPED rows on DIFFERENT
-- devices (TRIP2.key <> TRIP1.key) within 30 seconds of each other. A
-- single breaker tripping alone never matches at all - TRIP2 has no
-- candidate row to bind to, so nothing is emitted for it.
--
-- EXAMPLE (verified on the live topic, both with real production data and
-- an engineered test pair):
--   - Real data: HUB_C's two breakers (220KV_BREAKER2 and 33KV_BREAKER3)
--     trip together repeatedly throughout the dataset, e.g.
--       first_breaker_key='00000041' (220KV_BREAKER2) at 16:54:49.408,
--       second_breaker_key='00000042' (33KV_BREAKER3) at 16:55:02.571
--     13 seconds apart, well inside the 30s window - a real recurring
--     multi-breaker coincidence at one station in this demo's data.
--   - Engineered test: two synthetic BREAKER_TRIPPED rows inserted 8 seconds
--     apart on the same test origin, different keys, produced exactly one
--     matching output row with both breakers' keys/tags/timestamps -
--     confirming the pattern mechanically works, not just that real data
--     happens to contain matches.
INSERT INTO possible_bus_fault_events
SELECT *
FROM deduplicated_scada_alarms
MATCH_RECOGNIZE (
    PARTITION BY origin
    ORDER BY event_ts
    MEASURES
        TRIP1.`key`         AS first_breaker_key,
        TRIP1.equipment_tag AS first_equipment_tag,
        TRIP1.event_ts      AS first_trip_ts,
        TRIP2.`key`         AS second_breaker_key,
        TRIP2.equipment_tag AS second_equipment_tag,
        TRIP2.event_ts      AS second_trip_ts
    ONE ROW PER MATCH
    AFTER MATCH SKIP PAST LAST ROW
    PATTERN (TRIP1 TRIP2)
    WITHIN INTERVAL '30' SECONDS
    DEFINE
        TRIP1 AS TRIP1.event = 'BREAKER_TRIPPED',
        TRIP2 AS TRIP2.event = 'BREAKER_TRIPPED' AND TRIP2.`key` <> TRIP1.`key`
) AS bus_fault_pattern;
