-- =============================================================================
-- v2_multisource / 07_dashboard_analytics.sql
-- Three additional analytical queries whose ONLY purpose is to feed the local
-- dashboard (dashboard/) with metrics that are cheap to join/window in Flink
-- but awkward to compute correctly in a stateless consumer:
--   1. alarm_volume_by_domain      - raw ingestion rate per domain, the
--                                    numerator/denominator for the dashboard's
--                                    "noise reduction" funnel metric.
--   2. incident_duration_metrics   - how long a correlated incident takes to
--                                    finish cascading, per station, per hour -
--                                    an MTTR-style operational KPI.
--   3. circuit_health_leaderboard  - Top-5 correlation_keys (circuits/stations)
--                                    by incident count per hour - the data
--                                    foundation for AI/ML use case #6
--                                    (bad-actor / fleet triage) in README.md.
--
-- Real constraints re-applied from earlier files: no explicit key.format/
-- value.format WITH options (platform default Avro + Schema Registry).
--
-- Two real bugs specific to this file, both found and fixed live:
--
-- 1. Query 1 originally read from raw_scada_alarms / raw_protection_events /
--    raw_plant_process_alarms - the tables declared in
--    01_source_tables.sql, which is documented in its own header as
--    SUPERSEDED (its 'value.format' = 'json' approach doesn't work on
--    Confluent Cloud Flink) and was never actually deployed. Fixed by
--    reading from the real, deployed, verified pre-dedup topics instead:
--    scada_alarms_clean / protection_events_clean / plant_alarms_clean from
--    01b_cdc_to_avro.sql.
--
-- 2. Queries 2 and 3 originally windowed directly over correlated_incidents
--    (05_*.sql) via TUMBLE(..., DESCRIPTOR(root_event_ts), ...). This fails
--    two ways at once: correlated_incidents has no WATERMARK declared on
--    root_event_ts (it's a plain value column there, not a time attribute -
--    TUMBLE requires one), AND correlated_incidents is an UPSERT/changelog
--    table (cascade_count/last_cascade_ts can still update as more cascades
--    arrive within the 90s window) - windowing directly over an
--    upsert-changelog source risks double-counting the same incident every
--    time it updates, the same class of problem 06_ai_rca_narrative.sql hit
--    with AI_COMPLETE and non-determinism.
--
--    Fixed the same way 06 fixed it: a genuinely append-only intermediate
--    table (incident_span below), built with the proven TUMBLE + conditional
--    aggregation pattern (no self-join, no upsert sink) and - critically,
--    following 02_deduplication.sql's precedent #4 - its OWN WATERMARK
--    declared on root_event_ts, which is what lets queries 2 and 3 each run
--    a SECOND TUMBLE window on top of it. This is the same "cascading window
--    aggregation" pattern 02's dedup tables already establish (a windowed
--    aggregate's output re-declares a watermark so something further
--    downstream can window it again).
--
-- 3. incident_span deliberately does NOT keep the first TUMBLE's own
--    window_start/window_end columns - queries 2 and 3 each run a SECOND
--    TUMBLE over incident_span, which produces its OWN window_start/
--    window_end, and having both in scope failed with "Column
--    'window_start' is ambiguous". Only correlation_key/root_origin/
--    root_event_ts/last_cascade_ts survive from the first window.
-- =============================================================================

-- ---------------- 1. Raw ingestion volume per domain (pre-dedup) ----------------
CREATE TABLE IF NOT EXISTS alarm_volume_by_domain (
    window_start   TIMESTAMP_LTZ(3),
    window_end     TIMESTAMP_LTZ(3),
    source_domain  STRING,
    alarm_count    BIGINT
);

-- WHAT: three separate 1-minute TUMBLE counts, one per domain's pre-dedup
-- clean topic (from 01b_cdc_to_avro.sql) - the numerator side of the
-- dashboard's Raw -> Rationalized -> Critical noise-reduction funnel.
--
-- EXAMPLE: if scada_alarms_clean sees 340 messages in one 1-minute window,
-- this emits window_start=..., source_domain='SCADA', alarm_count=340 - the
-- dashboard then compares this against the same window's normalized_alarms
-- and critical_incidents counts (consumed directly, no extra Flink query
-- needed for those two) to show how much noise each stage removed.
INSERT INTO alarm_volume_by_domain
SELECT window_start, window_end, 'SCADA', COUNT(*)
FROM TABLE(TUMBLE(TABLE scada_alarms_clean, DESCRIPTOR(event_ts), INTERVAL '1' MINUTE))
GROUP BY window_start, window_end;

INSERT INTO alarm_volume_by_domain
SELECT window_start, window_end, 'PROTECTION', COUNT(*)
FROM TABLE(TUMBLE(TABLE protection_events_clean, DESCRIPTOR(event_ts), INTERVAL '1' MINUTE))
GROUP BY window_start, window_end;

INSERT INTO alarm_volume_by_domain
SELECT window_start, window_end, 'PLANT', COUNT(*)
FROM TABLE(TUMBLE(TABLE plant_alarms_clean, DESCRIPTOR(event_ts), INTERVAL '1' MINUTE))
GROUP BY window_start, window_end;

-- ---------------- shared append-only incident span (root_ts -> last_cascade_ts) ----------------
-- WHAT: an append-only "how long did this incident take to finish
-- cascading" feed, one row per (2-minute window, correlation_key) with an
-- actual root alarm in it - same TUMBLE + conditional-aggregation shape as
-- 06_ai_rca_narrative.sql's incident_context (no self-join, no upsert sink,
-- so nothing to retract), but this time keeping last_cascade_ts as a real
-- timestamp instead of a description string, specifically so duration can
-- be computed. WATERMARK FOR root_event_ts is what lets queries 2 and 3
-- below run their own TUMBLE on top of this table's output.
CREATE TABLE IF NOT EXISTS incident_span (
    correlation_key   STRING,
    root_origin       STRING,
    root_event_ts     TIMESTAMP_LTZ(3),
    last_cascade_ts   TIMESTAMP_LTZ(3),
    WATERMARK FOR root_event_ts AS root_event_ts - INTERVAL '30' SECONDS
);

-- WHAT: MIN(CASE WHEN causal_rank = 0 ...) picks the root's own event_ts and
-- origin; MAX(CASE WHEN causal_rank IN (1,2) ...) picks the latest cascade's
-- event_ts within the same window - the gap between the two is how long the
-- incident took to finish cascading.
--
-- EXAMPLE: an STN_B1 incident whose root fires at 15:23:06 and whose last
-- matching cascade fires at 15:23:31 (same 2-minute window) produces
-- root_event_ts=15:23:06, last_cascade_ts=15:23:31 - queries 2 and 3 below
-- turn that 25-second gap into the actual MTTR-style metrics.
INSERT INTO incident_span
SELECT correlation_key,
       MAX(CASE WHEN causal_rank = 0 THEN origin END)                AS root_origin,
       MIN(CASE WHEN causal_rank = 0 THEN event_ts END)              AS root_event_ts,
       MAX(CASE WHEN causal_rank IN (1, 2) THEN event_ts END)        AS last_cascade_ts
FROM TABLE(TUMBLE(TABLE normalized_alarms, DESCRIPTOR(event_ts), INTERVAL '2' MINUTES))
WHERE causal_rank IN (0, 1, 2)
GROUP BY window_start, window_end, correlation_key
HAVING MAX(CASE WHEN causal_rank = 0 THEN 1 ELSE 0 END) = 1;

-- ---------------- 2. Incident duration (root -> last cascade) ----------------
CREATE TABLE IF NOT EXISTS incident_duration_metrics (
    window_start          TIMESTAMP_LTZ(3),
    window_end            TIMESTAMP_LTZ(3),
    root_origin           STRING,
    incident_count        BIGINT,
    avg_duration_seconds  DOUBLE,
    max_duration_seconds  DOUBLE
);

-- WHAT: a second TUMBLE (1-hour) on top of incident_span, averaging/maxing
-- the root-to-last-cascade gap per origin - an MTTR-style "how fast do
-- incidents at this station finish cascading" operational KPI.
--
-- EXAMPLE: STN_B1 has 3 incidents in one hour with gaps of 25s, 40s, and 15s -
-- this emits root_origin='STN_B1', incident_count=3, avg_duration_seconds=
-- 26.67, max_duration_seconds=40.0.
INSERT INTO incident_duration_metrics
SELECT window_start, window_end, root_origin,
       COUNT(*) AS incident_count,
       AVG(CAST(TIMESTAMPDIFF(SECOND, root_event_ts, last_cascade_ts) AS DOUBLE)) AS avg_duration_seconds,
       CAST(MAX(TIMESTAMPDIFF(SECOND, root_event_ts, last_cascade_ts)) AS DOUBLE) AS max_duration_seconds
FROM TABLE(TUMBLE(TABLE incident_span, DESCRIPTOR(root_event_ts), INTERVAL '1' HOUR))
WHERE last_cascade_ts IS NOT NULL
GROUP BY window_start, window_end, root_origin;

-- ---------------- 3. Circuit/station health leaderboard (Top-5 per hour) ----------------
CREATE TABLE IF NOT EXISTS circuit_health_leaderboard (
    window_start     TIMESTAMP_LTZ(3),
    window_end       TIMESTAMP_LTZ(3),
    correlation_key  STRING,
    incident_count   BIGINT,
    rank_no          BIGINT
);

-- WHAT: counts incidents per (1-hour window, correlation_key) from the same
-- append-only incident_span table, then ranks them with a plain Top-N
-- ROW_NUMBER() (ordered by a regular aggregate value, incident_count - NOT
-- by a time column, which is the specific pattern that failed repeatedly in
-- 02_deduplication.sql's "Window Deduplication" attempts). Keeps only the
-- top 5 per window - the fleet/bad-actor triage view: which circuits or
-- stations are generating the most correlated incidents.
--
-- EXAMPLE: in one hour, HUB_C has 8 incidents, STN_A1 has 5, STN_B1 has 3 -
-- HUB_C gets rank_no=1, STN_A1 rank_no=2, STN_B1 rank_no=3; a correlation
-- key with only 1 incident that hour and 6+ others ranked above it never
-- appears in this table at all (WHERE rank_no <= 5 drops it).
INSERT INTO circuit_health_leaderboard
SELECT window_start, window_end, correlation_key, incident_count, rank_no
FROM (
    SELECT window_start, window_end, correlation_key, incident_count,
           ROW_NUMBER() OVER (PARTITION BY window_start, window_end ORDER BY incident_count DESC) AS rank_no
    FROM (
        SELECT window_start, window_end, correlation_key, COUNT(*) AS incident_count
        FROM TABLE(TUMBLE(TABLE incident_span, DESCRIPTOR(root_event_ts), INTERVAL '1' HOUR))
        GROUP BY window_start, window_end, correlation_key
    )
)
WHERE rank_no <= 5;
