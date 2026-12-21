#!/usr/bin/env python3
"""
Cassandra-side alarm simulator (the "real" ingestion path).

Unlike generate_alarms.py / generate_multi_source_alarms.py - which write
straight to Kafka and stand in for the CDC connector during early
development - this script writes to the actual Cassandra tables in
cassandra/schema.cql. A Cassandra CDC connector (see DEPLOYMENT.md) then
picks up those commit-log writes and lands them on raw-scada-alarms /
raw-protection-events / raw-plant-process-alarms, exactly like it would in
production with a real SCADA/EMS -> Cassandra pipeline.

It deliberately reuses the pure, side-effect-free record builders from the
other two producers (make_alarm, make_protection_fault, make_plant_alarm,
steady_state_batch, chatter_burst) so all three producers generate identical
*content* - only the sink differs.

Usage:
    pip install -r requirements.txt        # adds cassandra-driver
    export CASSANDRA_HOSTS=127.0.0.1        # comma-separated contact points
    export CASSANDRA_PORT=9042
    export CASSANDRA_KEYSPACE=alarms
    # export CASSANDRA_USERNAME=... CASSANDRA_PASSWORD=... CASSANDRA_LOCAL_DC=...  (if auth is enabled)
    python generate_to_cassandra.py --rate 5
"""

import argparse
import os
import random
import time
import uuid
from datetime import datetime, timezone

from cassandra.auth import PlainTextAuthProvider
from cassandra.cluster import Cluster
from cassandra.policies import DCAwareRoundRobinPolicy

from generate_alarms import make_alarm, steady_state_batch, chatter_burst
from generate_multi_source_alarms import (
    make_protection_fault, make_plant_alarm, find_device,
)
from reference_data import CIRCUITS_BY_ID, PLANT_UNITS_BY_ORIGIN, PLANT_PARAMETERS, EVENT_DEFINITIONS

_EVENT_LOOKUP = {e["event"]: e for e in EVENT_DEFINITIONS}

# ---------------------------------------------------------------------------
# Cassandra session
# ---------------------------------------------------------------------------
def build_session():
    hosts = os.environ.get("CASSANDRA_HOSTS", "127.0.0.1").split(",")
    port = int(os.environ.get("CASSANDRA_PORT", "9042"))
    keyspace = os.environ.get("CASSANDRA_KEYSPACE", "alarms")
    username = os.environ.get("CASSANDRA_USERNAME")
    password = os.environ.get("CASSANDRA_PASSWORD")
    local_dc = os.environ.get("CASSANDRA_LOCAL_DC", "datacenter1")

    kwargs = {"port": port}
    if username:
        kwargs["auth_provider"] = PlainTextAuthProvider(username=username, password=password)
        kwargs["load_balancing_policy"] = DCAwareRoundRobinPolicy(local_dc=local_dc)

    cluster = Cluster(hosts, **kwargs)
    session = cluster.connect(keyspace)
    return cluster, session


INSERT_SCADA = """
INSERT INTO scada_switching_alarms
    (origin, event_date, event_ts, alarm_id, "key", description, event, value, aor_group,
     plant_type, voltage_level, device_type, equipment_tag, circuit_id, protection_ansi_code,
     iec61850_logical_node, quality_flag, measured_value, engineering_unit, setpoint_threshold,
     alarm_state, sequence_number)
VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
"""

INSERT_PROTECTION = """
INSERT INTO protection_fault_events
    (line_id, event_date, event_ts, fault_id, origin, equipment_tag, protection_function, zone,
     fault_type, faulted_phase, fault_current_ka, fault_voltage_kv, fault_distance_km,
     relay_operate_time_ms, breaker_interrupt_time_ms, autoreclose_attempted, autoreclose_successful,
     comtrade_reference, event_source)
VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
"""

INSERT_PLANT = """
INSERT INTO plant_process_alarms
    (origin, event_date, event_ts, alarm_id, unit_id, tag_id, parameter, process_value,
     engineering_unit, limit_type, setpoint, event, unit_load_mw, related_parameter)
VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
"""


def parse_ts(iso_str: str) -> datetime:
    return datetime.strptime(iso_str, "%Y-%m-%dT%H:%M:%S.%fZ").replace(tzinfo=timezone.utc)


def insert_scada(session, rec):
    dt = parse_ts(rec["event_ts"])
    session.execute(INSERT_SCADA, (
        rec["origin"], dt.date(), dt, uuid.UUID(rec["alarm_id"]), rec["key"], rec["description"],
        rec["event"], rec["value"], rec["aor_group"], rec["plant_type"], rec["voltage_level"],
        rec["device_type"], rec["equipment_tag"], rec.get("circuit_id"), rec["protection_ansi_code"],
        rec["iec61850_logical_node"], rec["quality_flag"], rec["measured_value"], rec["engineering_unit"],
        rec["setpoint_threshold"], rec["alarm_state"], rec["sequence_number"],
    ))


def insert_protection(session, rec):
    dt = parse_ts(rec["event_ts"])
    session.execute(INSERT_PROTECTION, (
        rec["line_id"], dt.date(), dt, uuid.UUID(rec["fault_id"]), rec["origin"], rec["equipment_tag"],
        rec["protection_function"], rec["zone"], rec["fault_type"], rec["faulted_phase"],
        rec["fault_current_ka"], rec["fault_voltage_kv"], rec["fault_distance_km"],
        rec["relay_operate_time_ms"], rec["breaker_interrupt_time_ms"], rec["autoreclose_attempted"],
        rec["autoreclose_successful"], rec["comtrade_reference"], rec["event_source"],
    ))


def insert_plant(session, rec):
    dt = parse_ts(rec["event_ts"])
    session.execute(INSERT_PLANT, (
        rec["origin"], dt.date(), dt, uuid.UUID(rec["alarm_id"]), rec["unit_id"], rec["tag_id"],
        rec["parameter"], rec["process_value"], rec["engineering_unit"], rec["limit_type"],
        rec["setpoint"], rec["event"], rec["unit_load_mw"], rec.get("related_parameter"),
    ))


# ---------------------------------------------------------------------------
# Scenario orchestration (same shapes as generate_multi_source_alarms.py,
# writing to Cassandra instead of Kafka)
# ---------------------------------------------------------------------------
def line_fault_incident(session, seq_counter):
    circuit_id = random.choice(list(CIRCUITS_BY_ID.keys()))
    circuit = CIRCUITS_BY_ID[circuit_id]

    fault = make_protection_fault(circuit_id, seq_counter)
    insert_protection(session, fault)
    print(f"[SCENARIO] line fault -> {circuit_id} ({fault['fault_type']}, {fault['protection_function']})")

    if random.random() < 0.25:
        time.sleep(random.uniform(0.1, 0.4))
        second_pf = "50/51 Overcurrent" if fault["protection_function"] != "50/51 Overcurrent" else "21 Distance"
        dup = make_protection_fault(circuit_id, seq_counter, forced_protection_function=second_pf)
        dup["fault_type"], dup["faulted_phase"] = fault["fault_type"], fault["faulted_phase"]
        insert_protection(session, dup)

    time.sleep(random.uniform(0.5, 1.5))

    device_a = find_device(circuit["station_a"], "Breaker", circuit_id)
    device_b = find_device(circuit["station_b"], "Breaker", circuit_id)
    for d in (device_a, device_b):
        if d:
            insert_scada(session, make_alarm(d, _EVENT_LOOKUP["BREAKER_TRIPPED"], seq_counter))

    time.sleep(random.uniform(1.0, 3.0))

    if fault["autoreclose_attempted"] and device_a:
        outcome = "AUTO_RECLOSE_SUCCESSFUL" if fault["autoreclose_successful"] else "AUTO_RECLOSE_LOCKOUT"
        insert_scada(session, make_alarm(device_a, _EVENT_LOOKUP[outcome], seq_counter))

    if random.random() < 0.3:
        bus = find_device(circuit["station_b"], "Bus")
        if bus:
            time.sleep(random.uniform(0.5, 1.5))
            insert_scada(session, make_alarm(bus, _EVENT_LOOKUP["ANALOG_LOW"], seq_counter))


def plant_excursion_incident(session, seq_counter):
    origin = random.choice(list(PLANT_UNITS_BY_ORIGIN.keys()))
    unit_kind = PLANT_UNITS_BY_ORIGIN[origin]["kind"]
    unit_id = random.choice(PLANT_UNITS_BY_ORIGIN[origin]["units"])
    trip_critical_params = [n for n, (_u, _r, kinds, tc) in PLANT_PARAMETERS.items() if tc and unit_kind in kinds]
    parameter = random.choice(trip_critical_params)
    event_name = random.choice(["PROCESS_ALARM_HH", "PROCESS_ALARM_LL"])

    root = make_plant_alarm(origin, unit_id, parameter, event_name, seq_counter)
    insert_plant(session, root)
    print(f"[SCENARIO] plant excursion -> {origin}/{unit_id} {parameter} {event_name}")

    time.sleep(random.uniform(2.0, 5.0))

    trip_or_runback = "UNIT_TRIP" if random.random() < 0.7 else "RUNBACK_INITIATED"
    consequence = make_plant_alarm(origin, unit_id, "UNIT", trip_or_runback, seq_counter, forced_value=0.0)
    consequence["related_parameter"] = parameter
    insert_plant(session, consequence)

    if trip_or_runback == "UNIT_TRIP":
        time.sleep(random.uniform(1.0, 2.5))
        gen_breaker = find_device(origin, "Breaker") or find_device(origin, "Generator")
        if gen_breaker:
            insert_scada(session, make_alarm(gen_breaker, _EVENT_LOOKUP["BREAKER_TRIPPED"], seq_counter))
        if random.random() < 0.4:
            bus = find_device(origin, "Bus")
            if bus:
                time.sleep(random.uniform(0.5, 1.5))
                insert_scada(session, make_alarm(bus, _EVENT_LOOKUP["ANALOG_LOW"], seq_counter))


def plant_chatter_burst(session, seq_counter):
    origin = random.choice(list(PLANT_UNITS_BY_ORIGIN.keys()))
    unit_kind = PLANT_UNITS_BY_ORIGIN[origin]["kind"]
    unit_id = random.choice(PLANT_UNITS_BY_ORIGIN[origin]["units"])
    parameter = random.choice([n for n, (_u, _r, kinds, _tc) in PLANT_PARAMETERS.items() if unit_kind in kinds])
    n = random.randint(4, 8)
    print(f"[SCENARIO] plant chatter -> {origin}/{unit_id} {parameter} x{n}")
    for i in range(n):
        event_name = "PROCESS_ALARM_H" if i % 2 == 0 else "RETURN_TO_NORMAL"
        insert_plant(session, make_plant_alarm(origin, unit_id, parameter, event_name, seq_counter))
        time.sleep(random.uniform(0.2, 0.6))


def plant_steady_state(session, seq_counter):
    origin = random.choice(list(PLANT_UNITS_BY_ORIGIN.keys()))
    unit_kind = PLANT_UNITS_BY_ORIGIN[origin]["kind"]
    unit_id = random.choice(PLANT_UNITS_BY_ORIGIN[origin]["units"])
    parameter = random.choice([n for n, (_u, _r, kinds, _tc) in PLANT_PARAMETERS.items() if unit_kind in kinds])
    event_name = random.choices(["RETURN_TO_NORMAL", "PROCESS_ALARM_H", "PROCESS_ALARM_L"], weights=[8, 1, 1], k=1)[0]
    insert_plant(session, make_plant_alarm(origin, unit_id, parameter, event_name, seq_counter))


# ---------------------------------------------------------------------------
# Main loop
# ---------------------------------------------------------------------------
def main():
    parser = argparse.ArgumentParser(description="Write simulated alarm rows to Cassandra for CDC pickup.")
    parser.add_argument("--rate", type=float, default=5.0, help="steady-state SCADA rows/second")
    parser.add_argument("--chatter-probability", type=float, default=0.03)
    parser.add_argument("--incident-probability", type=float, default=0.015)
    args = parser.parse_args()

    cluster, session = build_session()
    scada_seq, protection_seq, plant_seq = [0], [0], [0]
    print(f"Connected to Cassandra. Writing to keyspace '{session.keyspace}'. Ctrl+C to stop.")

    try:
        while True:
            roll = random.random()
            if roll < args.incident_probability:
                if random.random() < 0.6:
                    line_fault_incident(session, protection_seq)
                else:
                    plant_excursion_incident(session, plant_seq)
            elif roll < args.incident_probability + args.chatter_probability:
                if random.random() < 0.5:
                    for r in chatter_burst(scada_seq):
                        insert_scada(session, r)
                else:
                    plant_chatter_burst(session, plant_seq)
            else:
                for r in steady_state_batch(scada_seq):
                    insert_scada(session, r)

            time.sleep(1.0 / max(args.rate, 0.1))
    except KeyboardInterrupt:
        print("\nStopping...")
    finally:
        cluster.shutdown()


if __name__ == "__main__":
    main()
