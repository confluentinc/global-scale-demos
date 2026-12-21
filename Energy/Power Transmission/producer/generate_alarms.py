#!/usr/bin/env python3
"""
Real-Time Alarm Management Demo
Simulated device-alarm telemetry producer for the `raw-alarms` Kafka topic.

Why this exists
----------------
In production, alarm rows land in Cassandra from plant SCADA/EMS systems and
are streamed into Kafka by a Cassandra CDC source connector (Debezium-style).
For the demo we don't have that pipeline wired up, so this script *plays the
role of the CDC connector's output*: it emits the same flattened JSON shape
that would appear on the `raw-alarms` topic, at a configurable throughput,
including three realistic failure patterns so the downstream Flink SQL has
something interesting to process:

  1. Steady-state noise  - a background mix of mostly informational/low
     priority events (LOGIC_STARTED, CONTROL SUCCEEDED, BREAKER_CLOSED, ...)
     representative of real alarm floods, where >80% of events are not
     actionable (EEMUA 191 observation).
  2. Chattering bursts    - the same (origin, key, event) fires repeatedly
     within a few seconds, e.g. a marginal analog point oscillating around
     its threshold. Exercises the Flink windowed-deduplication query.
  3. Cascading incidents  - a CRITICAL root-cause alarm (e.g. a transformer
     BUCHHOLZ_RELAY_OPERATED or a 220KV breaker trip) immediately followed
     by several consequential alarms at the same Origin within ~15 seconds
     (downstream undervoltage, feeder loss, comm blip). Exercises the Flink
     correlation (MATCH_RECOGNIZE) and flood-detection queries.

Usage
-----
    pip install -r requirements.txt
    export BOOTSTRAP_SERVERS="pkc-xxxxx.region.provider.confluent.cloud:9092"
    export KAFKA_API_KEY="..."
    export KAFKA_API_SECRET="..."
    python generate_alarms.py --rate 5 --topic raw-alarms

`--rate` is the target steady-state alarms/second (bursts add on top of it).
"""

import argparse
import json
import os
import random
import time
import uuid
from datetime import datetime, timezone

from confluent_kafka import Producer

from reference_data import DEVICES, EVENTS_BY_DEVICE_TYPE

# ---------------------------------------------------------------------------
# Kafka client setup
# ---------------------------------------------------------------------------

def build_producer_config() -> dict:
    cfg = {
        "bootstrap.servers": os.environ["BOOTSTRAP_SERVERS"],
        "security.protocol": "SASL_SSL",
        "sasl.mechanisms": "PLAIN",
        "sasl.username": os.environ["KAFKA_API_KEY"],
        "sasl.password": os.environ["KAFKA_API_SECRET"],
        # Favor low latency + ordering per key over max throughput for a demo.
        "linger.ms": 20,
        "compression.type": "zstd",
        "enable.idempotence": True,
        "acks": "all",
    }
    return cfg


def delivery_report(err, msg):
    if err is not None:
        print(f"[DELIVERY FAILED] {err}")


# ---------------------------------------------------------------------------
# Alarm record construction
# ---------------------------------------------------------------------------

QUALITY_FLAGS = ["GOOD"] * 92 + ["QUESTIONABLE"] * 5 + ["BAD"] * 2 + ["SUBSTITUTED"] * 1

VALUE_RANGES = {
    "Transformer": (55.0, 105.0),   # winding temp degC-ish scale for demo
    "Generator": (10.0, 120.0),     # MW
    "Bus": (198.0, 242.0),          # kV around 220kV nominal
    "Line": (50.0, 480.0),          # A
}


def make_alarm(device: dict, event_def: dict, seq_counter: list) -> dict:
    value = random.choice(event_def["values"])
    measured_value = None
    setpoint_threshold = None
    if device["device_type"] in VALUE_RANGES and event_def["event"].startswith("ANALOG"):
        lo, hi = VALUE_RANGES[device["device_type"]]
        setpoint_threshold = round(hi * 0.9, 2)
        measured_value = round(random.uniform(lo, hi * 1.1), 2)

    seq_counter[0] += 1
    now = datetime.now(timezone.utc)

    return {
        "alarm_id": str(uuid.uuid4()),
        "event_ts": now.strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z",
        "origin": device["origin"],
        "key": device["key"],
        "description": device["description"],
        "event": event_def["event"],
        "value": value,
        "aor_group": (int(device["key"]) % 8) + 1,
        "plant_type": device["plant_type"],
        "voltage_level": device["voltage_level"],
        "device_type": device["device_type"],
        "equipment_tag": device["equipment_tag"],
        "circuit_id": device.get("circuit_id"),
        "protection_ansi_code": ",".join(device["ansi_codes"]) if device["ansi_codes"] else None,
        "iec61850_logical_node": device["iec61850_logical_node"],
        "source_system": "SCADA-EMS",
        "quality_flag": random.choice(QUALITY_FLAGS),
        "measured_value": measured_value,
        "engineering_unit": device["engineering_unit"],
        "setpoint_threshold": setpoint_threshold,
        "alarm_state": "UNACK",
        "sequence_number": seq_counter[0],
    }


def pick_device_and_event():
    device = random.choice(DEVICES)
    candidates = EVENTS_BY_DEVICE_TYPE.get(device["device_type"], [])
    if not candidates:
        return None, None
    weights = [c["weight"] for c in candidates]
    event_def = random.choices(candidates, weights=weights, k=1)[0]
    return device, event_def


# ---------------------------------------------------------------------------
# Scenario generators
# ---------------------------------------------------------------------------

def steady_state_batch(seq_counter):
    device, event_def = pick_device_and_event()
    if device is None:
        return []
    return [make_alarm(device, event_def, seq_counter)]


def chatter_burst(seq_counter):
    """Same origin/key/event fires 5-9 times within ~3 seconds."""
    device, event_def = pick_device_and_event()
    if device is None:
        return []
    n = random.randint(5, 9)
    records = []
    for _ in range(n):
        records.append(make_alarm(device, event_def, seq_counter))
        time.sleep(random.uniform(0.1, 0.5))
    return records


ROOT_CAUSE_EVENTS = [
    "BUCHHOLZ_RELAY_OPERATED", "BREAKER_TRIPPED", "DIFFERENTIAL_PROTECTION_OPERATED",
    "AUTO_RECLOSE_LOCKOUT", "DC_SUPPLY_FAIL",
]
CASCADE_EVENTS = ["ANALOG_LOW", "ANALOG_LOW_LOW", "COMM_FAIL", "CONTROL FAILED", "OVERLOAD_WARNING"]


def cascading_incident(seq_counter):
    """A CRITICAL root-cause alarm at one Origin, followed within ~15s by
    several consequential alarms at the SAME Origin (different devices)."""
    origin_devices = None
    for _ in range(10):
        device, event_def = pick_device_and_event()
        if device and event_def["event"] in ROOT_CAUSE_EVENTS:
            origin_devices = [d for d in DEVICES if d["origin"] == device["origin"]]
            break
    if not origin_devices:
        return []

    records = [make_alarm(device, event_def, seq_counter)]
    time.sleep(random.uniform(1, 3))

    for _ in range(random.randint(3, 6)):
        cascade_device = random.choice(origin_devices)
        cascade_candidates = [e for e in EVENTS_BY_DEVICE_TYPE.get(cascade_device["device_type"], [])
                               if e["event"] in CASCADE_EVENTS]
        if not cascade_candidates:
            continue
        cascade_event = random.choice(cascade_candidates)
        records.append(make_alarm(cascade_device, cascade_event, seq_counter))
        time.sleep(random.uniform(1, 3))

    return records


# ---------------------------------------------------------------------------
# Main loop
# ---------------------------------------------------------------------------

def main():
    parser = argparse.ArgumentParser(description="Simulate live alarm telemetry into Kafka.")
    parser.add_argument("--topic", default="raw-alarms")
    parser.add_argument("--rate", type=float, default=5.0, help="steady-state alarms/second")
    parser.add_argument("--chatter-probability", type=float, default=0.03,
                         help="probability per tick of triggering a chattering burst")
    parser.add_argument("--incident-probability", type=float, default=0.01,
                         help="probability per tick of triggering a cascading incident")
    parser.add_argument("--max-messages", type=int, default=0, help="0 = run forever")
    args = parser.parse_args()

    producer = Producer(build_producer_config())
    seq_counter = [0]
    sleep_interval = 1.0 / max(args.rate, 0.1)
    produced = 0

    print(f"Producing to topic '{args.topic}' at ~{args.rate} msgs/sec "
          f"(chatter_p={args.chatter_probability}, incident_p={args.incident_probability}). Ctrl+C to stop.")

    try:
        while args.max_messages == 0 or produced < args.max_messages:
            roll = random.random()
            if roll < args.incident_probability:
                batch = cascading_incident(seq_counter)
                print(f"[SCENARIO] cascading incident -> {len(batch)} alarms")
            elif roll < args.incident_probability + args.chatter_probability:
                batch = chatter_burst(seq_counter)
                print(f"[SCENARIO] chatter burst -> {len(batch)} alarms")
            else:
                batch = steady_state_batch(seq_counter)

            for record in batch:
                producer.produce(
                    topic=args.topic,
                    key=f"{record['origin']}|{record['key']}".encode("utf-8"),
                    value=json.dumps(record).encode("utf-8"),
                    callback=delivery_report,
                )
                produced += 1
            producer.poll(0)
            time.sleep(sleep_interval)
    except KeyboardInterrupt:
        print("\nStopping...")
    finally:
        print(f"Flushing {producer.__len__()} in-flight messages...")
        producer.flush(10)
        print(f"Total messages produced: {produced}")


if __name__ == "__main__":
    main()
