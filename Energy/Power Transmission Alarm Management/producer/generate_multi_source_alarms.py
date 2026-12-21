#!/usr/bin/env python3
"""
Multi-Source Alarm Management Demo (v2)
Simulates THREE independent alarm feeds landing on THREE Kafka topics, each
standing in for its own Cassandra table + CDC connector (see
cassandra/schema.cql):

    raw-scada-alarms          <- alarms.scada_switching_alarms
    raw-protection-events     <- alarms.protection_fault_events
    raw-plant-process-alarms  <- alarms.plant_process_alarms

Why three feeds instead of one: this is what makes cross-source correlation
and RCA (flink_sql/v2_multisource/05_*.sql) a real problem worth solving
rather than a toy one. A single transmission-line fault genuinely shows up
as an independent record in TWO different systems (the protection IED's
fault record, and SCADA's breaker-trip status), with no shared row/foreign
key between them at the source - only a shared circuit and a shared few
seconds of wall-clock time. Reconstructing "these are the same incident" is
exactly the join Flink is doing downstream.

Scenarios produced, on top of steady background noise on all three feeds:
  - line_fault_incident():      a transmission-line fault - a protection
                                 fault record (occasionally reported by TWO
                                 protection functions for the same physical
                                 fault, to exercise protection-domain dedup),
                                 followed by SCADA breaker trips at both
                                 circuit terminals, then either a successful
                                 auto-reclose or a lockout.
  - plant_excursion_incident():  a generation-plant process excursion (e.g.
                                 turbine vibration HH) followed by a unit
                                 trip/runback and the corresponding SCADA
                                 generator-breaker trip at the same station -
                                 an internally-caused generation loss, as
                                 opposed to a grid-fault-caused one.
  - plant_chatter_burst():       a DCS tag oscillating across its H/RTN
                                 threshold repeatedly - noisy-alarm grouping
                                 fodder for the plant domain.

Usage:
    pip install -r requirements.txt
    export BOOTSTRAP_SERVERS=... KAFKA_API_KEY=... KAFKA_API_SECRET=...
    python generate_multi_source_alarms.py --rate 5
"""

import argparse
import json
import random
import time
import uuid
from datetime import datetime, timezone

from confluent_kafka import Producer

from generate_alarms import (
    build_producer_config, delivery_report, steady_state_batch, chatter_burst,
    make_alarm, VALUE_RANGES,
)
from reference_data import (
    CIRCUITS, CIRCUITS_BY_ID, DEVICES, PLANT_UNITS_BY_ORIGIN, PLANT_PARAMETERS,
    PROTECTION_EVENT_DEFINITIONS, FAULT_TYPE_DISTRIBUTION, FAULT_TYPE_PHASES,
    EVENT_DEFINITIONS,
)

SCADA_TOPIC = "raw-scada-alarms"
PROTECTION_TOPIC = "raw-protection-events"
PLANT_TOPIC = "raw-plant-process-alarms"

_scada_event_lookup = {e["event"]: e for e in EVENT_DEFINITIONS}


def now_iso():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"


def weighted_choice(items, weight_key):
    weights = [it[weight_key] for it in items]
    return random.choices(items, weights=weights, k=1)[0]


def send(producer, topic, key, record):
    producer.produce(topic=topic, key=key.encode("utf-8"), value=json.dumps(record).encode("utf-8"),
                      callback=delivery_report)
    producer.poll(0)


def find_device(origin, device_type, circuit_id=None):
    candidates = [d for d in DEVICES if d["origin"] == origin and d["device_type"] == device_type]
    if circuit_id:
        circuit_matches = [d for d in candidates if d.get("circuit_id") == circuit_id]
        if circuit_matches:
            return circuit_matches[0]
    return random.choice(candidates) if candidates else None


def emit_scada_event(producer, device, event_name, value=None, seq_counter=None):
    ev = _scada_event_lookup[event_name]
    value = value or random.choice(ev["values"])
    record = make_alarm(device, ev, seq_counter)
    record["value"] = value
    send(producer, SCADA_TOPIC, f"{record['origin']}|{record['key']}", record)
    return record


def make_protection_fault(line_id, seq_counter, forced_protection_function=None, forced_ts_offset=0.0):
    circuit = CIRCUITS_BY_ID[line_id]
    pf = forced_protection_function or weighted_choice(PROTECTION_EVENT_DEFINITIONS, "weight")["protection_function"]
    fault_type = random.choices([f[0] for f in FAULT_TYPE_DISTRIBUTION],
                                 weights=[f[1] for f in FAULT_TYPE_DISTRIBUTION], k=1)[0]
    faulted_phase = random.choice(FAULT_TYPE_PHASES[fault_type])
    relay_ms = round(random.uniform(20, 80), 1)
    breaker_ms = round(relay_ms + random.uniform(40, 90), 1)
    autoreclose_attempted = pf in ("21 Distance", "50/51 Overcurrent") and fault_type == "LG"
    autoreclose_successful = autoreclose_attempted and random.random() < 0.8

    seq_counter[0] += 1
    return dict(
        fault_id=str(uuid.uuid4()),
        line_id=line_id,
        event_ts=now_iso(),
        origin=circuit["station_a"],
        equipment_tag=f"{circuit['station_a']}_{circuit['voltage_level']}_RELAY1",
        protection_function=pf,
        zone="Zone1" if pf == "21 Distance" else None,
        fault_type=fault_type,
        faulted_phase=faulted_phase,
        fault_current_ka=round(random.uniform(2.0, 15.0), 2),
        fault_voltage_kv=round(float(circuit["voltage_level"].replace("KV", "")) * random.uniform(0.15, 0.4), 1),
        fault_distance_km=round(random.uniform(0.5, circuit["length_km"] - 0.5), 2),
        relay_operate_time_ms=relay_ms,
        breaker_interrupt_time_ms=breaker_ms,
        autoreclose_attempted=autoreclose_attempted,
        autoreclose_successful=autoreclose_successful if autoreclose_attempted else None,
        comtrade_reference=f"DFR-{circuit['station_a']}-{uuid.uuid4().hex[:8]}.cfg",
        event_source="Numerical Distance Relay" if pf == "21 Distance" else "Numerical Protection IED",
        sequence_number=seq_counter[0],
    )


def make_plant_alarm(origin, unit_id, parameter, event_name, seq_counter, forced_value=None):
    unit_kind = PLANT_UNITS_BY_ORIGIN[origin]["kind"]
    is_discrete = parameter not in PLANT_PARAMETERS  # UNIT_TRIP / RUNBACK_INITIATED carry no PV/limit

    if is_discrete:
        eng_unit, lo, hi = None, None, None
        pv = forced_value if forced_value is not None else 0.0
        limit_type, setpoint = None, None
    else:
        eng_unit, (lo, hi) = PLANT_PARAMETERS[parameter][0], PLANT_PARAMETERS[parameter][1]
        if forced_value is not None:
            pv = forced_value
        elif event_name == "PROCESS_ALARM_HH":
            pv = round(hi * random.uniform(1.08, 1.2), 2)
        elif event_name == "PROCESS_ALARM_LL":
            pv = round(lo * random.uniform(0.75, 0.92), 2)
        elif event_name == "PROCESS_ALARM_H":
            pv = round(hi * random.uniform(1.0, 1.05), 2)
        elif event_name == "PROCESS_ALARM_L":
            pv = round(lo * random.uniform(0.93, 1.0), 2)
        else:
            pv = round(random.uniform(lo, hi), 2)
        limit_type = {"PROCESS_ALARM_HH": "HH", "PROCESS_ALARM_H": "H", "PROCESS_ALARM_L": "L",
                      "PROCESS_ALARM_LL": "LL"}.get(event_name)
        setpoint = hi if limit_type in ("HH", "H") else lo

    seq_counter[0] += 1
    return dict(
        alarm_id=str(uuid.uuid4()),
        event_ts=now_iso(),
        origin=origin,
        unit_id=unit_id,
        tag_id=f"{origin[:3]}_{unit_id}_{abs(hash(parameter)) % 900 + 100}",
        parameter=parameter,
        process_value=pv,
        engineering_unit=eng_unit,
        limit_type=limit_type,
        setpoint=setpoint,
        priority=None,  # assigned downstream by the Flink rules join, not by the source
        event=event_name,
        unit_load_mw=round(random.uniform(40, 250), 1) if unit_kind == "thermal" else round(random.uniform(5, 80), 1),
        related_parameter=None,
        sequence_number=seq_counter[0],
    )


# ---------------------------------------------------------------------------
# Scenario generators
# ---------------------------------------------------------------------------

def line_fault_incident(producer, seq_counter):
    circuit_id = random.choice(list(CIRCUITS_BY_ID.keys()))
    circuit = CIRCUITS_BY_ID[circuit_id]

    fault = make_protection_fault(circuit_id, seq_counter)
    send(producer, PROTECTION_TOPIC, circuit_id, fault)
    print(f"[SCENARIO] line fault -> {circuit_id} ({fault['fault_type']}, {fault['protection_function']})")

    # ~25% of the time a second protection function also declares the SAME
    # physical fault within a few hundred ms (e.g. Zone1 distance AND
    # overcurrent both pick up) - protection-domain dedup fodder.
    if random.random() < 0.25:
        time.sleep(random.uniform(0.1, 0.4))
        second_pf = "50/51 Overcurrent" if fault["protection_function"] != "50/51 Overcurrent" else "21 Distance"
        dup_fault = make_protection_fault(circuit_id, seq_counter, forced_protection_function=second_pf)
        dup_fault["fault_type"], dup_fault["faulted_phase"] = fault["fault_type"], fault["faulted_phase"]
        send(producer, PROTECTION_TOPIC, circuit_id, dup_fault)

    time.sleep(random.uniform(0.5, 1.5))

    device_a = find_device(circuit["station_a"], "Breaker", circuit_id)
    device_b = find_device(circuit["station_b"], "Breaker", circuit_id)
    for d in (device_a, device_b):
        if d:
            emit_scada_event(producer, d, "BREAKER_TRIPPED", value="Trip", seq_counter=seq_counter)

    time.sleep(random.uniform(1.0, 3.0))

    if fault["autoreclose_attempted"] and device_a:
        outcome = "AUTO_RECLOSE_SUCCESSFUL" if fault["autoreclose_successful"] else "AUTO_RECLOSE_LOCKOUT"
        emit_scada_event(producer, device_a, outcome,
                          value="Reclosed" if outcome == "AUTO_RECLOSE_SUCCESSFUL" else "Lockout",
                          seq_counter=seq_counter)

    # secondary, downstream effect: brief voltage dip observed on the far bus
    if random.random() < 0.3:
        bus = find_device(circuit["station_b"], "Bus")
        if bus:
            time.sleep(random.uniform(0.5, 1.5))
            emit_scada_event(producer, bus, "ANALOG_LOW", value="Low", seq_counter=seq_counter)


def plant_excursion_incident(producer, seq_counter):
    origin = random.choice(list(PLANT_UNITS_BY_ORIGIN.keys()))
    unit_kind = PLANT_UNITS_BY_ORIGIN[origin]["kind"]
    unit_id = random.choice(PLANT_UNITS_BY_ORIGIN[origin]["units"])
    trip_critical_params = [n for n, (_u, _r, kinds, tc) in PLANT_PARAMETERS.items() if tc and unit_kind in kinds]
    parameter = random.choice(trip_critical_params)
    event_name = random.choice(["PROCESS_ALARM_HH", "PROCESS_ALARM_LL"])

    root = make_plant_alarm(origin, unit_id, parameter, event_name, seq_counter)
    send(producer, PLANT_TOPIC, f"{origin}|{unit_id}", root)
    print(f"[SCENARIO] plant excursion -> {origin}/{unit_id} {parameter} {event_name}")

    time.sleep(random.uniform(2.0, 5.0))

    trip_or_runback = "UNIT_TRIP" if random.random() < 0.7 else "RUNBACK_INITIATED"
    consequence = make_plant_alarm(origin, unit_id, "UNIT", trip_or_runback, seq_counter, forced_value=0.0)
    consequence["related_parameter"] = parameter  # keeps "why" context without breaking the (event, sub_type) join key
    send(producer, PLANT_TOPIC, f"{origin}|{unit_id}", consequence)

    if trip_or_runback == "UNIT_TRIP":
        time.sleep(random.uniform(1.0, 2.5))
        gen_breaker = find_device(origin, "Breaker") or find_device(origin, "Generator")
        if gen_breaker:
            emit_scada_event(producer, gen_breaker, "BREAKER_TRIPPED", value="Trip", seq_counter=seq_counter)
        if random.random() < 0.4:
            bus = find_device(origin, "Bus")
            if bus:
                time.sleep(random.uniform(0.5, 1.5))
                emit_scada_event(producer, bus, "ANALOG_LOW", value="Low", seq_counter=seq_counter)


def plant_chatter_burst(producer, seq_counter):
    origin = random.choice(list(PLANT_UNITS_BY_ORIGIN.keys()))
    unit_kind = PLANT_UNITS_BY_ORIGIN[origin]["kind"]
    unit_id = random.choice(PLANT_UNITS_BY_ORIGIN[origin]["units"])
    parameter = random.choice([n for n, (_u, _r, kinds, _tc) in PLANT_PARAMETERS.items() if unit_kind in kinds])
    n = random.randint(4, 8)
    print(f"[SCENARIO] plant chatter -> {origin}/{unit_id} {parameter} x{n}")
    for i in range(n):
        event_name = "PROCESS_ALARM_H" if i % 2 == 0 else "RETURN_TO_NORMAL"
        record = make_plant_alarm(origin, unit_id, parameter, event_name, seq_counter)
        send(producer, PLANT_TOPIC, f"{origin}|{unit_id}", record)
        time.sleep(random.uniform(0.2, 0.6))


def plant_steady_state(producer, seq_counter):
    origin = random.choice(list(PLANT_UNITS_BY_ORIGIN.keys()))
    unit_kind = PLANT_UNITS_BY_ORIGIN[origin]["kind"]
    unit_id = random.choice(PLANT_UNITS_BY_ORIGIN[origin]["units"])
    parameter = random.choice([n for n, (_u, _r, kinds, _tc) in PLANT_PARAMETERS.items() if unit_kind in kinds])
    event_name = random.choices(
        ["RETURN_TO_NORMAL", "PROCESS_ALARM_H", "PROCESS_ALARM_L"], weights=[8, 1, 1], k=1
    )[0]
    record = make_plant_alarm(origin, unit_id, parameter, event_name, seq_counter)
    send(producer, PLANT_TOPIC, f"{origin}|{unit_id}", record)


# ---------------------------------------------------------------------------
# Main loop
# ---------------------------------------------------------------------------

def main():
    parser = argparse.ArgumentParser(description="Simulate the 3 alarm domains into their raw Kafka topics.")
    parser.add_argument("--rate", type=float, default=5.0, help="steady-state SCADA alarms/second")
    parser.add_argument("--plant-rate", type=float, default=1.0, help="steady-state plant alarms/second")
    parser.add_argument("--chatter-probability", type=float, default=0.03)
    parser.add_argument("--incident-probability", type=float, default=0.015)
    args = parser.parse_args()

    producer = Producer(build_producer_config())

    scada_seq, protection_seq, plant_seq = [0], [0], [0]
    tick = 0

    print("Producing to raw-scada-alarms, raw-protection-events, raw-plant-process-alarms. Ctrl+C to stop.")
    try:
        while True:
            tick += 1
            roll = random.random()
            if roll < args.incident_probability:
                if random.random() < 0.6:
                    line_fault_incident(producer, protection_seq)
                else:
                    plant_excursion_incident(producer, plant_seq)
            elif roll < args.incident_probability + args.chatter_probability:
                if random.random() < 0.5:
                    batch = chatter_burst(scada_seq)
                    for r in batch:
                        send(producer, SCADA_TOPIC, f"{r['origin']}|{r['key']}", r)
                else:
                    plant_chatter_burst(producer, plant_seq)
            else:
                for r in steady_state_batch(scada_seq):
                    send(producer, SCADA_TOPIC, f"{r['origin']}|{r['key']}", r)
                if tick % max(int(args.rate / max(args.plant_rate, 0.1)), 1) == 0:
                    plant_steady_state(producer, plant_seq)

            time.sleep(1.0 / max(args.rate, 0.1))
    except KeyboardInterrupt:
        print("\nStopping...")
    finally:
        producer.flush(10)


if __name__ == "__main__":
    main()
