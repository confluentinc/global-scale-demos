#!/usr/bin/env python3
"""
deliberate pipeline-condition generator.

generate_to_cassandra.py (the always-on producer, run via the
alarm-generator.service systemd unit) writes a realistic PROBABILISTIC mix of
steady-state noise, chatter bursts, and line-fault/plant-excursion incidents.
That's great for volume/realism, but several Flink SQL stages only fire on
data shapes that are rare or purely coincidental under random chance:

  - possible_bus_fault_events (05_bus_fault_pattern.sql) needs TWO DIFFERENT
    breakers at the SAME station tripping within 30s. line_fault_incident()
    trips breakers at the two OPPOSITE ends of a circuit (different
    stations), so this pattern is never deliberately produced today - only
    by rare coincidence in the background noise.
  - A pure-SCADA cascading incident (root-cause event with no protection/
    plant involvement at all, e.g. a DC_SUPPLY_FAIL taking down a station)
    exists as cascading_incident() in generate_alarms.py but is NOT called
    anywhere in generate_to_cassandra.py's main loop - it's dead code today.
  - alarm_flood_alerts (>10 alarms/10min from one origin) only happens if
    the steady 20/sec background stream happens to cluster on one origin.

This script complements (does not replace) the always-on generator: run it
on demand to deterministically produce one clean example of every condition
the pipeline cares about, so every dashboard panel and every Flink stage can
be demoed/verified without waiting on random chance. It reuses the exact
same pure record builders and Cassandra insert helpers as the other two
producers - same content shape, same tables, just scripted instead of
probabilistic.

Usage:
    export CASSANDRA_HOSTS=127.0.0.1
    export CASSANDRA_KEYSPACE=alarms
    python3 generate_scenario_coverage.py --all          # one pass, every scenario
    python3 generate_scenario_coverage.py --scenario bus_fault
    python3 generate_scenario_coverage.py --all --loop --interval 120
    python3 generate_scenario_coverage.py --list
"""

import argparse
import random
import time

from generate_alarms import make_alarm, chatter_burst
from generate_multi_source_alarms import make_protection_fault, make_plant_alarm, find_device
from generate_to_cassandra import (
    build_session, insert_scada, insert_protection, insert_plant,
    line_fault_incident, plant_excursion_incident, plant_chatter_burst,
)
from reference_data import (
    ORIGINS, DEVICES, CIRCUITS_BY_ID, PLANT_UNITS_BY_ORIGIN, EVENT_DEFINITIONS, EVENTS_BY_DEVICE_TYPE,
)

EVENT_LOOKUP = {e["event"]: e for e in EVENT_DEFINITIONS}

DISTRICT_ORIGINS = [o for o, pt, _r in ORIGINS if pt in ("Distribution", "Transmission")]


def _devices_at(origin, device_type):
    return [d for d in DEVICES if d["origin"] == origin and d["device_type"] == device_type]


# ---------------------------------------------------------------------------
# 1. Deduplication (02_deduplication.sql) - repeated same-key events inside
#    the dedup window, one per domain.
# ---------------------------------------------------------------------------
def scenario_scada_dedup_chatter(session, seq):
    print("[dedup/SCADA] same device+event repeating within seconds -> "
          "deduplicated_scada_alarms should collapse this to one row")
    for rec in chatter_burst(seq["scada"]):
        insert_scada(session, rec)


def scenario_protection_dedup_chatter(session, seq):
    circuit_id = random.choice(list(CIRCUITS_BY_ID.keys()))
    print(f"[dedup/PROTECTION] {circuit_id}: two relays picking up the same fault within 2s -> "
          f"deduplicated_protection_events should collapse this")
    first = make_protection_fault(circuit_id, seq["protection"])
    insert_protection(session, first)
    time.sleep(random.uniform(0.2, 0.6))
    second_pf = "50/51 Overcurrent" if first["protection_function"] != "50/51 Overcurrent" else "21 Distance"
    dup = make_protection_fault(circuit_id, seq["protection"], forced_protection_function=second_pf)
    dup["fault_type"], dup["faulted_phase"] = first["fault_type"], first["faulted_phase"]
    insert_protection(session, dup)


def scenario_plant_dedup_chatter(session, seq):
    print("[dedup/PLANT] same tag oscillating H/RETURN_TO_NORMAL within the window -> "
          "deduplicated_plant_alarms should collapse this")
    plant_chatter_burst(session, seq["plant"])


# ---------------------------------------------------------------------------
# 2. Cross-source correlation + RCA + leaderboard/duration metrics
#    (05_cross_source_correlation.sql, 06_ai_rca_narrative.sql, 07_*)
#    - reuse the existing scenario builders: they already guarantee a
#      causal_rank=0 root followed by causal_rank 1/2 cascades at the SAME
#      correlation_key (circuit_id or origin) within the correlation window.
# ---------------------------------------------------------------------------
def scenario_line_fault_correlation(session, seq):
    print("[correlate] protection fault (rank 0) -> breaker trips at both ends (rank 1), "
          "same circuit_id -> feeds correlated_incidents, rca_incidents, circuit_health_leaderboard")
    line_fault_incident(session, seq["protection"])


def scenario_plant_excursion_correlation(session, seq):
    print("[correlate] plant process excursion (rank 0) -> unit trip/runback (rank 1) -> "
          "generator breaker trip, same origin -> feeds correlated_incidents, rca_incidents")
    plant_excursion_incident(session, seq["plant"])


def scenario_scada_only_cascade(session, seq):
    """
    A pure-SCADA station-wide incident with no protection/plant involvement:
    DC supply failure (rank 0) knocks out comms and a control command at the
    same station within the correlation window. This is the missing
    equivalent of generate_alarms.py's cascading_incident() (never wired
    into the Cassandra writer's main loop) so RCA/correlation get a
    single-domain example, not just protection- or plant-rooted ones.
    """
    origin = random.choice([o for o, _pt, _r in ORIGINS])
    battery = find_device(origin, "Battery")
    rtu = find_device(origin, "RTU")
    breaker = find_device(origin, "Breaker")
    print(f"[correlate/SCADA-only] {origin}: DC_SUPPLY_FAIL (rank 0) -> COMM_FAIL + CONTROL FAILED "
          f"(rank 1/2), same origin -> station-wide incident with no protection/plant involvement")
    if battery:
        insert_scada(session, make_alarm(battery, EVENT_LOOKUP["DC_SUPPLY_FAIL"], seq["scada"]))
    time.sleep(random.uniform(2.0, 6.0))
    if rtu:
        insert_scada(session, make_alarm(rtu, EVENT_LOOKUP["COMM_FAIL"], seq["scada"]))
    time.sleep(random.uniform(1.0, 4.0))
    if breaker:
        insert_scada(session, make_alarm(breaker, EVENT_LOOKUP["CONTROL FAILED"], seq["scada"]))


# ---------------------------------------------------------------------------
# 3. Bus fault pattern (possible_bus_fault_events, MATCH_RECOGNIZE) - TWO
#    DIFFERENT breakers at the SAME station tripping within 30s. Never
#    produced by line_fault_incident (that trips breakers at opposite ends
#    of a circuit) or plant_excursion_incident (only one breaker) - only by
#    rare background-noise coincidence today.
# ---------------------------------------------------------------------------
def scenario_bus_fault(session, seq):
    origin = random.choice(DISTRICT_ORIGINS)
    breakers = _devices_at(origin, "Breaker")
    if len(breakers) < 2:
        origin = next(o for o in DISTRICT_ORIGINS if len(_devices_at(o, "Breaker")) >= 2)
        breakers = _devices_at(origin, "Breaker")
    a, b = random.sample(breakers, 2)
    print(f"[bus-fault] {origin}: {a['equipment_tag']} and {b['equipment_tag']} (two DIFFERENT "
          f"breakers, same station) both trip within seconds -> possible_bus_fault_events")
    insert_scada(session, make_alarm(a, EVENT_LOOKUP["BREAKER_TRIPPED"], seq["scada"]))
    time.sleep(random.uniform(3.0, 12.0))
    insert_scada(session, make_alarm(b, EVENT_LOOKUP["BREAKER_TRIPPED"], seq["scada"]))


# ---------------------------------------------------------------------------
# 4. Alarm flood (alarm_flood_alerts, EEMUA >10 alarms/10min from one
#    origin) - a deliberate fast burst instead of waiting for the steady
#    background rate to cluster on one origin by chance.
# ---------------------------------------------------------------------------
def scenario_alarm_flood(session, seq):
    origin = random.choice([o for o, _pt, _r in ORIGINS])
    origin_devices = [d for d in DEVICES if d["origin"] == origin]
    n = random.randint(15, 20)
    print(f"[flood] {origin}: {n} alarms across random devices within ~10s -> alarm_flood_alerts")
    for _ in range(n):
        device = random.choice(origin_devices)
        candidates = EVENTS_BY_DEVICE_TYPE.get(device["device_type"], [])
        if not candidates:
            continue
        event_def = random.choices(candidates, weights=[c["weight"] for c in candidates], k=1)[0]
        insert_scada(session, make_alarm(device, event_def, seq["scada"]))
        time.sleep(random.uniform(0.2, 0.6))


SCENARIOS = {
    "scada_dedup":       scenario_scada_dedup_chatter,
    "protection_dedup":  scenario_protection_dedup_chatter,
    "plant_dedup":       scenario_plant_dedup_chatter,
    "line_fault":        scenario_line_fault_correlation,
    "plant_excursion":   scenario_plant_excursion_correlation,
    "scada_cascade":     scenario_scada_only_cascade,
    "bus_fault":         scenario_bus_fault,
    "alarm_flood":       scenario_alarm_flood,
}


def run_all(session, seq):
    for name, fn in SCENARIOS.items():
        fn(session, seq)
        time.sleep(random.uniform(1.0, 2.5))


def main():
    parser = argparse.ArgumentParser(description="Deliberately trigger every Flink pipeline condition.")
    parser.add_argument("--scenario", choices=sorted(SCENARIOS), help="run just one named scenario")
    parser.add_argument("--all", action="store_true", help="run every scenario once, in sequence")
    parser.add_argument("--loop", action="store_true", help="repeat --all forever")
    parser.add_argument("--interval", type=float, default=90.0, help="seconds to sleep between --loop passes")
    parser.add_argument("--list", action="store_true", help="list available scenarios and exit")
    args = parser.parse_args()

    if args.list:
        for name, fn in SCENARIOS.items():
            print(f"  {name:20s} {fn.__doc__ or fn.__name__}")
        return

    cluster, session = build_session()
    seq = {"scada": [0], "protection": [0], "plant": [0]}
    print(f"Connected to Cassandra. Writing to keyspace '{session.keyspace}'.")

    try:
        if args.scenario:
            SCENARIOS[args.scenario](session, seq)
        elif args.loop:
            while True:
                run_all(session, seq)
                print(f"--- pass complete, sleeping {args.interval}s ---")
                time.sleep(args.interval)
        else:
            run_all(session, seq)
        print("\nDone. Give the pipeline ~10-90s (dedup/rationalization windows) then check the "
              "dashboard - every panel should now have at least one fresh entry.")
    except KeyboardInterrupt:
        print("\nStopping...")
    finally:
        cluster.shutdown()


if __name__ == "__main__":
    main()
