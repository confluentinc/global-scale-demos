"""
Reference / master data for the Power Alarm Management demo (v2 -
multi-source). Single source of truth for THREE distinct alarm domains that
mirror how a real generation/transmission/distribution utility's OT estate
is actually organized (see cassandra/schema.cql for the full rationale):

  SCADA       - substation SCADA/EMS switching & status alarms (RTUs, IEC
                61850/DNP3). The original 7-column export plus enrichment.
  PROTECTION  - transmission-line protection IED / Digital Fault Recorder /
                PMU fault events (distance/differential/overcurrent relays).
  PLANT       - generation-plant DCS process alarms (thermal & hydro units),
                ISA-18.2-style tag/PV/limit alarms.

Every rule row across all three domains carries a `causal_rank` used by the
Flink cross-source correlation query (flink_sql/v2_multisource/05_...sql):

  rank 0 = root-cause candidate   (a fault was detected / a genuine process
                                    limit was breached / a DC-supply or
                                    earth-fault safety event occurred)
  rank 1 = primary consequence    (breaker tripped, unit tripped, reclose
                                    locked out, control command failed)
  rank 2 = secondary/downstream   (adjacent-asset analog deviation, comms
                                    blip, overload warning, successful
                                    auto-reclose, condition-monitoring alarms)

Grounded in: ISA-18.2, EEMUA 191, ANSI/IEEE C37.2 protection device numbers,
IEC 61850, IEEE C37.111 (COMTRADE fault records), and regional grid-code / regulatory grid-discipline concepts.
"""

import random

# =============================================================================
# ORIGINS (stations) - shared across all three domains
# =============================================================================

ORIGINS = [
    # code, plant_type,     region
    ("STN_A1",       "Distribution", "North Zone"),
    ("STN_A2",       "Distribution", "West Zone"),
    ("STN_B1",       "Distribution", "North Zone"),
    ("STN_B2",       "Distribution", "North Zone"),
    ("STN_C1",       "Distribution", "Central Zone"),
    ("HUB_C",        "Transmission", "Central Zone"),
    ("PLANT_THERMAL","Generation",   "Thermal Power Station"),
    ("PLANT_HYDRO_1","Generation",   "Hydro Power Station"),
    ("PLANT_HYDRO_2","Generation",   "Hydro Power Station"),
    ("PLANT_HYDRO_3","Generation",   "Hydro Power Station"),
]
ORIGIN_PLANT_TYPE = {o: pt for o, pt, _ in ORIGINS}

# =============================================================================
# DOMAIN 1: SCADA / EMS switching & status alarms
# =============================================================================

DEVICE_TEMPLATES = [
    dict(device_type="Breaker",     voltage_level="220KV", desc="220KV Incomer Breaker",
         ansi_codes=["50", "51", "86"], iec_node="XCBR", plant_types=["Transmission", "Generation"]),
    dict(device_type="Breaker",     voltage_level="33KV",  desc="33KV Cap Bank Breaker",
         ansi_codes=["50", "51", "52"], iec_node="XCBR", plant_types=["Distribution", "Transmission"]),
    dict(device_type="Breaker",     voltage_level="11KV",  desc="11KV Feeder Breaker",
         ansi_codes=["50", "51", "79"], iec_node="XCBR", plant_types=["Distribution"]),
    dict(device_type="Transformer", voltage_level="220KV", desc="220/33KV Power Transformer",
         ansi_codes=["87", "49", "63", "71"], iec_node="YPTR", plant_types=["Transmission"]),
    dict(device_type="Transformer", voltage_level="33KV",  desc="33/11KV Distribution Transformer",
         ansi_codes=["49", "63", "71"], iec_node="YPTR", plant_types=["Distribution"]),
    dict(device_type="CapacitorBank", voltage_level="33KV", desc="33KV Capacitor Bank",
         ansi_codes=["60"], iec_node="ZBAT", plant_types=["Distribution"]),
    dict(device_type="Generator",   voltage_level="11KV",  desc="Hydro/Thermal Generator Unit",
         ansi_codes=["81", "25", "32"], iec_node="GGIO", plant_types=["Generation"]),
    dict(device_type="Bus",         voltage_level="220KV", desc="220KV Bus Section",
         ansi_codes=["87B", "81"], iec_node="XBAR", plant_types=["Transmission", "Generation"]),
    dict(device_type="Line",        voltage_level="220KV", desc="220KV Transmission Line",
         ansi_codes=["21", "79", "25"], iec_node="XLIN", plant_types=["Transmission"]),
    dict(device_type="Feeder",      voltage_level="11KV",  desc="11KV Outgoing Feeder",
         ansi_codes=["50N", "51N", "67"], iec_node="XCBR", plant_types=["Distribution"]),
    dict(device_type="RTU",         voltage_level="N/A",   desc="SCADA RTU Communication Gateway",
         ansi_codes=[], iec_node="SCSV", plant_types=["Distribution", "Transmission", "Generation"]),
    dict(device_type="Battery",     voltage_level="220V DC", desc="Station DC Battery System",
         ansi_codes=["74"], iec_node="ZBAT", plant_types=["Distribution", "Transmission", "Generation"]),
    dict(device_type="RelayPanel",  voltage_level="N/A",   desc="Numerical Protection Relay Panel",
         ansi_codes=["50", "51", "27", "59"], iec_node="PTOC", plant_types=["Distribution", "Transmission", "Generation"]),
]

ENGINEERING_UNITS = {
    "Breaker": None, "Transformer": "°C", "CapacitorBank": "MVAR", "Generator": "MW",
    "Bus": "kV", "Line": "A", "Feeder": "A", "RTU": None, "Battery": "V", "RelayPanel": None,
}

# Transmission/distribution circuits that tie two stations together. These
# give the cross-domain correlation something concrete to join on: the two
# terminal breakers of a circuit share `circuit_id`, and protection_fault_events
# for that circuit carry the SAME id as `line_id` - so a fault detected by
# protection and the resulting breaker trips reported by SCADA at both ends
# can be joined on one key.
CIRCUITS = [
    # circuit_id,                station_a,  station_b,   voltage_level, length_km
    ("STN_A1-STN_A2-33KV",       "STN_A1",    "STN_A2",   "33KV",  9.4),
    ("STN_B1-STN_B2-33KV",       "STN_B1",    "STN_B2",   "33KV",  7.1),
    ("STN_C1-HUB_C-33KV",       "STN_C1",     "HUB_C",  "33KV",  11.8),
    ("PLANT_THERMAL-HUB_C-220KV",   "PLANT_THERMAL",  "HUB_C",  "220KV", 22.6),
    ("PLANT_HYDRO_3-HUB_C-220KV",   "PLANT_HYDRO_3",  "HUB_C",  "220KV", 38.2),
]

PROTECTION_FUNCTIONS = ["21 Distance", "87L Line Differential", "50/51 Overcurrent", "67N Directional Earth Fault"]


def build_devices():
    devices = []
    seq = 1
    for origin, plant_type, _region in ORIGINS:
        applicable = [t for t in DEVICE_TEMPLATES if plant_type in t["plant_types"]]
        for tmpl in applicable:
            key = f"{seq:08d}"
            equipment_tag = f"{origin}_{tmpl['voltage_level'].replace(' ', '')}_{tmpl['device_type'].upper()}{seq % 4 + 1}"
            devices.append(dict(
                origin=origin,
                plant_type=plant_type,
                key=key,
                description=f"{tmpl['voltage_level']} {tmpl['desc'].split(tmpl['voltage_level'])[-1].strip() if tmpl['voltage_level'] in tmpl['desc'] else tmpl['desc']}",
                device_type=tmpl["device_type"],
                voltage_level=tmpl["voltage_level"],
                equipment_tag=equipment_tag,
                ansi_codes=tmpl["ansi_codes"],
                iec61850_logical_node=tmpl["iec_node"],
                engineering_unit=ENGINEERING_UNITS.get(tmpl["device_type"]),
                circuit_id=None,
            ))
            seq += 1

    # tag the terminal breaker at each end of each circuit with its circuit_id
    for circuit_id, station_a, station_b, voltage_level, _length in CIRCUITS:
        for station in (station_a, station_b):
            for d in devices:
                if d["origin"] == station and d["device_type"] == "Breaker" and d["voltage_level"] == voltage_level:
                    d["circuit_id"] = circuit_id
                    break
    return devices


DEVICES = build_devices()
CIRCUITS_BY_ID = {c[0]: dict(circuit_id=c[0], station_a=c[1], station_b=c[2], voltage_level=c[3], length_km=c[4]) for c in CIRCUITS}

# -- SCADA event definitions -> classification rules -------------------------
# device_types: "ALL" expands to every DEVICE_TEMPLATES device_type
# causal_rank: see module docstring

EVENT_DEFINITIONS = [
    dict(event="LOGIC_STARTED", device_types="ALL", values=["Start"],
         priority="INFORMATIONAL", alarm_class="SYSTEM", consequence="NONE",
         is_reportable=False, causal_rank=2, action="No action - internal control-logic sequence marker.", weight=12),
    dict(event="LOGIC_COMPLETED", device_types="ALL", values=["Complete"],
         priority="INFORMATIONAL", alarm_class="SYSTEM", consequence="NONE",
         is_reportable=False, causal_rank=2, action="No action - internal control-logic sequence marker.", weight=12),
    dict(event="CONTROL SUCCEEDED", device_types="ALL", values=["Close", "Open", "Trip", "Reset"],
         priority="INFORMATIONAL", alarm_class="OPERATOR_ACTION", consequence="NONE",
         is_reportable=False, causal_rank=2, action="No action - SCADA command confirmed by device.", weight=10),
    dict(event="CONTROL FAILED", device_types="ALL", values=["Close", "Open"],
         priority="HIGH", alarm_class="OPERATOR_ACTION", consequence="RELIABILITY",
         is_reportable=True, causal_rank=1, action="Verify RTU/breaker control circuit; retry via alternate path.", weight=2),
    dict(event="BREAKER_TRIPPED", device_types=["Breaker"], values=["Trip"],
         priority="CRITICAL", alarm_class="EQUIPMENT", consequence="RELIABILITY",
         is_reportable=True, causal_rank=1, action="Dispatch field crew; confirm protection target and restore supply.", weight=4),
    dict(event="BREAKER_CLOSED", device_types=["Breaker"], values=["Close"],
         priority="INFORMATIONAL", alarm_class="EQUIPMENT", consequence="NONE",
         is_reportable=False, causal_rank=2, action="No action - normal switching state.", weight=6),
    dict(event="BREAKER_OPENED", device_types=["Breaker"], values=["Open"],
         priority="MEDIUM", alarm_class="EQUIPMENT", consequence="RELIABILITY",
         is_reportable=True, causal_rank=2, action="Confirm planned switching; verify supply continuity downstream.", weight=4),
    dict(event="AUTO_RECLOSE_SUCCESSFUL", device_types=["Breaker", "Line"], values=["Reclosed"],
         priority="MEDIUM", alarm_class="EQUIPMENT", consequence="RELIABILITY",
         is_reportable=True, causal_rank=2, action="Log transient fault; monitor for repeat operation (bad-actor check).", weight=2),
    dict(event="AUTO_RECLOSE_LOCKOUT", device_types=["Breaker", "Line"], values=["Lockout"],
         priority="CRITICAL", alarm_class="GRID_STABILITY", consequence="GRID_STABILITY",
         is_reportable=True, causal_rank=1, action="Line/feeder remains OUT OF SERVICE - dispatch patrol immediately.", weight=1),
    dict(event="PROTECTION_PICKUP", device_types=["RelayPanel", "Breaker"], values=["Pickup"],
         priority="HIGH", alarm_class="PROCESS", consequence="RELIABILITY",
         is_reportable=True, causal_rank=2, action="Monitor - fault current detected, trip not yet confirmed.", weight=3),
    dict(event="DIFFERENTIAL_PROTECTION_OPERATED", device_types=["Transformer", "Bus"], values=["Operated"],
         priority="CRITICAL", alarm_class="EQUIPMENT", consequence="EQUIPMENT_DAMAGE",
         is_reportable=True, causal_rank=0, action="ANSI-87 internal fault indication - isolate and inspect before re-energizing.", weight=1),
    dict(event="EARTH_FAULT_RELAY_OPERATED", device_types=["Feeder", "Line"], values=["Operated"],
         priority="CRITICAL", alarm_class="SAFETY", consequence="SAFETY",
         is_reportable=True, causal_rank=0, action="ANSI-50N/51N earth fault - treat as public-safety event, dispatch immediately.", weight=2),
    dict(event="OVERCURRENT_RELAY_OPERATED", device_types=["Feeder", "Line", "Breaker"], values=["Operated"],
         priority="CRITICAL", alarm_class="EQUIPMENT", consequence="RELIABILITY",
         is_reportable=True, causal_rank=0, action="ANSI-50/51 overcurrent trip - check for sustained fault before reclose.", weight=2),
    dict(event="UNDER_FREQUENCY_RELAY_OPERATED", device_types=["Bus", "Generator"], values=["Operated"],
         priority="CRITICAL", alarm_class="GRID_STABILITY", consequence="GRID_STABILITY",
         is_reportable=True, causal_rank=0, action="ANSI-81U - grid frequency excursion; notify the load dispatch centre per grid code.", weight=1),
    dict(event="ROCOF_RELAY_OPERATED", device_types=["Generator", "Bus"], values=["Operated"],
         priority="CRITICAL", alarm_class="GRID_STABILITY", consequence="GRID_STABILITY",
         is_reportable=True, causal_rank=0, action="ANSI-81R rate-of-change-of-frequency trip - possible islanding event.", weight=1),
    dict(event="SYNC_CHECK_FAILED", device_types=["Generator", "Line"], values=["Fail"],
         priority="HIGH", alarm_class="PROCESS", consequence="RELIABILITY",
         is_reportable=True, causal_rank=2, action="ANSI-25 - do not force-close; verify phase angle/voltage match.", weight=1),
    dict(event="BUCHHOLZ_RELAY_OPERATED", device_types=["Transformer"], values=["Operated"],
         priority="CRITICAL", alarm_class="EQUIPMENT", consequence="EQUIPMENT_DAMAGE",
         is_reportable=True, causal_rank=0, action="ANSI-63 gas/pressure relay - internal fault suspected, do not re-energize.", weight=1),
    dict(event="TRANSFORMER_WINDING_TEMP_HIGH", device_types=["Transformer"], values=["High"],
         priority="CRITICAL", alarm_class="EQUIPMENT", consequence="EQUIPMENT_DAMAGE",
         is_reportable=True, causal_rank=0, action="ANSI-49 - check cooling fans/OLTC, reduce load if temp keeps rising.", weight=2),
    dict(event="TRANSFORMER_OIL_LEVEL_LOW", device_types=["Transformer"], values=["Low"],
         priority="HIGH", alarm_class="EQUIPMENT", consequence="EQUIPMENT_DAMAGE",
         is_reportable=True, causal_rank=2, action="ANSI-71 - inspect for oil leak, schedule top-up.", weight=2),
    dict(event="TAP_CHANGE_OPERATED", device_types=["Transformer"], values=["Raise", "Lower"],
         priority="LOW", alarm_class="PROCESS", consequence="NONE",
         is_reportable=False, causal_rank=2, action="No action - normal voltage regulation.", weight=5),
    dict(event="SF6_GAS_LOW_PRESSURE", device_types=["Breaker"], values=["Low"],
         priority="HIGH", alarm_class="EQUIPMENT", consequence="EQUIPMENT_DAMAGE",
         is_reportable=True, causal_rank=2, action="ANSI-63 SF6 alarm stage - breaker may block operation, schedule gas top-up.", weight=1),
    dict(event="CAPACITOR_BANK_UNBALANCE", device_types=["CapacitorBank"], values=["Unbalance"],
         priority="HIGH", alarm_class="EQUIPMENT", consequence="FINANCIAL",
         is_reportable=True, causal_rank=2, action="Check for blown fuse/failed can; unbalance risks power-factor penalty under the applicable grid code.", weight=1),
    dict(event="DC_SUPPLY_FAIL", device_types=["Battery"], values=["Fail"],
         priority="CRITICAL", alarm_class="SAFETY", consequence="SAFETY",
         is_reportable=True, causal_rank=0, action="ANSI-74 - protection & control lose trip supply; treat as station-wide emergency.", weight=1),
    dict(event="BATTERY_LOW_VOLTAGE", device_types=["Battery"], values=["Low"],
         priority="HIGH", alarm_class="EQUIPMENT", consequence="SAFETY",
         is_reportable=True, causal_rank=2, action="Inspect charger/battery bank before DC supply is lost entirely.", weight=2),
    dict(event="COMM_FAIL", device_types=["RTU"], values=["Fail"],
         priority="CRITICAL", alarm_class="COMMUNICATION", consequence="RELIABILITY",
         is_reportable=True, causal_rank=2, action="Loss of SCADA visibility on this station - dispatch comms/IT support.", weight=2),
    dict(event="COMM_RESTORED", device_types=["RTU"], values=["Restored"],
         priority="INFORMATIONAL", alarm_class="COMMUNICATION", consequence="NONE",
         is_reportable=False, causal_rank=2, action="No action - SCADA visibility restored.", weight=2),
    dict(event="ANALOG_HIGH_HIGH", device_types=["Transformer", "Generator", "Bus", "Line"], values=["HH"],
         priority="CRITICAL", alarm_class="PROCESS", consequence="EQUIPMENT_DAMAGE",
         is_reportable=True, causal_rank=0, action="Value beyond HH limit - immediate operator action required.", weight=2),
    dict(event="ANALOG_LOW_LOW", device_types=["Transformer", "Generator", "Bus", "Line"], values=["LL"],
         priority="CRITICAL", alarm_class="PROCESS", consequence="EQUIPMENT_DAMAGE",
         is_reportable=True, causal_rank=0, action="Value beyond LL limit - immediate operator action required.", weight=1),
    dict(event="ANALOG_HIGH", device_types=["Transformer", "Generator", "Bus", "Line"], values=["High"],
         priority="HIGH", alarm_class="PROCESS", consequence="RELIABILITY",
         is_reportable=True, causal_rank=2, action="Value above high limit - monitor trend closely.", weight=3),
    dict(event="ANALOG_LOW", device_types=["Transformer", "Generator", "Bus", "Line"], values=["Low"],
         priority="HIGH", alarm_class="PROCESS", consequence="RELIABILITY",
         is_reportable=True, causal_rank=2, action="Value below low limit - monitor trend closely.", weight=3),
    dict(event="OUT_OF_SERVICE", device_types="ALL", values=["OOS"],
         priority="MEDIUM", alarm_class="OPERATOR_ACTION", consequence="NONE",
         is_reportable=True, causal_rank=2, action="Confirm maintenance tag active; suppress downstream alarms per design.", weight=1),
    dict(event="IN_SERVICE", device_types="ALL", values=["InService"],
         priority="INFORMATIONAL", alarm_class="OPERATOR_ACTION", consequence="NONE",
         is_reportable=False, causal_rank=2, action="No action - device returned to service.", weight=1),
    dict(event="GROUND_FAULT_DETECTED", device_types=["Line", "Feeder", "Bus"], values=["Detected"],
         priority="CRITICAL", alarm_class="SAFETY", consequence="SAFETY",
         is_reportable=True, causal_rank=0, action="Potential live conductor on ground - treat as public safety hazard.", weight=1),
    dict(event="OVERLOAD_WARNING", device_types=["Transformer", "Line", "Feeder"], values=["Warning"],
         priority="HIGH", alarm_class="PROCESS", consequence="FINANCIAL",
         is_reportable=True, causal_rank=2, action="Approaching thermal limit - plan load transfer before trip occurs.", weight=2),
]


def _expand_scada_rules():
    all_device_types = sorted({t["device_type"] for t in DEVICE_TEMPLATES})
    rows = []
    for ev in EVENT_DEFINITIONS:
        dts = all_device_types if ev["device_types"] == "ALL" else ev["device_types"]
        for dt in dts:
            rows.append(dict(
                source_domain="SCADA", event=ev["event"], sub_type=dt,
                priority=ev["priority"], alarm_class=ev["alarm_class"],
                consequence_category=ev["consequence"], is_reportable=ev["is_reportable"],
                causal_rank=ev["causal_rank"], recommended_action=ev["action"],
            ))
    return rows


EVENTS_BY_DEVICE_TYPE = {}
for _ev in EVENT_DEFINITIONS:
    _dts = [t["device_type"] for t in DEVICE_TEMPLATES] if _ev["device_types"] == "ALL" else _ev["device_types"]
    for _dt in set(_dts):
        EVENTS_BY_DEVICE_TYPE.setdefault(_dt, []).append(_ev)

# =============================================================================
# DOMAIN 2: Protection & fault-recorder events
# =============================================================================

PROTECTION_EVENT_DEFINITIONS = [
    dict(protection_function="21 Distance", priority="CRITICAL", alarm_class="EQUIPMENT",
         consequence="RELIABILITY", causal_rank=0,
         action="Distance protection confirmed fault - verify fault_distance_km before patrol dispatch.", weight=6),
    dict(protection_function="87L Line Differential", priority="CRITICAL", alarm_class="EQUIPMENT",
         consequence="EQUIPMENT_DAMAGE", causal_rank=0,
         action="Line differential operated - internal conductor fault suspected, inspect before re-energizing.", weight=2),
    dict(protection_function="50/51 Overcurrent", priority="CRITICAL", alarm_class="EQUIPMENT",
         consequence="RELIABILITY", causal_rank=0,
         action="Overcurrent trip - check for sustained fault before reclose.", weight=3),
    dict(protection_function="67N Directional Earth Fault", priority="CRITICAL", alarm_class="SAFETY",
         consequence="SAFETY", causal_rank=0,
         action="Earth fault - treat as public safety hazard, dispatch immediately.", weight=2),
]
PROTECTION_RULES_BY_FUNCTION = {r["protection_function"]: r for r in PROTECTION_EVENT_DEFINITIONS}

# Real-world transmission-fault statistics: single-line-to-ground faults
# dominate (~70-80% of all faults), followed by line-line, then the rarer
# double-line-to-ground and three-phase faults.
FAULT_TYPE_DISTRIBUTION = [("LG", 0.72), ("LL", 0.14), ("LLG", 0.09), ("LLLG", 0.05)]
FAULT_TYPE_PHASES = {
    "LG": ["A", "B", "C"], "LL": ["AB", "BC", "CA"], "LLG": ["AB", "BC", "CA"], "LLLG": ["ABC"],
}


def _expand_protection_rules():
    return [dict(
        source_domain="PROTECTION", event="PROTECTION_FAULT_DETECTED",
        sub_type=r["protection_function"], priority=r["priority"], alarm_class=r["alarm_class"],
        consequence_category=r["consequence"], is_reportable=True, causal_rank=r["causal_rank"],
        recommended_action=r["action"],
    ) for r in PROTECTION_EVENT_DEFINITIONS]


# =============================================================================
# DOMAIN 3: Generation-plant DCS process alarms
# =============================================================================

PLANT_UNITS_BY_ORIGIN = {
    "PLANT_THERMAL":  dict(kind="thermal", units=["UNIT-5", "UNIT-6", "UNIT-8"]),
    "PLANT_HYDRO_1":    dict(kind="hydro",   units=["G1", "G2", "G3"]),
    "PLANT_HYDRO_2": dict(kind="hydro",   units=["G1", "G2"]),
    "PLANT_HYDRO_3":  dict(kind="hydro",   units=["G1", "G2", "G3"]),
}

# name -> (engineering_unit, (low, high) normal-ish sample range, applicable plant kinds, trip-critical?)
PLANT_PARAMETERS = {
    "Boiler Drum Level":              ("mm",      (400, 600),  ["thermal"], True),
    "Main Steam Pressure":            ("kg/cm2",  (130, 170),  ["thermal"], False),
    "Main Steam Temperature":         ("°C", (510, 540),  ["thermal"], False),
    "Turbine Bearing Vibration":      ("microns", (30, 110),   ["thermal", "hydro"], True),
    "Condenser Vacuum":               ("mmHg",    (680, 740),  ["thermal"], False),
    "Boiler Furnace Pressure":        ("mmWC",    (-10, 10),   ["thermal"], False),
    "Generator Stator Winding Temp":  ("°C", (75, 115),   ["thermal", "hydro"], True),
    "Penstock Pressure":              ("kg/cm2",  (20, 38),    ["hydro"], True),
    "Spiral Case Pressure":           ("kg/cm2",  (15, 32),    ["hydro"], False),
    "Guide Vane Position":            ("% open",  (20, 90),    ["hydro"], False),
    "Runner Bearing Temp":            ("°C", (45, 80),    ["hydro"], True),
    "Tailrace Water Level":           ("m",       (2.5, 6.5),  ["hydro"], False),
    "Governor Oil Pressure":          ("kg/cm2",  (25, 55),    ["hydro"], False),
}

PLANT_LIMIT_EVENTS = [
    dict(event="PROCESS_ALARM_HH", limit_type="HH", severe=True, causal_rank=0, weight=1),
    dict(event="PROCESS_ALARM_H",  limit_type="H",  severe=False, causal_rank=2, weight=3),
    dict(event="PROCESS_ALARM_L",  limit_type="L",  severe=False, causal_rank=2, weight=3),
    dict(event="PROCESS_ALARM_LL", limit_type="LL", severe=True, causal_rank=0, weight=1),
    dict(event="RETURN_TO_NORMAL", limit_type=None, severe=False, causal_rank=2, weight=4),
]
PLANT_DISCRETE_EVENTS = [
    dict(event="UNIT_TRIP", priority="CRITICAL", causal_rank=1, consequence="RELIABILITY",
         action="Unit off-line - dispatch shift engineer to confirm trip cause before restart."),
    dict(event="RUNBACK_INITIATED", priority="HIGH", causal_rank=1, consequence="FINANCIAL",
         action="Load reduced automatically to protect equipment - verify root parameter before restoring load."),
]


def _parameters_for_kind(kind):
    return [name for name, (_u, _r, kinds, _tc) in PLANT_PARAMETERS.items() if kind in kinds]


def _expand_plant_rules():
    rows = []
    for name, (_unit, _range, _kinds, trip_critical) in PLANT_PARAMETERS.items():
        for le in PLANT_LIMIT_EVENTS:
            if le["event"] == "RETURN_TO_NORMAL":
                priority, reportable, rank = "INFORMATIONAL", False, le["causal_rank"]
                consequence, action = "NONE", "No action - parameter back within normal band."
            elif le["severe"]:
                priority = "CRITICAL" if trip_critical else "HIGH"
                reportable, rank = True, le["causal_rank"]
                consequence = "EQUIPMENT_DAMAGE" if trip_critical else "RELIABILITY"
                action = f"{name} beyond {le['limit_type']} limit - immediate operator action required."
            else:
                priority, reportable, rank = "HIGH", True, le["causal_rank"]
                consequence = "RELIABILITY"
                action = f"{name} approaching {le['limit_type']} limit - monitor trend closely."
            rows.append(dict(
                source_domain="PLANT", event=le["event"], sub_type=name,
                priority=priority, alarm_class="PROCESS", consequence_category=consequence,
                is_reportable=reportable, causal_rank=rank, recommended_action=action,
            ))
    for de in PLANT_DISCRETE_EVENTS:
        rows.append(dict(
            source_domain="PLANT", event=de["event"], sub_type="UNIT",
            priority=de["priority"], alarm_class="EQUIPMENT", consequence_category=de["consequence"],
            is_reportable=True, causal_rank=de["causal_rank"], recommended_action=de["action"],
        ))
    return rows


# =============================================================================
# Unified rule set (single source of truth for the Flink alarm_classification_rules table)
# =============================================================================

ALARM_RULES = _expand_scada_rules() + _expand_protection_rules() + _expand_plant_rules()


if __name__ == "__main__":
    print(f"{len(ORIGINS)} origins, {len(DEVICES)} SCADA devices, {len(CIRCUITS)} circuits")
    print(f"SCADA rules: {len(_expand_scada_rules())}, "
          f"PROTECTION rules: {len(_expand_protection_rules())}, "
          f"PLANT rules: {len(_expand_plant_rules())}, "
          f"TOTAL: {len(ALARM_RULES)}")
