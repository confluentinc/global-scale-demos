-- =============================================================================
-- v2_multisource / 03_rules_table_and_rationalization.sql
-- One shared alarm_classification_rules table, keyed by
-- (source_domain, event, sub_type) where sub_type is domain-specific:
--   SCADA      -> device_type            (Breaker, Transformer, Bus, ...)
--   PROTECTION -> protection_function     (21 Distance, 87L Line Differential, ...)
--   PLANT      -> parameter               (Turbine Bearing Vibration, ...) or
--                                          "UNIT" for UNIT_TRIP/RUNBACK_INITIATED
--
-- causal_rank (0/1/2) is what the cross-source correlation query in 05_*.sql
-- uses to pick the root cause out of a cluster of alarms - see
-- producer/reference_data.py's module docstring for the full rationale.
--
-- Sources are the deployed, verified dedup tables from 02_deduplication.sql
-- (deduplicated_scada_alarms / deduplicated_protection_events /
-- deduplicated_plant_alarms).
--
-- Real constraints already known from 01b/02 and re-applied here:
-- `parameter` is a reserved keyword (backtick-quoted in the PLANT section),
-- and no explicit key.format/value.format WITH options (platform default
-- resolves to Avro + Schema Registry, confirmed working end-to-end already).
--
-- One new constraint hit and fixed here: "Temporal table's primary key
-- [source_domain,event,sub_type] must be included in the equivalence
-- condition of temporal join" - the rules table's PK has 3 columns, and
-- Flink requires ALL THREE to appear as real `left_col = right_col` equality
-- conditions in the JOIN ... ON clause. A literal like
-- `r.source_domain = 'SCADA'` does NOT count, even though it's logically
-- equivalent - Flink's temporal-join validator only recognizes column-to-
-- column equalities. Fixed by wrapping each dedup table in a subquery that
-- projects the domain (and, for PROTECTION, the event) as a literal column,
-- so every PK column has a real column to equi-join against.
--
-- Another real constraint: without an explicit 'scan.startup.mode' =
-- 'earliest-offset' on alarm_classification_rules, both a plain SELECT
-- against it and a temporal join silently returned zero rows - the seed
-- INSERT had genuinely landed on the topic (confirmed directly via Kafka
-- partition offsets), but reads defaulted to starting from "latest" and
-- never saw the historical seed data. No error anywhere, just silence -
-- the same class of "quiet failure" seen with the Protobuf converter
-- experiment earlier in this project.
--
-- The temporal join (FOR SYSTEM_TIME AS OF) is required, not optional: a
-- plain JOIN against alarm_classification_rules (an upsert/changelog table)
-- was tried as an experiment and FAILED immediately with "Table sink
-- ...rationalized_scada_alarms doesn't support consuming update and delete
-- changes" - Flink models a regular join against a changelog table as a
-- dynamic join that can retract/update rows if the right side ever changes,
-- and the rationalized_* sink tables are plain append-only tables (no
-- PRIMARY KEY) that can't consume retractions. The temporal join avoids this
-- because it's a point-in-time snapshot lookup, which is always append-only
-- on the output side - exactly what we want since the rules never change
-- during the demo anyway. So: keep FOR SYSTEM_TIME AS OF.
--
-- The earlier "zero rows despite RUNNING/no errors" symptom traced back to
-- TWO separate, unrelated problems, neither of which was the join logic
-- itself - both diagnosed and fixed live:
--
-- 1. The ad-hoc SQL results-polling endpoint used for verification was
--    itself unreliable in that debugging session (proven via a control test
--    - even a trivial SELECT against an unrelated, long-healthy, actively-
--    growing table returned nothing the same way). Switched to verifying
--    via a direct Kafka consumer against the output topics instead.
-- 2. The actual upstream data pipeline had gone silent: the Cassandra
--    generator (producer/generate_to_cassandra.py) is a one-shot script,
--    not a daemon, and had exited hours earlier, so nothing was flowing
--    through CDC any more. Confirmed by checking every stage from the raw
--    CDC topic down: all frozen at the same offsets for 30+ seconds. Even a
--    manually-inserted, perfectly rule-matching test row into
--    deduplicated_scada_alarms produced no rationalized output while the
--    pipeline was frozen, because a temporal join only fires when its
--    left-hand watermark advances, and a still source has a still
--    watermark - not a bug in the join. Restarting the generator
--    (`python3 generate_to_cassandra.py --rate <n>`) immediately unblocked
--    all three rationalized_* topics; a brief high-rate burst (--rate 200)
--    was used once to force a Cassandra commit-log segment to fill and
--    rotate quickly, since CDC only surfaces a completed segment (this
--    segment-rotation behavior was noted earlier in this project too).
--
-- Once real traffic resumed, all three rationalized_* topics were verified
-- with real, correctly-enriched decoded rows (e.g. a SCADA
-- TRANSFORMER_WINDING_TEMP_HIGH row came back with priority=CRITICAL,
-- alarm_class=EQUIPMENT and the matching recommended_action from the seed
-- rule) - confirming the join logic, the watermark, and the PK-equivalence
-- fix were all correct all along.
--
-- Side finding worth revisiting: deduplicated_protection_events and
-- deduplicated_plant_alarms each had all of their (low-volume) data land on
-- only 1 of 6 Kafka partitions, with the other 5 permanently empty. That's
-- harmless for a plain consumer, but for an event-time temporal join it's a
-- latent risk - Flink derives the combined watermark as the MIN across all
-- partitions, so if a demo run ever produces enough distinct keys to spread
-- across more partitions unevenly, an idle partition could stall the join
-- again even with a healthy generator running. Worth setting
-- 'sink.partitioner' = 'round-robin' (or similar) on these two dedup tables
-- if that's ever observed.
-- =============================================================================

-- WHAT: the rule lookup table itself - a small, mostly-static reference
-- table (185 rows) that every alarm gets joined against to learn its
-- priority/class/consequence/causal_rank. PRIMARY KEY + changelog.mode =
-- 'upsert' makes this a proper versioned table, which is what lets the
-- temporal join below (FOR SYSTEM_TIME AS OF) treat it as a point-in-time
-- lookup rather than an ever-growing stream.
CREATE TABLE IF NOT EXISTS alarm_classification_rules (
    source_domain           STRING,   -- SCADA | PROTECTION | PLANT
    event                   STRING,
    sub_type                STRING,
    priority                STRING,   -- CRITICAL | HIGH | MEDIUM | LOW | INFORMATIONAL
    alarm_class             STRING,   -- SAFETY | EQUIPMENT | PROCESS | GRID_STABILITY | COMMUNICATION | OPERATOR_ACTION | SYSTEM
    consequence_category    STRING,   -- SAFETY | GRID_STABILITY | EQUIPMENT_DAMAGE | RELIABILITY | FINANCIAL | NONE
    is_reportable           BOOLEAN,
    causal_rank             INT,      -- 0 = root-cause candidate, 1 = primary consequence, 2 = secondary/downstream
    recommended_action      STRING,
    PRIMARY KEY (source_domain, event, sub_type) NOT ENFORCED
)
WITH ('changelog.mode' = 'upsert', 'scan.startup.mode' = 'earliest-offset');

-- WHAT: loads the 185-row rule set generated from producer/reference_data.py
-- (see flink_sql/_rules_seed_generated.sql - regenerate with
-- `python3 flink_sql/generate_rules_seed.py > flink_sql/_rules_seed_generated.sql`
-- after any change to reference_data.py, then paste its INSERT here).
--
-- EXAMPLE: one seed row -
--   ('SCADA', 'BREAKER_TRIPPED', 'Breaker', 'CRITICAL', 'EQUIPMENT',
--    'RELIABILITY', TRUE, 1, 'Dispatch field crew; confirm protection target...')
-- says: any SCADA BREAKER_TRIPPED event on a Breaker is CRITICAL, class
-- EQUIPMENT, consequence RELIABILITY, causal_rank 1 (a primary consequence,
-- not a root cause), and IS reportable (survives rationalization below).
-- <PASTE THE INSERT FROM flink_sql/_rules_seed_generated.sql HERE>

-- -----------------------------------------------------------------------------
-- Rationalized SCADA stream
-- -----------------------------------------------------------------------------

-- WHAT: schema for the rationalized (rule-enriched + noise-filtered) SCADA
-- stream - the dedup fields plus the 4 columns the rule join adds
-- (priority/alarm_class/consequence_category/causal_rank/recommended_action).
-- device_type carries through from the dedup table (not just used for the
-- rule join condition) because 04_normalize_union.sql needs it as the
-- domain-specific sub_type value - it was missing in an earlier version of
-- this table and broke that file with "Column 'device_type' not found".
CREATE TABLE IF NOT EXISTS rationalized_scada_alarms (
    event_ts TIMESTAMP_LTZ(3), origin STRING, `key` STRING, description STRING, event STRING, `value` STRING,
    device_type STRING, equipment_tag STRING, circuit_id STRING, occurrence_count BIGINT,
    priority STRING, alarm_class STRING, consequence_category STRING, causal_rank INT, recommended_action STRING,
    WATERMARK FOR event_ts AS event_ts - INTERVAL '15' SECONDS
);

-- WHAT: joins each deduplicated SCADA alarm to its rule (matched on
-- source_domain + event + device_type, all 3 as real column-to-column
-- equalities per the constraint above) as of that alarm's own event_ts, then
-- drops anything whose rule says is_reportable = FALSE or priority isn't
-- CRITICAL/HIGH - this is the actual "rationalization" (noise filtering)
-- step. The inner subquery just adds the literal 'SCADA' as a real column
-- (source_domain) so it can be equi-joined against the rule table's PK.
--
-- EXAMPLE: a deduplicated_scada_alarms row with event='BREAKER_TRIPPED',
-- device_type='Breaker' joins the seed row shown above (CRITICAL, TRUE) and
-- survives; a row with event='LOGIC_STARTED' joins a rule with
-- is_reportable=FALSE and is dropped - it never reaches this table at all.
INSERT INTO rationalized_scada_alarms
SELECT d.event_ts, d.origin, d.`key`, d.description, d.event, d.`value`,
       d.device_type, d.equipment_tag, d.circuit_id, d.occurrence_count,
       r.priority, r.alarm_class, r.consequence_category, r.causal_rank, r.recommended_action
FROM (SELECT *, 'SCADA' AS source_domain FROM deduplicated_scada_alarms) AS d
JOIN alarm_classification_rules FOR SYSTEM_TIME AS OF d.event_ts AS r
    ON d.source_domain = r.source_domain AND d.event = r.event AND d.device_type = r.sub_type
WHERE r.is_reportable = TRUE AND r.priority IN ('CRITICAL', 'HIGH');

-- -----------------------------------------------------------------------------
-- Rationalized PROTECTION stream (all 4 rules are CRITICAL/reportable, so
-- this join enriches every deduplicated fault - protection events don't
-- carry the same volume of "noise" that SCADA telemetry does)
-- -----------------------------------------------------------------------------

-- WHAT: schema for the rationalized protection stream. `event` is hardcoded
-- to the literal 'PROTECTION_FAULT_DETECTED' below since every row in this
-- table represents a confirmed fault (see 01b's PROTECTION section).
CREATE TABLE IF NOT EXISTS rationalized_protection_events (
    event_ts TIMESTAMP_LTZ(3), origin STRING, line_id STRING, `event` STRING, sub_type STRING,
    fault_type STRING, faulted_phase STRING, fault_current_ka DOUBLE, fault_distance_km DOUBLE,
    relay_operate_time_ms DOUBLE, autoreclose_attempted BOOLEAN, autoreclose_successful BOOLEAN,
    priority STRING, alarm_class STRING, consequence_category STRING, causal_rank INT, recommended_action STRING,
    WATERMARK FOR event_ts AS event_ts - INTERVAL '5' SECONDS
);

-- WHAT: joins on source_domain + event + protection_function (all 3 as real
-- column equalities, same reasoning as SCADA above - this domain needs BOTH
-- source_domain AND event projected as literal columns since every row here
-- has the same fixed event value), then applies one extra piece of business
-- logic on top of the base rule: if the circuit attempted an autoreclose and
-- it FAILED, the incident is escalated to CRITICAL/GRID_STABILITY regardless
-- of what the base rule says, since a failed reclose means the circuit is
-- still out of service.
--
-- EXAMPLE: a "21 Distance" fault where autoreclose_attempted=TRUE and
-- autoreclose_successful=FALSE gets priority='CRITICAL',
-- alarm_class='GRID_STABILITY' from the CASE branch, overriding whatever the
-- base rule's priority/class were - vs. the same fault with a successful
-- reclose, which just passes the base rule's values through unchanged.
INSERT INTO rationalized_protection_events
SELECT d.event_ts, d.origin, d.line_id, d.event, d.protection_function,
       d.fault_type, d.faulted_phase, d.fault_current_ka, d.fault_distance_km, d.relay_operate_time_ms,
       d.autoreclose_attempted, d.autoreclose_successful,
       -- an attempted-but-failed autoreclose is a grid-stability escalation on top of the base rule
       CASE WHEN d.autoreclose_attempted AND NOT d.autoreclose_successful THEN 'CRITICAL' ELSE r.priority END,
       CASE WHEN d.autoreclose_attempted AND NOT d.autoreclose_successful THEN 'GRID_STABILITY' ELSE r.alarm_class END,
       CASE WHEN d.autoreclose_attempted AND NOT d.autoreclose_successful THEN 'GRID_STABILITY' ELSE r.consequence_category END,
       r.causal_rank, r.recommended_action
FROM (
    SELECT *, 'PROTECTION' AS source_domain, 'PROTECTION_FAULT_DETECTED' AS event
    FROM deduplicated_protection_events
) AS d
JOIN alarm_classification_rules FOR SYSTEM_TIME AS OF d.event_ts AS r
    ON d.source_domain = r.source_domain AND d.event = r.event AND d.protection_function = r.sub_type
WHERE r.is_reportable = TRUE;

-- -----------------------------------------------------------------------------
-- Rationalized PLANT stream
-- -----------------------------------------------------------------------------

-- WHAT: schema for the rationalized plant stream. `parameter` stays
-- backtick-quoted as a reserved keyword, same as everywhere else it appears.
CREATE TABLE IF NOT EXISTS rationalized_plant_alarms (
    event_ts TIMESTAMP_LTZ(3), origin STRING, unit_id STRING, `event` STRING, `parameter` STRING,
    process_value DOUBLE, limit_type STRING, related_parameter STRING, occurrence_count BIGINT,
    priority STRING, alarm_class STRING, consequence_category STRING, causal_rank INT, recommended_action STRING,
    WATERMARK FOR event_ts AS event_ts - INTERVAL '15' SECONDS
);

-- WHAT: joins on source_domain + event + `parameter` (all 3 as real column
-- equalities, same reasoning as SCADA/PROTECTION above), same
-- reportable/priority filter as SCADA.
--
-- EXAMPLE: a deduplicated_plant_alarms row with event='PROCESS_ALARM_HH',
-- parameter='Turbine Bearing Vibration' joins a rule with priority='CRITICAL'
-- (trip-critical parameter) and survives; the same event on a non-trip-
-- critical parameter like 'Main Steam Pressure' joins a rule with
-- priority='HIGH' and also survives (HIGH still passes the filter) - but a
-- 'RETURN_TO_NORMAL' row joins a rule with is_reportable=FALSE and is
-- dropped.
INSERT INTO rationalized_plant_alarms
SELECT d.event_ts, d.origin, d.unit_id, d.event, d.`parameter`,
       d.process_value, d.limit_type, d.related_parameter, d.occurrence_count,
       r.priority, r.alarm_class, r.consequence_category, r.causal_rank, r.recommended_action
FROM (SELECT *, 'PLANT' AS source_domain FROM deduplicated_plant_alarms) AS d
JOIN alarm_classification_rules FOR SYSTEM_TIME AS OF d.event_ts AS r
    ON d.source_domain = r.source_domain AND d.event = r.event AND d.`parameter` = r.sub_type
WHERE r.is_reportable = TRUE AND r.priority IN ('CRITICAL', 'HIGH');
