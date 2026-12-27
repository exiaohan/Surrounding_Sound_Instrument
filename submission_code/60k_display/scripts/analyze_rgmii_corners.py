#!/usr/bin/env python3
"""Audit same-SDF-corner FPGA-only RGMII TXC/data timing differences.

This is a conditional nominal diagnostic, not a board-level timing signoff.
"""
from __future__ import annotations

import argparse
import json
import math
import re
import sys
from pathlib import Path
from typing import Any

from audit_rgmii_sdf import audit_file


ROOT = Path(__file__).resolve().parents[1]
DEFAULT_SDF = ROOT / "build" / "rgmii_txc_sdf_probe" / "impl" / "pnr" / "60k_show.sdf"
DEFAULT_PROBE = ROOT / "build" / "rgmii_txc_sdf_probe" / "probe_evidence.json"
DEFAULT_OUT = ROOT / "build" / "rgmii_corner_E5C3.json"
SIGNALS = ("rgmii_txd[0]", "rgmii_txd[1]", "rgmii_txd[2]", "rgmii_txd[3]", "rgmii_tx_ctl")
EDGES = ("rise", "fall")
CORNERS = ("min", "typ", "max")
EXPECTED_OBUFS = {
    "rgmii_txc_obuf": "rgmii_txc",
    "rgmii_tx_ctl_obuf": "rgmii_tx_ctl",
    "rgmii_txd_0_obuf": "rgmii_txd[0]",
    "rgmii_txd_1_obuf": "rgmii_txd[1]",
    "rgmii_txd_2_obuf": "rgmii_txd[2]",
    "rgmii_txd_3_obuf": "rgmii_txd[3]",
}


class AuditError(ValueError):
    """Raised when the evidence cannot safely support the diagnostic."""


def finite_triplet(value: Any, label: str) -> list[float]:
    if not isinstance(value, (list, tuple)) or len(value) != 3:
        raise AuditError(f"{label}: expected min/typ/max triplet")
    result: list[float] = []
    for item in value:
        if isinstance(item, bool) or not isinstance(item, (int, float)) or not math.isfinite(item):
            raise AuditError(f"{label}: non-finite or non-numeric delay")
        result.append(float(item))
    return result


def parse_three(raw: Any, label: str) -> list[float]:
    if not isinstance(raw, str):
        raise AuditError(f"SDF header {label} missing")
    values = re.findall(r"[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?", raw)
    if len(values) != 3:
        raise AuditError(f"SDF header {label} is not a three-corner declaration: {raw!r}")
    out = [float(v) for v in values]
    if not all(math.isfinite(v) for v in out):
        raise AuditError(f"SDF header {label} contains non-finite values")
    return out


def _canonical_outputs(audit: dict[str, Any]) -> dict[str, dict[str, Any]]:
    header = audit.get("header")
    if not isinstance(header, dict):
        raise AuditError("SDF header missing")
    if re.sub(r"\s+", "", str(header.get("timescale", "")).lower()) != "1ns":
        raise AuditError(f"SDF TIMESCALE must be 1 ns, got {header.get('timescale')!r}")
    # Ensure all SDF corners are represented and retain exact source text below.
    parse_three(header.get("voltage"), "VOLTAGE")
    parse_three(header.get("process"), "PROCESS")
    parse_three(header.get("temperature"), "TEMPERATURE")

    outputs = audit.get("outputs")
    if not isinstance(outputs, list) or len(outputs) != 6:
        raise AuditError(f"expected exactly six independent RGMII output arcs, got {len(outputs) if isinstance(outputs, list) else 'invalid'}")
    mapped: dict[str, dict[str, Any]] = {}
    for item in outputs:
        if not isinstance(item, dict):
            raise AuditError("malformed output audit entry")
        instance = str(item.get("obuf_instance", "")).split("/")[-1]
        if instance not in EXPECTED_OBUFS:
            raise AuditError(f"unexpected or ambiguous output buffer {instance!r}")
        signal = EXPECTED_OBUFS[instance]
        if signal in mapped:
            raise AuditError(f"duplicate output arc for {signal}")
        if item.get("status") != "ARCS_PRESENT" or item.get("expected_pll_source") is not True:
            raise AuditError(f"{signal}: incomplete path or unexpected PLL source")
        if item.get("obuf_incoming_count") != 1 or item.get("clock_incoming_count") != 1:
            raise AuditError(f"{signal}: ambiguous/missing incoming interconnect")
        transitions = item.get("transitions")
        if not isinstance(transitions, list) or len(transitions) != 2:
            raise AuditError(f"{signal}: both edge arcs are required")
        by_edge: dict[str, dict[str, Any]] = {}
        for transition in transitions:
            edge = transition.get("edge")
            if edge not in EDGES or edge in by_edge:
                raise AuditError(f"{signal}: duplicate or unexpected edge {edge!r}")
            if transition.get("complete_from_expected_pll") is not True:
                raise AuditError(f"{signal}/{edge}: arc does not resolve from expected PLL")
            by_edge[edge] = transition
        if set(by_edge) != set(EDGES):
            raise AuditError(f"{signal}: missing rise/fall edge")
        for edge in EDGES:
            finite_triplet(by_edge[edge].get("fpga_total_to_output"), f"{signal}/{edge}")
        mapped[signal] = {"instance": instance, "transitions": by_edge}
    if set(mapped) != set(EXPECTED_OBUFS.values()):
        raise AuditError("SDF output set is incomplete")
    return mapped


def analyze_audit(audit: dict[str, Any], probe_evidence: dict[str, Any] | None = None) -> dict[str, Any]:
    """Calculate each signal/edge using only corresponding triplets in one SDF corner."""
    if probe_evidence is not None:
        expected_hash = probe_evidence.get("probe_file_hashes_and_mtime_utc", {}).get("output_sdf")
        if not expected_hash or expected_hash != audit.get("sha256"):
            raise AuditError("probe evidence SDF hash does not match the analyzed SDF")
    if audit.get("delay_triplet_order") != "min:typ:max":
        raise AuditError(f"unexpected SDF triplet order {audit.get('delay_triplet_order')!r}")
    mapped = _canonical_outputs(audit)
    txc_edges = {
        edge: finite_triplet(mapped["rgmii_txc"]["transitions"][edge]["fpga_total_to_output"], f"rgmii_txc/{edge}")
        for edge in EDGES
    }
    signal_results: dict[str, Any] = {}
    for signal in SIGNALS:
        signal_edges: dict[str, Any] = {}
        data_polarity = {
            polarity: finite_triplet(
                mapped[signal]["transitions"][polarity]["fpga_total_to_output"],
                f"{signal}/output_transition_{polarity}",
            )
            for polarity in EDGES
        }
        for clock_edge in EDGES:
            setup = []
            hold = []
            setup_selected = []
            hold_selected = []
            for i, _corner in enumerate(CORNERS):
                # SDF rise/fall are output-transition polarities, not DDR launch-clock edges.
                # Use a same-corner worst-polarity envelope for every TXC edge.
                setup_polarity = max(EDGES, key=lambda p: data_polarity[p][i])
                hold_polarity = min(EDGES, key=lambda p: data_polarity[p][i])
                data_max = data_polarity[setup_polarity][i]
                data_min = data_polarity[hold_polarity][i]
                txc = txc_edges[clock_edge][i]
                setup.append(txc + 2.0 - data_max - 1.0)
                hold.append(4.0 + data_min - txc - 2.0 - 1.0)
                setup_selected.append({"output_transition_polarity": setup_polarity, "delay_ns": data_max})
                hold_selected.append({"output_transition_polarity": hold_polarity, "delay_ns": data_min})
            signal_edges[clock_edge] = {
                "setup_vs_txc_clock_edge_ns_min_typ_max": setup,
                "hold_vs_next_opposite_txc_clock_launch_ns_min_typ_max": hold,
                "setup_worst_data_transition_by_corner": setup_selected,
                "hold_worst_data_transition_by_corner": hold_selected,
                "opposite_txc_clock_edge_for_next_beat": "fall" if clock_edge == "rise" else "rise",
                "corner_order": list(CORNERS),
            }
        signal_results[signal] = signal_edges

    return {
        "schema": "rgmii_same_sdf_corner_relative_audit_v1",
        "status": "CONDITIONAL_NOMINAL",
        "overall_physical_signoff": False,
        "subject": f"Routed SDF {audit.get('source')}; conditional diagnostic, not board signoff",
        "probe_evidence_sdf_hash_verified": probe_evidence is not None,
        "input_sdf": {
            "path": audit.get("source"),
            "sha256": audit.get("sha256"),
            "mtime_utc": audit.get("mtime"),
            "header": audit.get("header"),
            "triplet_order": "min:typ:max",
        },
        "probe_evidence": probe_evidence,
        "method": {
            "same_corner_pairing": "For each SDF corner index, pair TXC and TXD/CTL delays from that same index; no cross-corner min/max combination.",
            "sdf_transition_semantics": "SDF rise/fall identify output-transition polarity, not the DDR clock edge that launches a data beat. For each port and corner, setup uses max(data rise, data fall) and hold uses min(data rise, data fall).",
            "half_ui_ns": 4.0,
            "setup_formula": "TXC_this_clock_edge + PHY_nominal_delay - max(DATA_rise_transition, DATA_fall_transition) - PHY_setup",
            "hold_formula": "half_UI + min(DATA_rise_transition, DATA_fall_transition) - TXC_this_clock_edge - PHY_nominal_delay - PHY_hold",
            "corners": list(CORNERS),
        },
        "assumptions": {
            "board_data_minus_clock_skew_ns": 0.0,
            "board_skew_is_assumed_zero_not_measured": True,
            "txc_rise_fall_treated_as_clock_edges": True,
            "gigabit_txc_oddr_d0_1_d1_0_trace_proof": "NOT_CHECKED",
            "phy_txdly_ns": 2.0,
            "phy_txdly_is_exact_nominal_assumption_not_a_min_max_spec": True,
            "phy_setup_ns": 1.0,
            "phy_hold_ns": 1.0,
            "phy_setup_hold_are_nominal_assumptions_for_this_relative_diagnostic": True,
        },
        "fpga_path_delays_ns": {
            "corner_order": list(CORNERS),
            "txc": {edge: txc_edges[edge] for edge in EDGES},
            "data_outputs": {
                signal: {
                    edge: finite_triplet(mapped[signal]["transitions"][edge]["fpga_total_to_output"], f"{signal}/{edge}")
                    for edge in EDGES
                }
                for signal in SIGNALS
            },
        },
        "results": signal_results,
        "limitations": [
            "TXC and data values are FPGA-only routed delays from the isolated probe SDF, not extracted PCB delays.",
            "Zero PCB skew and exact 2 ns PHY delay are explicit assumptions; RTL8211F TXDLY has no published min/max corner bound in the consulted datasheet.",
            "The result is not tied to the constrained main build and is never a physical board PASS/signoff.",
            "SDF transition-polarity arcs do not identify data-beat launch-clock polarity; reported data bounds are worst-polarity envelopes per port/corner.",
            "Treating TXC output rise/fall as clock edges is conditional on the gigabit TXC ODDR data constants; this script does not prove D0=1/D1=0 from the netlist.",
        ],
    }


def unresolved_report(sdf: Path, reason: str) -> dict[str, Any]:
    return {
        "schema": "rgmii_same_sdf_corner_relative_audit_v1",
        "status": "UNRESOLVED",
        "overall_physical_signoff": False,
        "input_sdf_path": str(sdf.resolve()),
        "validation_error": reason,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sdf", type=Path, default=DEFAULT_SDF)
    parser.add_argument("--probe-evidence", type=Path, default=DEFAULT_PROBE)
    parser.add_argument("--out", type=Path, default=DEFAULT_OUT)
    parser.add_argument("--stdout", action="store_true", help="print JSON without writing the output file")
    args = parser.parse_args()
    try:
        audit = audit_file(args.sdf.resolve())
        evidence = json.loads(args.probe_evidence.read_text(encoding="utf-8")) if args.probe_evidence.is_file() else None
        report = analyze_audit(audit, evidence)
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        report = unresolved_report(args.sdf, str(exc))
        if not args.stdout:
            args.out.parent.mkdir(parents=True, exist_ok=True)
            args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        print(json.dumps(report, indent=2))
        return 2
    if not args.stdout:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(report, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
