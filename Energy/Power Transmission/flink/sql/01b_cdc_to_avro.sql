-- =============================================================================
-- v2_multisource / 01b_cdc_to_avro.sql
-- DEPLOYED AND VERIFIED on Confluent Cloud (env-2k6yzm, compute pool
-- lfcp-1253zmz) - converts the 3 raw Debezium CDC topics (plain, schemaless
-- JSON - see 01_source_tables.sql's header for why) into clean, watermarked
-- topics that carry ONLY the "after" (current) state of each row - no
-- Debezium envelope (op/source/ts_ms) in the output. Confirmed end-to-end:
-- scada_alarms_clean (17,491 msgs), protection_events_clean (81 msgs),
-- plant_alarms_clean (148 msgs), each with a real Avro schema auto-registered
-- in Schema Registry (Flink's default sink format - no explicit
-- 'value.format' needed on the target tables).
--
-- Pattern (per reference "iot_enriched_data" query): bind the source table
-- with 'value.format' = 'raw' (a single `val` column holding the whole Kafka
-- message as text), then use JSON_VALUE(CAST(val AS VARCHAR), ...) to pull
-- each field out of the real envelope shape captured from the live connector:
--   {"op":"i", ..., "after": {"origin":{"value":"STN_A1", ...}, ...}}
-- i.e. every business field lives at JSON path $.after.<field>.value.
--
-- WHERE op = 'i' keeps only inserts (this schema is insert-only, but this is
-- a free correctness guard against any future update/delete CDC events).
--
-- Gotcha hit and fixed during deployment: `parameter` is a reserved keyword
-- in Flink SQL - the plant table's column (and every reference to it) must
-- be backtick-quoted as `` `parameter` ``, or CREATE TABLE fails with
-- "SQL parse failed. Encountered 'parameter'...".
-- =============================================================================

-- =============================================================================
-- SCADA:  cdc.alarms.scada_switching_alarms  ->  scada_alarms_clean
-- =============================================================================

-- WHAT: declares the raw CDC topic as a table with exactly one column, `val`,
-- holding each Kafka message's entire value as a single string. Confluent
-- Cloud Flink can't parse this topic's JSON directly (no registered schema),
-- so 'value.format' = 'raw' is the only format it accepts here - everything
-- downstream is manual string/JSON parsing.
--
-- EXAMPLE: a Cassandra INSERT into scada_switching_alarms for origin=STN_A1
-- produces a message on this topic whose `val` looks like:
--   {"op":"i","ts_ms":1790237313965,
--    "after":{"origin":{"value":"STN_A1","deletion_ts":null,"set":true},
--             "event_ts":{"value":1790237303168,...}, ...}}
-- `val` is that entire string, unparsed.
CREATE TABLE IF NOT EXISTS `cdc.alarms.scada_switching_alarms` (
    val STRING
)
WITH (
    'value.format' = 'raw',
    'scan.startup.mode' = 'earliest-offset'
);

-- WHAT: declares the shape of the CLEAN output topic - one flat, typed column
-- per business field, no envelope. Creating this table also creates the
-- underlying Kafka topic (scada_alarms_clean) and, on first write, registers
-- its Avro schema in Schema Registry. Nothing is in it until the INSERT below
-- runs - this statement is schema-only.
CREATE TABLE IF NOT EXISTS scada_alarms_clean (
    alarm_id                STRING,
    event_ts                TIMESTAMP_LTZ(3),
    origin                  STRING,
    `key`                   STRING,
    description             STRING,
    event                   STRING,
    `value`                 STRING,
    aor_group               INT,
    plant_type              STRING,
    voltage_level           STRING,
    device_type             STRING,
    equipment_tag           STRING,
    circuit_id              STRING,
    protection_ansi_code    STRING,
    iec61850_logical_node   STRING,
    quality_flag            STRING,
    measured_value          DOUBLE,
    engineering_unit        STRING,
    setpoint_threshold      DOUBLE,
    alarm_state             STRING,
    sequence_number         BIGINT,
    WATERMARK FOR event_ts AS event_ts - INTERVAL '30' SECONDS
);

-- WHAT: the actual extraction. For every row, casts `val` to text, then uses
-- JSON_VALUE(text, '$.after.<field>.value') to pull each business field out
-- of the envelope, casting numeric/boolean fields to their real type
-- (JSON_VALUE always returns STRING). event_ts is special-cased: it arrives
-- as an epoch-millis integer, so it's cast to BIGINT then converted with
-- TO_TIMESTAMP_LTZ(..., 3) (3 = milliseconds) into a real timestamp, which is
-- what the table's WATERMARK is defined on. The inner query also extracts
-- $.op so the outer WHERE can drop anything that isn't an insert.
--
-- EXAMPLE: given the `val` string shown above, this produces one output row:
--   alarm_id='ceec6ae2-...', event_ts=2026-09-24 07:35:03.168, origin='STN_A1',
--   key='CDC_TEST_000005', description='...', event='CDC_TEST_EVENT',
--   value='Test', aor_group=1, ..., alarm_state='UNACK', sequence_number=5
-- i.e. exactly the flat row scada_alarms_clean's schema describes - no
-- "after"/"value"/"deletion_ts" wrapper left anywhere.
INSERT INTO scada_alarms_clean
SELECT
    alarm_id, event_ts, origin, `key`, description, event, `value`, aor_group,
    plant_type, voltage_level, device_type, equipment_tag, circuit_id,
    protection_ansi_code, iec61850_logical_node, quality_flag, measured_value,
    engineering_unit, setpoint_threshold, alarm_state, sequence_number
FROM (
    SELECT
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.alarm_id.value')                              AS alarm_id,
        TO_TIMESTAMP_LTZ(CAST(JSON_VALUE(CAST(val AS VARCHAR), '$.after.event_ts.value') AS BIGINT), 3) AS event_ts,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.origin.value')                                AS origin,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.key.value')                                   AS `key`,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.description.value')                          AS description,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.event.value')                                AS event,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.value.value')                                AS `value`,
        CAST(JSON_VALUE(CAST(val AS VARCHAR), '$.after.aor_group.value') AS INT)                AS aor_group,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.plant_type.value')                           AS plant_type,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.voltage_level.value')                        AS voltage_level,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.device_type.value')                          AS device_type,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.equipment_tag.value')                        AS equipment_tag,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.circuit_id.value')                           AS circuit_id,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.protection_ansi_code.value')                 AS protection_ansi_code,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.iec61850_logical_node.value')                AS iec61850_logical_node,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.quality_flag.value')                         AS quality_flag,
        CAST(JSON_VALUE(CAST(val AS VARCHAR), '$.after.measured_value.value') AS DOUBLE)        AS measured_value,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.engineering_unit.value')                     AS engineering_unit,
        CAST(JSON_VALUE(CAST(val AS VARCHAR), '$.after.setpoint_threshold.value') AS DOUBLE)    AS setpoint_threshold,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.alarm_state.value')                          AS alarm_state,
        CAST(JSON_VALUE(CAST(val AS VARCHAR), '$.after.sequence_number.value') AS BIGINT)       AS sequence_number,
        JSON_VALUE(CAST(val AS VARCHAR), '$.op')                                                AS op
    FROM `cdc.alarms.scada_switching_alarms`
)
WHERE op = 'i';

-- =============================================================================
-- PROTECTION:  cdc.alarms.protection_fault_events  ->  protection_events_clean
-- =============================================================================

-- WHAT: same raw-passthrough pattern as SCADA, bound to the protection
-- domain's CDC topic instead.
--
-- EXAMPLE: a protection IED fault on line PLANT_HYDRO_3-HUB_C-220KV produces a
-- `val` like:
--   {"op":"i","after":{"line_id":{"value":"PLANT_HYDRO_3-HUB_C-220KV",...},
--    "fault_type":{"value":"LLG",...}, "fault_current_ka":{"value":8.2,...}}}
CREATE TABLE IF NOT EXISTS `cdc.alarms.protection_fault_events` (
    val STRING
)
WITH (
    'value.format' = 'raw',
    'scan.startup.mode' = 'earliest-offset'
);

-- WHAT: schema for the clean protection-events topic - same role as
-- scada_alarms_clean above, just this domain's fields (fault type, phase,
-- current/voltage/distance, relay timings, autoreclose outcome).
CREATE TABLE IF NOT EXISTS protection_events_clean (
    fault_id                       STRING,
    line_id                        STRING,
    event_ts                       TIMESTAMP_LTZ(3),
    origin                         STRING,
    equipment_tag                  STRING,
    protection_function            STRING,
    zone                           STRING,
    fault_type                     STRING,
    faulted_phase                  STRING,
    fault_current_ka               DOUBLE,
    fault_voltage_kv               DOUBLE,
    fault_distance_km              DOUBLE,
    relay_operate_time_ms          DOUBLE,
    breaker_interrupt_time_ms      DOUBLE,
    autoreclose_attempted          BOOLEAN,
    autoreclose_successful         BOOLEAN,
    comtrade_reference             STRING,
    event_source                   STRING,
    WATERMARK FOR event_ts AS event_ts - INTERVAL '15' SECONDS
);

-- WHAT: same JSON_VALUE-per-field extraction as SCADA's INSERT, just against
-- protection's field names. autoreclose_attempted/autoreclose_successful are
-- CAST(... AS BOOLEAN) since JSON_VALUE returns them as the text "true"/
-- "false".
--
-- EXAMPLE: given the `val` string shown above, this produces:
--   line_id='PLANT_HYDRO_3-HUB_C-220KV', fault_type='LLG',
--   fault_current_ka=8.2, protection_function='21 Distance', ...
-- one flat row per fault, in protection_events_clean.
INSERT INTO protection_events_clean
SELECT
    fault_id, line_id, event_ts, origin, equipment_tag, protection_function,
    zone, fault_type, faulted_phase, fault_current_ka, fault_voltage_kv,
    fault_distance_km, relay_operate_time_ms, breaker_interrupt_time_ms,
    autoreclose_attempted, autoreclose_successful, comtrade_reference, event_source
FROM (
    SELECT
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.fault_id.value')              AS fault_id,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.line_id.value')               AS line_id,
        TO_TIMESTAMP_LTZ(CAST(JSON_VALUE(CAST(val AS VARCHAR), '$.after.event_ts.value') AS BIGINT), 3) AS event_ts,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.origin.value')                AS origin,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.equipment_tag.value')         AS equipment_tag,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.protection_function.value')   AS protection_function,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.zone.value')                  AS zone,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.fault_type.value')            AS fault_type,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.faulted_phase.value')         AS faulted_phase,
        CAST(JSON_VALUE(CAST(val AS VARCHAR), '$.after.fault_current_ka.value') AS DOUBLE) AS fault_current_ka,
        CAST(JSON_VALUE(CAST(val AS VARCHAR), '$.after.fault_voltage_kv.value') AS DOUBLE) AS fault_voltage_kv,
        CAST(JSON_VALUE(CAST(val AS VARCHAR), '$.after.fault_distance_km.value') AS DOUBLE) AS fault_distance_km,
        CAST(JSON_VALUE(CAST(val AS VARCHAR), '$.after.relay_operate_time_ms.value') AS DOUBLE) AS relay_operate_time_ms,
        CAST(JSON_VALUE(CAST(val AS VARCHAR), '$.after.breaker_interrupt_time_ms.value') AS DOUBLE) AS breaker_interrupt_time_ms,
        CAST(JSON_VALUE(CAST(val AS VARCHAR), '$.after.autoreclose_attempted.value') AS BOOLEAN) AS autoreclose_attempted,
        CAST(JSON_VALUE(CAST(val AS VARCHAR), '$.after.autoreclose_successful.value') AS BOOLEAN) AS autoreclose_successful,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.comtrade_reference.value')    AS comtrade_reference,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.event_source.value')         AS event_source,
        JSON_VALUE(CAST(val AS VARCHAR), '$.op')                                AS op
    FROM `cdc.alarms.protection_fault_events`
)
WHERE op = 'i';

-- =============================================================================
-- PLANT:  cdc.alarms.plant_process_alarms  ->  plant_alarms_clean
-- =============================================================================

-- WHAT: same raw-passthrough pattern again, bound to the plant domain's CDC
-- topic.
--
-- EXAMPLE: a DCS process alarm at PLANT_HYDRO_1 hydro station produces a `val` like:
--   {"op":"i","after":{"origin":{"value":"PLANT_HYDRO_1",...},
--    "parameter":{"value":"Tailrace Water Level",...},
--    "event":{"value":"PROCESS_ALARM_H",...}}}
CREATE TABLE IF NOT EXISTS `cdc.alarms.plant_process_alarms` (
    val STRING
)
WITH (
    'value.format' = 'raw',
    'scan.startup.mode' = 'earliest-offset'
);

-- WHAT: schema for the clean plant-alarms topic. `parameter` is a reserved
-- keyword in Flink SQL, so it stays backtick-quoted here and in every query
-- that touches it below - the CREATE TABLE fails to parse without it.
CREATE TABLE IF NOT EXISTS plant_alarms_clean (
    alarm_id            STRING,
    event_ts            TIMESTAMP_LTZ(3),
    origin              STRING,
    unit_id             STRING,
    tag_id              STRING,
    `parameter`         STRING,     -- reserved keyword - must stay backtick-quoted everywhere
    process_value       DOUBLE,
    engineering_unit    STRING,
    limit_type          STRING,
    setpoint            DOUBLE,
    event               STRING,
    unit_load_mw        DOUBLE,
    related_parameter   STRING,
    WATERMARK FOR event_ts AS event_ts - INTERVAL '30' SECONDS
);

-- WHAT: same JSON_VALUE-per-field extraction, plant's field names. Note
-- `$.after.parameter.value` (the JSON path, unaffected by SQL keyword rules)
-- vs `` `parameter` `` (the SQL identifier, which must be quoted).
--
-- EXAMPLE: given the `val` string shown above, this produces:
--   origin='PLANT_HYDRO_1', parameter='Tailrace Water Level', event='PROCESS_ALARM_H',
--   process_value=5.3, ...
-- one flat row per plant alarm, in plant_alarms_clean.
INSERT INTO plant_alarms_clean
SELECT
    alarm_id, event_ts, origin, unit_id, tag_id, `parameter`, process_value,
    engineering_unit, limit_type, setpoint, event, unit_load_mw, related_parameter
FROM (
    SELECT
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.alarm_id.value')             AS alarm_id,
        TO_TIMESTAMP_LTZ(CAST(JSON_VALUE(CAST(val AS VARCHAR), '$.after.event_ts.value') AS BIGINT), 3) AS event_ts,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.origin.value')               AS origin,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.unit_id.value')              AS unit_id,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.tag_id.value')               AS tag_id,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.parameter.value')            AS `parameter`,
        CAST(JSON_VALUE(CAST(val AS VARCHAR), '$.after.process_value.value') AS DOUBLE) AS process_value,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.engineering_unit.value')     AS engineering_unit,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.limit_type.value')           AS limit_type,
        CAST(JSON_VALUE(CAST(val AS VARCHAR), '$.after.setpoint.value') AS DOUBLE) AS setpoint,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.event.value')                AS event,
        CAST(JSON_VALUE(CAST(val AS VARCHAR), '$.after.unit_load_mw.value') AS DOUBLE) AS unit_load_mw,
        JSON_VALUE(CAST(val AS VARCHAR), '$.after.related_parameter.value')    AS related_parameter,
        JSON_VALUE(CAST(val AS VARCHAR), '$.op')                               AS op
    FROM `cdc.alarms.plant_process_alarms`
)
WHERE op = 'i';
