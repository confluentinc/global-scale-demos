-- =============================================================================
-- v2_multisource / 02_deduplication.sql
-- DEPLOYED AND VERIFIED on Confluent Cloud (env-2k6yzm, compute pool
-- lfcp-1253zmz). Per-domain windowed deduplication: collapse chattering
-- events into one representative row per (window, dedup key), keeping a
-- true occurrence count. Each domain gets its OWN window length and dedup
-- key, because "chatter" means something different in each system:
--
--   SCADA (1 min / origin+key):        a flapping analog point or bouncing
--                                       contact re-reports the same device.
--   PROTECTION (2 sec / line_id):      the SAME physical fault is often
--                                       declared by more than one protection
--                                       function on the same circuit within
--                                       milliseconds (e.g. Zone-1 distance
--                                       AND overcurrent both pick up) - these
--                                       are not independent faults.
--   PLANT (2 min / origin+tag_id):     a DCS tag hunting/oscillating across
--                                       its H/RTN threshold repeats far more
--                                       slowly than an electrical transient.
--
-- Sources are the deployed, verified CDC-extraction tables from
-- 01b_cdc_to_avro.sql (scada_alarms_clean / protection_events_clean /
-- plant_alarms_clean) - NOT the envelope-based raw_* tables from
-- 01_source_tables.sql, which use the 'json' format Confluent Cloud Flink
-- doesn't support (see that file's header).
--
-- Real constraints hit and fixed while deploying this file:
--
-- 1. `parameter` is a reserved keyword in Flink SQL - stays backtick-quoted
--    everywhere in the PLANT section.
-- 2. `DISTRIBUTED BY` requires the bucketing column(s) to be the FIRST
--    column(s) in the table - none of ours are, so it's dropped entirely
--    (it's a bucketing hint, not required for correctness).
-- 3. The classic "Window Deduplication" pattern (ROW_NUMBER() OVER
--    (PARTITION BY window_start, window_end, key ORDER BY window_time))
--    consistently failed on this environment with "the window can only be
--    ordered by a single time column" regardless of what the ORDER BY
--    referenced (event_ts, window_time, a named WINDOW - all rejected the
--    same way), and mixing ROW_NUMBER()/COUNT(*) as two OVER(...) clauses in
--    one SELECT separately failed with "all aggregates must be computed on
--    the same window". Rather than keep fighting the windowed-ROW_NUMBER
--    pattern, this uses a plain GROUP BY with FIRST_VALUE/MIN/COUNT
--    aggregates instead - simpler, and avoids both issues entirely.
--    FIRST_VALUE without an explicit ordering returns Flink's own
--    first-encountered value per group, so "which representative row"
--    survives is not guaranteed to be the earliest by event_ts - the same
--    honest caveat as any windowed-ROW_NUMBER tie-break would have had.
--    occurrence_count is exact either way.
-- 4. Each output table declares its own WATERMARK FOR event_ts, even though
--    event_ts here is just a plain MIN(event_ts) aggregate value, not a
--    value naturally tied to the source watermark. This isn't optional
--    polish - 03_rules_table_and_rationalization.sql's temporal join
--    (FOR SYSTEM_TIME AS OF d.event_ts) requires its left-hand table's join
--    column to be a genuine time attribute, and failed with "Temporal table
--    join currently only supports 'FOR SYSTEM_TIME AS OF' left table's time
--    attribute field" before this was added.
-- =============================================================================

-- ---------------- SCADA ----------------

-- WHAT: schema for the deduplicated SCADA output - one row per (1-minute
-- window, origin, key), plus occurrence_count so "how much did this point
-- chatter" is never lost even though only one row survives per window.
CREATE TABLE IF NOT EXISTS deduplicated_scada_alarms (
    window_start TIMESTAMP_LTZ(3), window_end TIMESTAMP_LTZ(3),
    alarm_id STRING, event_ts TIMESTAMP_LTZ(3), origin STRING, `key` STRING,
    description STRING, event STRING, `value` STRING, aor_group INT,
    plant_type STRING, voltage_level STRING, device_type STRING, equipment_tag STRING,
    circuit_id STRING, quality_flag STRING, measured_value DOUBLE, engineering_unit STRING,
    setpoint_threshold DOUBLE, occurrence_count BIGINT,
    WATERMARK FOR event_ts AS event_ts - INTERVAL '15' SECONDS
);

-- WHAT: buckets scada_alarms_clean into 1-minute tumbling windows via
-- TABLE(TUMBLE(...)), then GROUP BY (window_start, window_end, origin, key)
-- - i.e. one group per device per minute. FIRST_VALUE(col) picks that
-- group's representative value for every non-key column, MIN(event_ts) keeps
-- the earliest timestamp seen, and COUNT(*) is the true chatter count.
--
-- EXAMPLE: device STN_A1/00000017 chatters 3 times in one minute -
--   09:00:03  event=BREAKER_TRIPPED  value=Trip
--   09:00:04  event=BREAKER_TRIPPED  value=Trip
--   09:00:05  event=BREAKER_TRIPPED  value=Trip
-- all 3 fall in the same (window, origin, key) group, so this query emits
-- exactly ONE output row for that group:
--   window_start=09:00:00, window_end=09:01:00, origin=STN_A1, key=00000017,
--   event=BREAKER_TRIPPED, event_ts=09:00:03 (the MIN), occurrence_count=3
-- Three chattering input rows became one output row with a count - that's
-- the whole point of this stage.
INSERT INTO deduplicated_scada_alarms
SELECT
    window_start, window_end,
    FIRST_VALUE(alarm_id)             AS alarm_id,
    MIN(event_ts)                     AS event_ts,
    origin, `key`,
    FIRST_VALUE(description)          AS description,
    FIRST_VALUE(event)                AS event,
    FIRST_VALUE(`value`)              AS `value`,
    FIRST_VALUE(aor_group)            AS aor_group,
    FIRST_VALUE(plant_type)           AS plant_type,
    FIRST_VALUE(voltage_level)        AS voltage_level,
    FIRST_VALUE(device_type)          AS device_type,
    FIRST_VALUE(equipment_tag)        AS equipment_tag,
    FIRST_VALUE(circuit_id)           AS circuit_id,
    FIRST_VALUE(quality_flag)         AS quality_flag,
    FIRST_VALUE(measured_value)       AS measured_value,
    FIRST_VALUE(engineering_unit)     AS engineering_unit,
    FIRST_VALUE(setpoint_threshold)   AS setpoint_threshold,
    COUNT(*)                          AS occurrence_count
FROM TABLE(TUMBLE(TABLE scada_alarms_clean, DESCRIPTOR(event_ts), INTERVAL '1' MINUTE))
GROUP BY window_start, window_end, origin, `key`;

-- ---------------- PROTECTION ----------------

-- WHAT: schema for deduplicated protection events - one row per (2-second
-- window, line_id), since the dedup key here is the CIRCUIT, not a device -
-- multiple protection functions declaring the same physical fault on the
-- same line within milliseconds are the "chatter" being collapsed.
CREATE TABLE IF NOT EXISTS deduplicated_protection_events (
    window_start TIMESTAMP_LTZ(3), window_end TIMESTAMP_LTZ(3),
    fault_id STRING, line_id STRING, event_ts TIMESTAMP_LTZ(3), origin STRING, equipment_tag STRING,
    protection_function STRING, zone STRING, fault_type STRING, faulted_phase STRING,
    fault_current_ka DOUBLE, fault_voltage_kv DOUBLE, fault_distance_km DOUBLE,
    relay_operate_time_ms DOUBLE, breaker_interrupt_time_ms DOUBLE,
    autoreclose_attempted BOOLEAN, autoreclose_successful BOOLEAN,
    comtrade_reference STRING, event_source STRING, occurrence_count BIGINT,
    WATERMARK FOR event_ts AS event_ts - INTERVAL '5' SECONDS
);

-- WHAT: same TUMBLE + GROUP BY + FIRST_VALUE/MIN/COUNT shape as SCADA, but
-- windowed to 2 seconds and grouped by line_id only (no per-device key,
-- since a fault is a property of the circuit).
--
-- EXAMPLE: a fault on STN_B1-STN_B2-33KV is picked up by BOTH the "21
-- Distance" relay and the "50/51 Overcurrent" relay 150ms apart - two
-- separate CDC rows for the same physical event. Both land in the same
-- 2-second window for line_id=STN_B1-STN_B2-33KV, so this query emits one
-- row: whichever protection_function FIRST_VALUE happened to pick, with
-- occurrence_count=2 recording that two functions declared it.
INSERT INTO deduplicated_protection_events
SELECT
    window_start, window_end,
    FIRST_VALUE(fault_id)                    AS fault_id,
    line_id,
    MIN(event_ts)                            AS event_ts,
    FIRST_VALUE(origin)                      AS origin,
    FIRST_VALUE(equipment_tag)               AS equipment_tag,
    FIRST_VALUE(protection_function)         AS protection_function,
    FIRST_VALUE(zone)                        AS zone,
    FIRST_VALUE(fault_type)                  AS fault_type,
    FIRST_VALUE(faulted_phase)               AS faulted_phase,
    FIRST_VALUE(fault_current_ka)            AS fault_current_ka,
    FIRST_VALUE(fault_voltage_kv)            AS fault_voltage_kv,
    FIRST_VALUE(fault_distance_km)           AS fault_distance_km,
    FIRST_VALUE(relay_operate_time_ms)       AS relay_operate_time_ms,
    FIRST_VALUE(breaker_interrupt_time_ms)   AS breaker_interrupt_time_ms,
    FIRST_VALUE(autoreclose_attempted)       AS autoreclose_attempted,
    FIRST_VALUE(autoreclose_successful)      AS autoreclose_successful,
    FIRST_VALUE(comtrade_reference)          AS comtrade_reference,
    FIRST_VALUE(event_source)                AS event_source,
    COUNT(*)                                 AS occurrence_count
FROM TABLE(TUMBLE(TABLE protection_events_clean, DESCRIPTOR(event_ts), INTERVAL '2' SECONDS))
GROUP BY window_start, window_end, line_id;

-- ---------------- PLANT ----------------

-- WHAT: schema for deduplicated plant alarms - one row per (2-minute window,
-- origin, tag_id), since a DCS tag hunting around its threshold is the
-- "chatter" being collapsed here. `parameter` stays backtick-quoted as a
-- reserved keyword, same as in 01b_cdc_to_avro.sql.
CREATE TABLE IF NOT EXISTS deduplicated_plant_alarms (
    window_start TIMESTAMP_LTZ(3), window_end TIMESTAMP_LTZ(3),
    alarm_id STRING, event_ts TIMESTAMP_LTZ(3), origin STRING, unit_id STRING, tag_id STRING,
    `parameter` STRING, process_value DOUBLE, engineering_unit STRING, limit_type STRING,
    setpoint DOUBLE, event STRING, unit_load_mw DOUBLE, related_parameter STRING, occurrence_count BIGINT,
    WATERMARK FOR event_ts AS event_ts - INTERVAL '30' SECONDS
);

-- WHAT: same TUMBLE + GROUP BY + FIRST_VALUE/MIN/COUNT shape again, windowed
-- to 2 minutes and grouped by (origin, tag_id) - a specific DCS point at a
-- specific station.
--
-- EXAMPLE: PLANT_HYDRO_2/G1's "Generator Stator Winding Temp" tag oscillates
-- across its H limit 4 times in one 2-minute window:
--   PROCESS_ALARM_H, RETURN_TO_NORMAL, PROCESS_ALARM_H, RETURN_TO_NORMAL
-- all 4 land in the same (window, origin, tag_id) group, collapsing to one
-- output row (whichever event FIRST_VALUE picked) with occurrence_count=4 -
-- a clear "this tag is hunting" signal that a naive alarm feed would have
-- shown as 4 separate, noisy alarms.
INSERT INTO deduplicated_plant_alarms
SELECT
    window_start, window_end,
    FIRST_VALUE(alarm_id)             AS alarm_id,
    MIN(event_ts)                     AS event_ts,
    origin,
    FIRST_VALUE(unit_id)              AS unit_id,
    tag_id,
    FIRST_VALUE(`parameter`)          AS `parameter`,
    FIRST_VALUE(process_value)        AS process_value,
    FIRST_VALUE(engineering_unit)     AS engineering_unit,
    FIRST_VALUE(limit_type)           AS limit_type,
    FIRST_VALUE(setpoint)             AS setpoint,
    FIRST_VALUE(event)                AS event,
    FIRST_VALUE(unit_load_mw)         AS unit_load_mw,
    FIRST_VALUE(related_parameter)    AS related_parameter,
    COUNT(*)                          AS occurrence_count
FROM TABLE(TUMBLE(TABLE plant_alarms_clean, DESCRIPTOR(event_ts), INTERVAL '2' MINUTES))
GROUP BY window_start, window_end, origin, tag_id;
