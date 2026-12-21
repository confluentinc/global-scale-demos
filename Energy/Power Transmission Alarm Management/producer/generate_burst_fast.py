#!/usr/bin/env python3
"""
Fast burst generator - for demos where data needs to reach Kafka in
seconds, not minutes.

Why generate_to_cassandra.py --rate <huge number> doesn't actually get you
there: Cassandra's CDC only hands a row to Debezium once its ENTIRE 2MB
commit-log segment is full and rotates (confirmed via the live end-to-end
trace test - ~8 min under light load). generate_to_cassandra.py's loop
does ONE synchronous network round-trip per row; cranking --rate just
shortens the sleep between iterations, it doesn't make each insert faster,
so it's nowhere near enough combined write throughput to fill 2MB quickly.

This script instead builds a large batch of records in memory (reusing the
exact same pure record builders as the other generators, so the data shape
is identical - nothing new to validate) and fires them at Cassandra
CONCURRENTLY via cassandra.concurrent.execute_concurrent_with_args instead
of one at a time. That routinely hits thousands of inserts/sec on a single
node - enough combined write volume across scada/protection/plant to fill
and rotate a 2MB commit-log segment in a couple of seconds, so CDC picks it
up almost immediately instead of minutes later.

Note: this speeds up the Cassandra -> raw Kafka CDC topic hop specifically.
Flink's own dedup TUMBLE windows (1min SCADA / 2s PROTECTION / 2min PLANT)
are a separate, fixed floor on when a row reaches normalized_alarms /
the dashboard - shrinking commit-log latency doesn't shrink those.

Usage:
    export CASSANDRA_HOSTS=127.0.0.1
    export CASSANDRA_KEYSPACE=alarms
    python3 generate_burst_fast.py --count 8000 --concurrency 200
    python3 generate_burst_fast.py --count 8000 --loop --interval 30   # keep refreshing every 30s
    python3 generate_burst_fast.py --count 8000 --duplicate-rate 0.25  # ~25% deliberate duplicates, not ~99%
"""

import argparse
import random
import time
import uuid
from datetime import datetime, timedelta

from cassandra.concurrent import execute_concurrent_with_args

from generate_alarms import make_alarm, pick_device_and_event
from generate_multi_source_alarms import make_protection_fault, make_plant_alarm, find_device
from generate_to_cassandra import build_session, INSERT_SCADA, INSERT_PROTECTION, INSERT_PLANT, parse_ts
from reference_data import (
    CIRCUITS_BY_ID, PLANT_UNITS_BY_ORIGIN, PLANT_PARAMETERS, DEVICES, ORIGINS, EVENT_DEFINITIONS,
    EVENTS_BY_DEVICE_TYPE,
)

EVENT_LOOKUP = {e["event"]: e for e in EVENT_DEFINITIONS}


def scada_params(rec):
    dt = parse_ts(rec["event_ts"])
    return (
        rec["origin"], dt.date(), dt, uuid.UUID(rec["alarm_id"]), rec["key"], rec["description"],
        rec["event"], rec["value"], rec["aor_group"], rec["plant_type"], rec["voltage_level"],
        rec["device_type"], rec["equipment_tag"], rec.get("circuit_id"), rec["protection_ansi_code"],
        rec["iec61850_logical_node"], rec["quality_flag"], rec["measured_value"], rec["engineering_unit"],
        rec["setpoint_threshold"], rec["alarm_state"], rec["sequence_number"],
    )


def protection_params(rec):
    dt = parse_ts(rec["event_ts"])
    return (
        rec["line_id"], dt.date(), dt, uuid.UUID(rec["fault_id"]), rec["origin"], rec["equipment_tag"],
        rec["protection_function"], rec["zone"], rec["fault_type"], rec["faulted_phase"],
        rec["fault_current_ka"], rec["fault_voltage_kv"], rec["fault_distance_km"],
        rec["relay_operate_time_ms"], rec["breaker_interrupt_time_ms"], rec["autoreclose_attempted"],
        rec["autoreclose_successful"], rec["comtrade_reference"], rec["event_source"],
    )


def plant_params(rec):
    dt = parse_ts(rec["event_ts"])
    return (
        rec["origin"], dt.date(), dt, uuid.UUID(rec["alarm_id"]), rec["unit_id"], rec["tag_id"],
        rec["parameter"], rec["process_value"], rec["engineering_unit"], rec["limit_type"],
        rec["setpoint"], rec["event"], rec["unit_load_mw"], rec.get("related_parameter"),
    )


def _all_scada_combos():
    return [(d, e) for d in DEVICES for e in EVENTS_BY_DEVICE_TYPE.get(d["device_type"], [])]


def _all_plant_combos():
    combos = []
    for origin, info in PLANT_UNITS_BY_ORIGIN.items():
        kind = info["kind"]
        for unit_id in info["units"]:
            for name, (_u, _r, kinds, _tc) in PLANT_PARAMETERS.items():
                if kind in kinds:
                    combos.append((origin, unit_id, name))
    return combos


_ALL_SCADA_COMBOS = _all_scada_combos()
_ALL_PLANT_COMBOS = _all_plant_combos()
_SCADA_COMBO_BY_KEY = {(d["key"], e["event"]): (d, e) for d, e in _ALL_SCADA_COMBOS}

# Must match the REAL Flink dedup TUMBLE window sizes (02_deduplication.sql),
# not an arbitrary choice - these define what "recently used" has to mean.
SCADA_DEDUP_WINDOW_SECONDS = 60
PLANT_DEDUP_WINDOW_SECONDS = 120
# PROTECTION's window is only 2 seconds - far shorter than any reasonable
# --interval between bursts, so cross-burst accumulation never applies to it;
# its near-ceiling duplicate rate is a structural fact of having only 5
# circuits x 4 functions = 20 possible faults, not something tracking fixes.


class RecentKeyTracker:
    """Tracks which keys have been used within the last window_seconds,
    PERSISTING ACROSS repeated build_batch() calls - this is the fix for
    --loop mode. Flink aggregates everything landing inside one real dedup
    window regardless of how many separate 20-second Python bursts
    contributed to it; judging "is this fresh?" only within a single
    build_batch() call (the previous version of this script) meant each
    burst reset its pool to fully fresh, re-offering the same combos that
    an EARLIER burst - still inside the same 60s/120s Flink window - had
    already used. Flink then saw that as a flood of duplicates no single
    burst ever intended to create."""

    def __init__(self, window_seconds):
        self.window_seconds = window_seconds
        self.last_used = {}  # key -> timestamp last marked

    def prune(self, now):
        cutoff = now - self.window_seconds
        for k in [k for k, ts in self.last_used.items() if ts < cutoff]:
            del self.last_used[k]

    def is_recent(self, key, now):
        ts = self.last_used.get(key)
        return ts is not None and (now - ts) < self.window_seconds

    def recent_keys(self):
        return list(self.last_used.keys())

    def mark(self, key, now):
        self.last_used[key] = now


def build_batch(count, duplicate_rate, scada_tracker, plant_tracker):
    """In-memory record generation - reuses the same builders as the other
    producers. Duplication is a DELIBERATE, controlled choice:

    1. Each row rolls whether it's an intentional repeat of a key used
       within the last Flink dedup window (scada_tracker/plant_tracker,
       persistent across --loop iterations), or a fresh pick.
    2. Fresh picks draw from a shuffled full combo list, skipping anything
       the tracker says was used inside the current window - not a re-roll
       of pick_device_and_event()'s skewed weighted distribution, which
       keeps landing back on the same high-frequency cluster instead of
       reaching the rest of the pool.
    3. SCADA/PROTECTION/PLANT shares are 85/5/10, not 60/25/15: the
       reference data has only ~774 distinct SCADA combos, ~85 plant
       combos, and a hard ceiling of 5 circuits x 4 functions = 20 possible
       protection faults - protection and plant previously got far more
       volume share than their tiny pools could satisfy, forcing collisions
       regardless of duplicate_rate. This is also more realistic: genuine
       faults should be far rarer than routine SCADA switching chatter.
    """
    scada, protection, plant = [], [], []
    seq = {"scada": [0], "protection": [0], "plant": [0]}
    circuits = list(CIRCUITS_BY_ID.keys())
    now = time.time()
    scada_tracker.prune(now)
    plant_tracker.prune(now)

    # Pre-filter "recent" combos OUT of the pool up front, rather than
    # popping-and-discarding them one at a time during the picking loop
    # below - popping a rejected candidate still removes it from the pool,
    # wasting slots that a LATER genuinely-fresh pick could have used.
    scada_pool = [c for c in _ALL_SCADA_COMBOS if not scada_tracker.is_recent((c[0]["key"], c[1]["event"]), now)]
    random.shuffle(scada_pool)
    plant_pool = [c for c in _ALL_PLANT_COMBOS if not plant_tracker.is_recent(c, now)]
    random.shuffle(plant_pool)

    protection_keys = []  # protection has no persistent tracker - see note above

    for _ in range(count):
        roll = random.random()
        want_duplicate = random.random() < duplicate_rate

        if roll < 0.85:
            device = event_def = None
            if want_duplicate and scada_tracker.recent_keys():
                device, event_def = _SCADA_COMBO_BY_KEY[random.choice(scada_tracker.recent_keys())]
            elif scada_pool:
                device, event_def = scada_pool.pop()
            elif scada_tracker.recent_keys():
                device, event_def = _SCADA_COMBO_BY_KEY[random.choice(scada_tracker.recent_keys())]
            else:
                device, event_def = pick_device_and_event()
            if device:
                scada_tracker.mark((device["key"], event_def["event"]), now)
                scada.append(make_alarm(device, event_def, seq["scada"]))

        elif roll < 0.90:
            if want_duplicate and protection_keys:
                circuit_id, forced_pf = random.choice(protection_keys)
                rec = make_protection_fault(circuit_id, seq["protection"], forced_protection_function=forced_pf)
            else:
                circuit_id = random.choice(circuits)
                rec = make_protection_fault(circuit_id, seq["protection"])
                protection_keys.append((circuit_id, rec["protection_function"]))
            protection.append(rec)

        else:
            key = None
            if want_duplicate and plant_tracker.recent_keys():
                key = random.choice(plant_tracker.recent_keys())
            elif plant_pool:
                key = plant_pool.pop()
            elif plant_tracker.recent_keys():
                key = random.choice(plant_tracker.recent_keys())
            if key:
                origin, unit_id, parameter = key
                plant_tracker.mark(key, now)
                event_name = random.choices(["RETURN_TO_NORMAL", "PROCESS_ALARM_H", "PROCESS_ALARM_HH"], weights=[6, 3, 1], k=1)[0]
                plant.append(make_plant_alarm(origin, unit_id, parameter, event_name, seq["plant"]))

    return scada, protection, plant


def build_guaranteed_scenarios(scada, protection, plant):
    """
    Volume alone (build_batch) only guarantees dedup chatter, alarm floods,
    and rationalization coverage by sheer chance of scale. It does NOT
    reliably produce the conditions that need two SPECIFIC rows linked by
    key and time window - cross-source correlation and the bus-fault
    pattern - since build_batch's picks are all independent randoms.

    These few rows are deliberately linked (same circuit / same station /
    same origin), same shape as generate_scenario_coverage.py's scenarios,
    but built here (not inserted via that slower script) so they land in
    THIS burst's fast-rotating segment instead of waiting on their own.
    Everything in a burst shares nearly the same timestamp, so the 90s
    (correlation) / 30s (bus-fault) windows are trivially satisfied.
    """
    seq = {"scada": [0], "protection": [0], "plant": [0]}

    # cross-source correlation: protection fault (rank 0) + breaker trip
    # (rank 1) at the SAME circuit -> correlated_incidents, rca_incidents
    circuit_id = random.choice(list(CIRCUITS_BY_ID.keys()))
    circuit = CIRCUITS_BY_ID[circuit_id]
    protection.append(make_protection_fault(circuit_id, seq["protection"]))
    device_a = find_device(circuit["station_a"], "Breaker", circuit_id)
    if device_a:
        scada.append(make_alarm(device_a, EVENT_LOOKUP["BREAKER_TRIPPED"], seq["scada"]))

    # bus fault: two DIFFERENT breakers, SAME station -> possible_bus_fault_events.
    # MATCH_RECOGNIZE needs the two trips genuinely ordered in time - back-to-back
    # make_alarm() calls here can land on the exact same millisecond (confirmed
    # live: two breakers both timestamped 05:24:25.781000), which the pattern
    # silently never matches. generate_scenario_coverage.py avoids this with a
    # real time.sleep() between inserts, but this function must stay fast (no
    # blocking delays) - so instead we explicitly offset the second alarm's
    # event_ts a few seconds later, well inside the 30s MATCH_RECOGNIZE window.
    district_origins = [o for o, pt, _r in ORIGINS if pt in ("Distribution", "Transmission")]
    bf_origin = random.choice(district_origins)
    breakers = [d for d in DEVICES if d["origin"] == bf_origin and d["device_type"] == "Breaker"]
    if len(breakers) >= 2:
        a, b = random.sample(breakers, 2)
        first = make_alarm(a, EVENT_LOOKUP["BREAKER_TRIPPED"], seq["scada"])
        second = make_alarm(b, EVENT_LOOKUP["BREAKER_TRIPPED"], seq["scada"])
        first_ts = datetime.strptime(first["event_ts"], "%Y-%m-%dT%H:%M:%S.%fZ")
        second["event_ts"] = (first_ts + timedelta(seconds=random.uniform(3.0, 12.0))).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"
        scada.append(first)
        scada.append(second)

    # plant-domain correlation: process limit breach (rank 0) + unit trip
    # (rank 1) at the SAME origin -> a second, plant-rooted incident
    plant_origin = random.choice(list(PLANT_UNITS_BY_ORIGIN.keys()))
    unit_kind = PLANT_UNITS_BY_ORIGIN[plant_origin]["kind"]
    unit_id = random.choice(PLANT_UNITS_BY_ORIGIN[plant_origin]["units"])
    trip_params = [n for n, (_u, _r, kinds, tc) in PLANT_PARAMETERS.items() if tc and unit_kind in kinds]
    if trip_params:
        parameter = random.choice(trip_params)
        plant.append(make_plant_alarm(plant_origin, unit_id, parameter, "PROCESS_ALARM_HH", seq["plant"]))
        plant.append(make_plant_alarm(plant_origin, unit_id, "UNIT", "UNIT_TRIP", seq["plant"], forced_value=0.0))

    print(f"[guaranteed] correlation@{circuit_id}  bus-fault@{bf_origin}  plant-incident@{plant_origin}")


def main():
    parser = argparse.ArgumentParser(description="Fire a fast concurrent burst of rows into Cassandra so CDC commit-log segments fill and rotate in seconds, not minutes.")
    parser.add_argument("--count", type=int, default=120, help="total rows PER BURST across all 3 domains (default 120). This must respect the REAL Flink dedup window, not just one burst: at --interval 20s, 6 bursts land inside PLANT's 120s window - with only ~85 plant combos available, --count above ~127 structurally forces well over 10%% duplicates regardless of --duplicate-rate, no matter how the picks are made. Raising --count trades a lower duplicate rate for faster commit-log segment fill (more raw bytes/burst) - there is no way to have a much higher count AND a low duplicate rate given how small the reference data's combination space is.")
    parser.add_argument("--duplicate-rate", type=float, default=0.10, help="target fraction of rows that are same-key duplicates within each Flink dedup window, tracked persistently across --loop iterations (default 0.10)")
    parser.add_argument("--concurrency", type=int, default=200, help="concurrent in-flight requests per table")
    parser.add_argument("--loop", action="store_true", help="repeat the burst every --interval seconds")
    parser.add_argument("--interval", type=float, default=30.0)
    parser.add_argument("--no-guaranteed", action="store_true", help="skip the deliberately-linked correlation/bus-fault/plant-incident rows (volume-only burst)")
    args = parser.parse_args()

    cluster, session = build_session()
    # INSERT_SCADA/PROTECTION/PLANT use %s (driver-side substitution for plain
    # execute()) - prepare() needs CQL's own "?" placeholder syntax instead.
    stmt_scada = session.prepare(INSERT_SCADA.replace("%s", "?"))
    stmt_protection = session.prepare(INSERT_PROTECTION.replace("%s", "?"))
    stmt_plant = session.prepare(INSERT_PLANT.replace("%s", "?"))
    print(f"Connected to Cassandra. Keyspace '{session.keyspace}'. Burst size {args.count}, concurrency {args.concurrency}.")

    # Created ONCE and reused across every --loop iteration - this is what
    # makes freshness tracking span multiple bursts within one real Flink
    # dedup window instead of resetting (and losing all memory) every call.
    scada_tracker = RecentKeyTracker(SCADA_DEDUP_WINDOW_SECONDS)
    plant_tracker = RecentKeyTracker(PLANT_DEDUP_WINDOW_SECONDS)

    def run_once():
        t0 = time.time()
        scada, protection, plant = build_batch(args.count, args.duplicate_rate, scada_tracker, plant_tracker)
        if not args.no_guaranteed:
            build_guaranteed_scenarios(scada, protection, plant)
        build_t = time.time() - t0

        t1 = time.time()
        results = []
        if scada:
            results += execute_concurrent_with_args(session, stmt_scada, [scada_params(r) for r in scada], concurrency=args.concurrency)
        if protection:
            results += execute_concurrent_with_args(session, stmt_protection, [protection_params(r) for r in protection], concurrency=args.concurrency)
        if plant:
            results += execute_concurrent_with_args(session, stmt_plant, [plant_params(r) for r in plant], concurrency=args.concurrency)
        insert_t = time.time() - t1

        failures = [r for ok, r in results if not ok]
        total = len(scada) + len(protection) + len(plant)
        rate = total / insert_t if insert_t > 0 else 0
        print(f"[burst] {total} rows (scada={len(scada)} protection={len(protection)} plant={len(plant)}) "
              f"built in {build_t:.2f}s, inserted in {insert_t:.2f}s ({rate:.0f} rows/sec) - {len(failures)} failures")
        if failures:
            print("  sample failure:", failures[0])

    try:
        run_once()
        while args.loop:
            time.sleep(args.interval)
            run_once()
    except KeyboardInterrupt:
        print("\nStopping...")
    finally:
        cluster.shutdown()


if __name__ == "__main__":
    main()
