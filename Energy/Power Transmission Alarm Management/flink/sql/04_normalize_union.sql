-- =============================================================================
-- v2_multisource / 04_normalize_union.sql
-- Project all three rationalized, heterogeneous-schema streams into one
-- common shape and UNION ALL them into `normalized_alarms`. This is the key
-- step that makes cross-source correlation possible: MATCH_RECOGNIZE (05_*)
-- needs one stream with one ordering key, not three streams with three
-- different schemas.
--
-- `correlation_key` is the join key across domains:
--   SCADA      -> circuit_id if the device terminates a modeled line,
--                 otherwise just origin (most station equipment isn't
--                 tied to a specific inter-station circuit)
--   PROTECTION -> line_id (always a circuit)
--   PLANT      -> origin (a plant excursion only correlates with SCADA
--                 events at its OWN station, not with a transmission fault
--                 elsewhere - internal cause vs. external grid cause)
--
-- `detail` carries the domain-specific fields that don't fit the common
-- shape (fault distance/type, process value/limit, etc.) as a string map so
-- the RCA narrative step (06_*.sql) has the full context without needing a
-- wide, mostly-null table.
--
-- Real constraints re-applied here from 01b/02/03: no explicit key.format/
-- value.format WITH options (platform default resolves to Avro + Schema
-- Registry, confirmed working end-to-end already; an untested format like
-- 'json-registry' risks the same "Unsupported format" failure plain 'json'
-- hit in 01_source_tables.sql). DISTRIBUTED BY dropped entirely too -
-- correlation_key isn't the first column, and 02_deduplication.sql already
-- established that Flink requires bucketing column(s) to lead the schema.
--
-- Two more real bugs hit and fixed while deploying this file:
-- 1. `parameter` is a reserved keyword (same as everywhere else in this
--    project) - the PLANT INSERT below failed with "SQL parse failed.
--    Encountered 'parameter'" until it was backtick-quoted.
-- 2. The SCADA INSERT failed with "Column 'device_type' not found" -
--    rationalized_scada_alarms (03_rules_table_and_rationalization.sql)
--    only carried device_type as a JOIN condition, never projected it into
--    the output row, even though it's exactly the sub_type value this file
--    needs for SCADA. Fixed in 03's CREATE TABLE + INSERT (added the column
--    all the way from the dedup table through the rationalization join),
--    which required a live DROP + recreate of that one table.
-- =============================================================================

-- WHAT: the common shape all three domains get projected into. `sub_type`
-- is device_type/protection_function/parameter depending on source_domain,
-- and `detail` (a STRING map) carries whatever domain-specific fields don't
-- fit this common shape - see the 3 INSERTs below for what goes in it per
-- domain.
CREATE TABLE IF NOT EXISTS normalized_alarms (
    source_domain           STRING,
    correlation_key         STRING,
    origin                  STRING,
    alarm_id                STRING,
    event_ts                TIMESTAMP_LTZ(3),
    event                   STRING,
    sub_type                STRING,
    description             STRING,
    priority                STRING,
    alarm_class             STRING,
    consequence_category    STRING,
    causal_rank             INT,
    recommended_action      STRING,
    detail                  MAP<STRING, STRING>,
    WATERMARK FOR event_ts AS event_ts - INTERVAL '15' SECONDS
);

-- WHAT: projects rationalized_scada_alarms into the common shape.
-- correlation_key falls back to origin when a device has no circuit_id
-- (most station equipment isn't tied to a specific inter-station line);
-- device_type becomes sub_type; equipment_tag/value/occurrence_count (the
-- fields that don't fit the common shape) go into detail.
--
-- EXAMPLE: a rationalized_scada_alarms row for a breaker trip at HUB_C on
-- the PLANT_HYDRO_3-HUB_C-220KV line produces:
--   source_domain='SCADA', correlation_key='PLANT_HYDRO_3-HUB_C-220KV',
--   origin='HUB_C', event='BREAKER_TRIPPED', sub_type='Breaker',
--   priority='CRITICAL',
--   detail={'value':'Trip','equipment_tag':'HUB_C_220KV_BREAKER2',
--           'occurrence_count':'9'}
-- - confirmed via real decoded output on the live topic.
INSERT INTO normalized_alarms
SELECT 'SCADA', COALESCE(circuit_id, origin), origin,
       CONCAT(origin, '-', `key`, '-', CAST(event_ts AS STRING)) AS alarm_id,
       event_ts, event, device_type, description,
       priority, alarm_class, consequence_category, causal_rank, recommended_action,
       MAP['equipment_tag', equipment_tag, 'value', `value`, 'occurrence_count', CAST(occurrence_count AS STRING)]
FROM rationalized_scada_alarms;

-- WHAT: projects rationalized_protection_events into the common shape.
-- correlation_key is always line_id here (a fault is a property of the
-- circuit); sub_type is the protection_function; description is rebuilt
-- from fault_type/faulted_phase/line_id since this domain doesn't have a
-- natural free-text description column; the fault-specific numeric/boolean
-- fields go into detail.
--
-- EXAMPLE: a "21 Distance" fault on STN_C1-HUB_C-33KV produces:
--   source_domain='PROTECTION', correlation_key='STN_C1-HUB_C-33KV',
--   origin='STN_C1', event='PROTECTION_FAULT_DETECTED', sub_type='21 Distance',
--   description='21 Distance fault (LG, A) on STN_C1-HUB_C-33KV',
--   detail={'fault_type':'LG','faulted_phase':'A','fault_current_ka':'3.26',
--           'fault_distance_km':'9.07', ...}
-- - confirmed via real decoded output on the live topic.
INSERT INTO normalized_alarms
SELECT 'PROTECTION', line_id, origin,
       CONCAT(line_id, '-', CAST(event_ts AS STRING)) AS alarm_id,
       event_ts, event, sub_type,
       CONCAT(sub_type, ' fault (', fault_type, ', ', faulted_phase, ') on ', line_id),
       priority, alarm_class, consequence_category, causal_rank, recommended_action,
       MAP[
         'fault_type', fault_type,
         'faulted_phase', faulted_phase,
         'fault_current_ka', CAST(fault_current_ka AS STRING),
         'fault_distance_km', CAST(fault_distance_km AS STRING),
         'relay_operate_time_ms', CAST(relay_operate_time_ms AS STRING),
         'autoreclose_attempted', CAST(autoreclose_attempted AS STRING),
         'autoreclose_successful', CAST(autoreclose_successful AS STRING)
       ]
FROM rationalized_protection_events;

-- WHAT: projects rationalized_plant_alarms into the common shape.
-- correlation_key is always origin (a plant excursion only correlates with
-- SCADA events at its OWN station); `parameter` becomes sub_type;
-- description is rebuilt from unit_id/parameter/event (and, when set, which
-- related_parameter breach preceded a UNIT_TRIP/RUNBACK_INITIATED).
--
-- EXAMPLE: a Runner Bearing Temp high-high alarm on PLANT_HYDRO_3/G2 produces:
--   source_domain='PLANT', correlation_key='PLANT_HYDRO_3', origin='PLANT_HYDRO_3',
--   event='PROCESS_ALARM_H', sub_type='Runner Bearing Temp',
--   description='G2 Runner Bearing Temp PROCESS_ALARM_H',
--   detail={'unit_id':'G2','process_value':'81.29','limit_type':'H',
--           'related_parameter':'N/A'}
-- - confirmed via real decoded output on the live topic.
INSERT INTO normalized_alarms
SELECT 'PLANT', origin, origin,
       CONCAT(origin, '-', unit_id, '-', CAST(event_ts AS STRING)) AS alarm_id,
       event_ts, event, `parameter`,
       CONCAT(unit_id, ' ', `parameter`, ' ', event,
              CASE WHEN related_parameter IS NOT NULL THEN CONCAT(' (following ', related_parameter, ')') ELSE '' END),
       priority, alarm_class, consequence_category, causal_rank, recommended_action,
       MAP[
         'unit_id', unit_id,
         'process_value', CAST(process_value AS STRING),
         'limit_type', COALESCE(limit_type, 'N/A'),
         'related_parameter', COALESCE(related_parameter, 'N/A')
       ]
FROM rationalized_plant_alarms;
