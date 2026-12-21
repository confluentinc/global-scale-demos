-- =============================================================================
-- Power Alarm Management - Cassandra source schema (3 alarm domains)
-- =============================================================================
-- Rationale for THREE separate tables rather than one generic "alarms" table:
-- real utilities genuinely receive alarms from three architecturally distinct
-- systems, each with its own protocol, timing precision, and payload shape.
-- Forcing them into one wide table either loses fidelity (protection engineers
-- lose fault_distance_km/fault_type; plant engineers lose tag/PV/limit) or
-- produces a table that's 80% null for any given row. Modeling them
-- separately - and only normalizing to a common shape downstream, in Flink -
-- mirrors how these systems actually exist in a utility's OT estate:
--
--   1. scada_switching_alarms      <- Substation SCADA/EMS (RTUs, IEC 61850/
--                                     DNP3): breaker/transformer/relay status
--                                     changes and operator control confirmations.
--   2. protection_fault_events     <- Protection IEDs / Digital Fault
--                                     Recorders / PMUs on transmission lines:
--                                     fault classification, zone, current,
--                                     distance-to-fault, relay operate time.
--   3. plant_process_alarms        <- Generation-side DCS (thermal & hydro
--                                     units): ISA-18.2-style tag/PV/limit
--                                     process alarms (vibration, temperature,
--                                     pressure, level).
--
-- Each table gets its OWN Cassandra CDC source connector instance (Debezium
-- Cassandra connector, or DataStax CDC-for-Kafka, deployed as a custom
-- connector on Confluent Cloud), each writing to its own raw Kafka topic:
--   scada_switching_alarms   -> raw-scada-alarms
--   protection_fault_events  -> raw-protection-events
--   plant_process_alarms     -> raw-plant-process-alarms
--
-- Partitioning: all three use (station/circuit, day) as the partition key and
-- cluster by event_ts DESC - the standard bounded-partition time-series
-- pattern for Cassandra, so no partition grows unbounded and "latest N events
-- for this station" is a single-partition read.

-- SimpleStrategy/RF=1 matches a single-node demo cluster (SimpleSnitch).
-- For a real multi-node production cluster, switch to NetworkTopologyStrategy
-- with a per-datacenter RF (e.g. {'class': 'NetworkTopologyStrategy', 'datacenter1': 3})
-- - but RF must never exceed the number of nodes actually available in that DC,
-- or QUORUM reads/writes (and this connector's initial snapshot) fail with
-- "Not enough replicas available" even though the cluster is otherwise healthy.
CREATE KEYSPACE IF NOT EXISTS alarms
  WITH replication = {'class': 'SimpleStrategy', 'replication_factor': 1};

-- -----------------------------------------------------------------------------
-- 1. SCADA / EMS switching & status alarms (grid-side)
-- -----------------------------------------------------------------------------
-- Source: RTUs at each receiving/generating station, polled or reporting by
-- exception over IEC 61850 (GOOSE/MMS) or DNP3/IEC 60870-5-104 into the
-- station SCADA gateway, historized centrally by the EMS.

CREATE TABLE IF NOT EXISTS alarms.scada_switching_alarms (
    origin                  text,        -- station code, e.g. STN_A1, PLANT_THERMAL
    event_date              date,        -- partition-bounding date
    event_ts                timestamp,
    alarm_id                uuid,
    key                     text,        -- device point id, e.g. 02050001
    description             text,
    event                   text,        -- e.g. BREAKER_TRIPPED, CONTROL FAILED
    value                   text,        -- e.g. Close, Open, Trip
    aor_group               int,
    plant_type              text,        -- Generation | Transmission | Distribution
    voltage_level           text,        -- 11KV, 33KV, 220KV...
    device_type             text,        -- Breaker, Transformer, Bus, Line, RTU...
    equipment_tag           text,
    circuit_id              text,        -- shared key with protection_fault_events.line_id
                                          -- for the two breakers terminating a modeled line;
                                          -- NULL for devices not tied to a specific circuit
    protection_ansi_code    text,
    iec61850_logical_node   text,
    quality_flag            text,
    measured_value          double,
    engineering_unit        text,
    setpoint_threshold      double,
    alarm_state             text,
    sequence_number         bigint,
    PRIMARY KEY ((origin, event_date), event_ts, alarm_id)
) WITH CLUSTERING ORDER BY (event_ts DESC)
  AND cdc = true;

-- -----------------------------------------------------------------------------
-- 2. Protection & fault-recorder events (transmission-line protection)
-- -----------------------------------------------------------------------------
-- Source: numerical protection IEDs (distance/differential/overcurrent
-- relays) and Digital Fault Recorders / PMUs on each transmission circuit.
-- Grounded in real protection-engineering fields: ANSI/IEEE C37.2 function
-- numbers, distance-protection zones, IEEE C37.111 (COMTRADE) waveform
-- record references, and standard fault classification (L-G, L-L, L-L-G,
-- three-phase).

CREATE TABLE IF NOT EXISTS alarms.protection_fault_events (
    line_id                     text,    -- circuit id, e.g. STN_A1-STN_A2-220KV
    event_date                  date,
    event_ts                    timestamp,   -- fault detection time (ms precision)
    fault_id                    uuid,
    origin                      text,        -- station housing the reporting IED
    equipment_tag                text,        -- relay/IED tag
    protection_function          text,        -- "21 Distance", "87L Line Differential", "50/51 Overcurrent"
    zone                         text,        -- Zone1 | Zone2 | Zone3 | Instantaneous | NULL
    fault_type                   text,        -- LG | LL | LLG | LLLG
    faulted_phase                text,        -- A, B, C, AB, BC, CA, ABC
    fault_current_ka             double,
    fault_voltage_kv             double,
    fault_distance_km            double,      -- NULL for non-distance functions
    relay_operate_time_ms        double,
    breaker_interrupt_time_ms    double,
    autoreclose_attempted        boolean,
    autoreclose_successful       boolean,
    comtrade_reference            text,       -- pointer to the DFR waveform record
    event_source                  text,       -- IED model / "PMU"
    PRIMARY KEY ((line_id, event_date), event_ts, fault_id)
) WITH CLUSTERING ORDER BY (event_ts DESC)
  AND cdc = true;

-- -----------------------------------------------------------------------------
-- 3. Generation-plant DCS process alarms (thermal & hydro units)
-- -----------------------------------------------------------------------------
-- Source: the plant Distributed Control System historian. Field set follows
-- the ISA-18.2 tag/process-value/limit model used across the process
-- industries (thermal boiler/turbine, hydro penstock/generator parameters).

CREATE TABLE IF NOT EXISTS alarms.plant_process_alarms (
    origin              text,        -- PLANT_THERMAL, PLANT_HYDRO_1, PLANT_HYDRO_2, PLANT_HYDRO_3
    event_date          date,
    event_ts            timestamp,
    alarm_id            uuid,
    unit_id             text,        -- e.g. UNIT-5 (thermal), G1 (hydro generator)
    tag_id              text,        -- DCS tag, e.g. TRB_U5_BDL_101
    parameter           text,        -- e.g. "Boiler Drum Level", "Turbine Bearing Vibration"
    process_value       double,
    engineering_unit    text,
    limit_type          text,        -- HH | H | L | LL | RATE_OF_CHANGE
    setpoint            double,
    priority            text,        -- DCS-configured priority
    event                text,        -- ALARM | RETURN_TO_NORMAL | UNIT_TRIP | RUNBACK_INITIATED
    unit_load_mw         double,
    related_parameter    text,        -- for UNIT_TRIP/RUNBACK_INITIATED: which parameter's breach preceded it
    PRIMARY KEY ((origin, event_date), event_ts, alarm_id)
) WITH CLUSTERING ORDER BY (event_ts DESC)
  AND cdc = true;

-- `cdc = true` enables the Cassandra commit-log CDC mechanism the source
-- connector reads from. In production, point three separate connector
-- instances at these three tables; for this demo,
-- producer/generate_multi_source_alarms.py writes the equivalent JSON
-- directly to the three raw-* Kafka topics, standing in for the connectors.
