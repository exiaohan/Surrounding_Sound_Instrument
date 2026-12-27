#!/usr/bin/env python3
"""Fail-closed validation of an RGMII forwarded-clock SDF/SDC model.

This checks artifact identity, TXC routed-arc calibration, the conservative
same-corner clock-latency envelope, and conditional PHY budget arithmetic.
It never reports physical board signoff.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import re
import sys
from pathlib import Path
from typing import Any

from audit_rgmii_sdf import audit_file, balanced_end, norm


PORTS = ("rgmii_txd[0]", "rgmii_txd[1]", "rgmii_txd[2]", "rgmii_txd[3]", "rgmii_tx_ctl")
TXC_OBUF = "rgmii_txc_obuf"
TXC_ODDR_SUFFIX = "U_ODDR_clk"
EXPECTED_DEVICE = "GW5AT-LV60PG484AC1/I0"
EXPECTED_IO = {
    "rgmii_txc": ("F20", "LVCMOS33"), "rgmii_tx_ctl": ("F21", "LVCMOS33"),
    "rgmii_txd[0]": ("D21", "LVCMOS33"), "rgmii_txd[1]": ("E21", "LVCMOS33"),
    "rgmii_txd[2]": ("D22", "LVCMOS33"), "rgmii_txd[3]": ("E22", "LVCMOS33"),
}
HEADER_KEYS = ("sdfversion", "design", "voltage", "process", "temperature", "timescale")


class CheckError(ValueError):
    pass


def sha(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def parse_sdf(path: Path) -> dict[str, Any]:
    raw = path.read_bytes()
    data = raw.decode("latin1")
    cells: dict[str, dict[str, Any]] = {}
    position = 0
    while True:
        start = data.find("(CELL", position)
        if start < 0:
            break
        end = balanced_end(data, start)
        block = data[start:end]
        head = re.search(r'\(CELL\s*\(CELLTYPE\s+"([^\"]+)"\)\s*\(INSTANCE\s+([^\s)]+)\)', block, re.S)
        if head:
            instance = norm(head.group(2))
            arcs: dict[tuple[str, str], list[tuple[float, float, float]]] = {}
            for match in re.finditer(r"\(IOPATH\s+([^\s()]+)\s+([^\s()]+)", block):
                expr = block[match.start():balanced_end(block, match.start())]
                triplets = [tuple(float(v) for v in groups) for groups in re.findall(
                    r"\(?\s*(-?\d+(?:\.\d+)?)\s*:\s*(-?\d+(?:\.\d+)?)\s*:\s*(-?\d+(?:\.\d+)?)\s*\)?", expr)]
                arcs[(match.group(1), match.group(2))] = triplets
            if instance in cells:
                raise CheckError(f"duplicate SDF cell instance: {instance}")
            cells[instance] = {"type": head.group(1), "arcs": arcs}
        position = end
    interconnects: list[tuple[str, str, tuple[float, float, float]]] = []
    for match in re.finditer(r"\(INTERCONNECT\s+([^\s()]+)\s+([^\s()]+)\s+\(([^()]*)\)\s*\)", data, re.S):
        nums = re.findall(r"-?\d+(?:\.\d+)?", match.group(3))
        if len(nums) == 3:
            interconnects.append((norm(match.group(1)), norm(match.group(2)), tuple(map(float, nums))))
    header = {}
    for key in ("SDFVERSION", "DESIGN", "VOLTAGE", "PROCESS", "TEMPERATURE", "TIMESCALE"):
        found = re.search(r"\(" + key + r"\s+(\"[^\"]*\"|[^)]+)\)", data[:8192])
        if found:
            header[key.lower()] = found.group(1).strip().strip('"')
    comment = raw[:4096].decode("latin1", errors="replace")
    pn = re.search(r"Part Number:\s*([^\r\n]+)", comment, re.I)
    dv = re.search(r"Device:\s*([^\r\n]+)", comment, re.I)
    return {"path": str(path.resolve()), "sha256": sha(path), "cells": cells,
            "interconnects": interconnects, "header": header,
            "part_number": pn.group(1).strip() if pn else None,
            "device": dv.group(1).strip() if dv else None}


def one_route(sdf: dict[str, Any], src: str, dst: str, label: str) -> tuple[float, float, float]:
    matches = [delay for a, b, delay in sdf["interconnects"] if a == src and b == dst]
    if len(matches) != 1:
        raise CheckError(f"{label}: expected exactly one interconnect, found {len(matches)}")
    return matches[0]


def txc_path(sdf: dict[str, Any]) -> dict[str, Any]:
    obuf_candidates = [name for name, cell in sdf["cells"].items()
                       if name.split("/")[-1] == TXC_OBUF and cell["type"] == "OBUF"]
    if len(obuf_candidates) != 1:
        raise CheckError(f"TXC OBUF cell count is {len(obuf_candidates)}")
    obuf = obuf_candidates[0]
    q_routes = [(src, delay) for src, dst, delay in sdf["interconnects"] if dst == obuf + "/I"]
    if len(q_routes) != 1:
        raise CheckError(f"TXC OBUF input route count is {len(q_routes)}")
    qsrc, qnet = q_routes[0]
    if not qsrc.endswith("/Q0"):
        raise CheckError(f"TXC OBUF is driven by {qsrc}, expected ODDR Q0")
    oddr = qsrc[:-3]
    if oddr.split("/")[-1] != TXC_ODDR_SUFFIX:
        raise CheckError(f"TXC ODDR instance is {oddr}")
    clknet = one_route(sdf, "u_pll_video/PLL_inst/CLKOUT3", oddr + "/CLK", "CLKOUT3->TXC ODDR CLK")
    oddr_cell = sdf["cells"].get(oddr)
    obuf_cell = sdf["cells"].get(obuf)
    if not oddr_cell or oddr_cell["type"] != "ODDR" or not obuf_cell:
        raise CheckError("TXC route cell type does not resolve to ODDR -> OBUF")
    clkq = oddr_cell["arcs"].get(("CLK", "Q0"), [])
    io = obuf_cell["arcs"].get(("I", "O"), [])
    missing = []
    if len(clkq) != 2:
        missing.append(f"ODDR CLK->Q0 rise/fall arcs count={len(clkq)}")
    if len(io) != 1:
        missing.append(f"OBUF I->O arc count={len(io)}")
    totals = {}
    for i, edge in enumerate(("rise", "fall")):
        totals[edge] = ([clknet[j] + clkq[i][j] + qnet[j] + io[0][j] for j in range(3)]
                        if len(clkq) == 2 and len(io) == 1 else None)
    return {"oddr": oddr, "obuf": obuf, "clock_route_min_typ_max": list(clknet),
            "oddr_type": oddr_cell["type"], "obuf_type": obuf_cell["type"],
            "raw_oddr_clk_q0_arcs": [list(x) for x in clkq], "raw_obuf_i_o_arcs": [list(x) for x in io[0:1]],
            "oddr_clk_q0_rise_min_typ_max": list(clkq[0]) if len(clkq) > 0 else None,
            "oddr_clk_q0_fall_min_typ_max": list(clkq[1]) if len(clkq) > 1 else None,
            "q0_to_obuf_i_min_typ_max": list(qnet), "obuf_i_o_min_typ_max": list(io[0]) if len(io) == 1 else None,
            "total_fpga_txc_rise_min_typ_max": totals["rise"],
            "total_fpga_txc_fall_min_typ_max": totals["fall"], "complete": not missing,
            "missing_or_ambiguous_arcs": missing}


def parse_cst(path: Path) -> dict[str, dict[str, Any]]:
    text = path.read_text(encoding="utf-8", errors="replace")
    result: dict[str, dict[str, Any]] = {}
    for m in re.finditer(r'IO_LOC\s+"([^\"]+)"\s+([^;]+);', text):
        port, loc = m.group(1), m.group(2).strip()
        row = result.setdefault(port, {"io_loc": None, "attributes": {}})
        if row["io_loc"] is not None and row["io_loc"] != loc:
            raise CheckError(f"conflicting IO_LOC declarations for {port}: {row['io_loc']} vs {loc}")
        row["io_loc"] = loc
    for m in re.finditer(r'IO_PORT\s+"([^\"]+)"\s+([^;]+);', text):
        port = m.group(1)
        attrs = {key.upper(): value for key, value in re.findall(r"([A-Za-z_]+)\s*=\s*([^\s;]+)", m.group(2))}
        row = result.setdefault(port, {"io_loc": None, "attributes": {}})
        for key, value in attrs.items():
            if key in row["attributes"] and row["attributes"][key] != value:
                raise CheckError(f"conflicting IO_PORT {key} declarations for {port}")
            row["attributes"][key] = value
    return result


def parse_vo(path: Path) -> dict[str, Any]:
    text = path.read_text(encoding="latin1")
    obufs = re.findall(r"\bOBUF\s+([^\s(]+)\s*\(\s*\.I\(([^)]*)\)\s*,\s*\.O\(([^)]*)\)", text, re.S)
    oddrs = {}
    for match in re.finditer(r"\bODDR\s+([^\s(]+)\s*\(", text):
        inst = match.group(1).lstrip("\\")
        start = text.find("(", match.start())
        end = balanced_end(text, start)
        block = text[start:end]
        pins = {p: re.search(r"\." + p + r"\(([^)]*)\)", block).group(1).strip()
                for p in ("D0", "D1", "CLK", "TX", "Q0", "Q1")
                if re.search(r"\." + p + r"\(([^)]*)\)", block)}
        oddrs[inst] = pins
    return {"obufs": {n: {"i": i.strip(), "o": o.strip()} for n, i, o in obufs}, "oddrs": oddrs,
            "txc_oddr_params": {key: re.findall(r"defparam\s+[^;]*?U_ODDR_clk\s*\." + key + r"\s*=\s*([^;]+);", text)
                                 for key in ("INIT", "TXCLK_POL")}}


def verify_vo(target: Path, reference: Path) -> dict[str, Any]:
    t, r = parse_vo(target), parse_vo(reference)
    t_obuf, r_obuf = t["obufs"].get(TXC_OBUF), r["obufs"].get(TXC_OBUF)
    if not t_obuf or not r_obuf or t_obuf["o"].strip() != "rgmii_txc" or r_obuf["o"].strip() != "rgmii_txc":
        raise CheckError(f"VO TXC OBUF does not terminate at rgmii_txc: target={t_obuf}, reference={r_obuf}")
    find = lambda vo: [(name, pins) for name, pins in vo["oddrs"].items() if name.endswith(TXC_ODDR_SUFFIX)]
    to, ro = find(t), find(r)
    if len(to) != 1 or len(ro) != 1:
        raise CheckError(f"VO TXC ODDR structure/config differs: target={to}, reference={ro}")
    for side, oddr, obuf in (("target", to[0][1], t_obuf), ("reference", ro[0][1], r_obuf)):
        if oddr.get("Q0", "").strip() != obuf["i"].strip():
            raise CheckError(f"VO {side} TXC ODDR Q0 does not drive its TXC OBUF input")
        if oddr.get("TX", "").strip() not in ("VCC", "1'b1"):
            raise CheckError(f"VO {side} TXC ODDR TX pin is not tied high")
        if not oddr.get("CLK") or oddr["CLK"].strip() in ("VCC", "GND", "1'b0", "1'b1"):
            raise CheckError(f"VO {side} TXC ODDR CLK pin is not driven by a clock net")
        if any(not oddr.get(p) or oddr[p].strip() in ("VCC", "GND", "1'b0", "1'b1") for p in ("D0", "D1")):
            raise CheckError(f"VO {side} TXC ODDR D0/D1 data drivers are missing or constant")
    if t["txc_oddr_params"] != r["txc_oddr_params"]:
        raise CheckError("VO TXC ODDR INIT/TXCLK_POL differs")
    return {"status": "MATCH", "target_txc_oddr_instance": to[0][0],
            "reference_txc_oddr_instance": ro[0][0], "target_pins": to[0][1],
            "reference_pins": ro[0][1], "internal_data_nets_compared_by_name": False,
            "txc_oddr_params": t["txc_oddr_params"], "target_txc_obuf": t_obuf,
            "reference_txc_obuf": r_obuf}


def verify_sdc(path: Path, slow_name: str, fast_name: str) -> dict[str, Any]:
    text = path.read_text(encoding="utf-8", errors="replace")
    commands = [line.strip() for line in text.splitlines() if line.strip() and not line.lstrip().startswith("//")]
    if any(re.match(r"set_operating_conditions\b", line) for line in commands):
        raise CheckError("SDC has set_operating_conditions override; expected inherited default setup-slow/hold-fast")
    found: dict[str, dict[str, float]] = {slow_name: {}, fast_name: {}}
    for line in commands:
        if not re.match(r"set_clock_latency\s+-source\b", line):
            continue
        m = re.search(r"set_clock_latency\s+-source\s+(?:(?:-(rise|fall))\s+)?([-+\d.eE]+)\s+"
                      r"\[get_ports\s+\{([^}]+)\}\]\s+-clock\s+\[get_clocks\s+\{([^}]+)\}\]", line)
        clock_match = re.search(r"-clock\s+\[get_clocks\s+\{([^}]+)\}\]", line)
        if not m:
            if clock_match and clock_match.group(1) in found:
                raise CheckError(f"malformed source latency command for {clock_match.group(1)}: {line}")
            continue
        edge, raw_val, port, clock = m.group(1) or "both", m.group(2), m.group(3), m.group(4)
        if clock in found:
            if port != "rgmii_txc":
                raise CheckError(f"{clock} source latency must be applied to rgmii_txc, got {port}")
            val = float(raw_val)
            if not math.isfinite(val):
                raise CheckError(f"{clock} source latency must be finite")
            edges = ("rise", "fall") if edge == "both" else (edge,)
            for target_edge in edges:
                if target_edge in found[clock]:
                    raise CheckError(f"duplicate {clock} {target_edge} source latency")
                found[clock][target_edge] = val
    for clock, edges in found.items():
        if set(edges) != {"rise", "fall"}:
            raise CheckError(f"SDC {clock} requires rise and fall source latency: {edges}")
    clock_lines = {name: [line for line in commands if re.search(r"create_generated_clock\b", line)
                          and re.search(r"-name\s+" + re.escape(name) + r"(?:\s|$)", line)]
                   for name in (slow_name, fast_name)}
    for name in (slow_name, fast_name):
        if len(clock_lines[name]) != 1:
            raise CheckError(f"SDC requires exactly one generated clock named {name}")
        line = clock_lines[name][0]
        required = ("-master_clock ethernet_gtx", "-edges {1 2 3}", "-edge_shift {2 2 2}", "[get_ports {rgmii_txc}]")
        if any(token not in line for token in required) or (name == fast_name) != ("-add" in line.split()):
            raise CheckError(f"SDC generated clock {name} does not preserve same-phase +2 ns alias construction")
    output_lines = [line for line in commands if re.match(r"set_output_delay\b", line)]
    signature = []
    for line in output_lines:
        m = re.search(r"-clock\s+([^\s]+).*?-(max|min)\s+([-+\d.eE]+)", line)
        if not m or m.group(1) not in (slow_name, fast_name) or "[get_ports {rgmii_txd[*] rgmii_tx_ctl}]" not in line:
            raise CheckError("SDC output_delay has an unexpected alias or output collection")
        if "-add_delay" not in line:
            raise CheckError("SDC output_delay must use -add_delay for alias accumulation")
        signature.append((m.group(1), "clock_fall" in line, m.group(2), float(m.group(3))))
    wanted = {(clock, fall, bound, value) for clock in (slow_name, fast_name)
              for fall in (False, True) for bound, value in (("max", 1.0), ("min", -1.0))}
    if len(signature) != 8 or set(signature) != wanted:
        raise CheckError(f"SDC needs 8 complete alias output_delay constraints, found {signature}")
    return {"status": "PENDING_COVERAGE", "slow_alias": slow_name,
            "slow_source_latency_ns": found[slow_name],
            "fast_alias": fast_name, "fast_source_latency_ns": found[fast_name],
            "operating_conditions_override": False, "generated_clock_aliases": "same phase, +2 ns edge shift; fast uses -add",
            "output_delay_commands": len(output_lines), "output_delay_validation": "8 alias/edge/max/min constraints"}


def verify_gtx_clock(target_sdc: Path, reference_sdc: Path) -> dict[str, Any]:
    def extract(path: Path) -> dict[str, Any]:
        lines = [line.strip() for line in path.read_text(encoding="utf-8", errors="replace").splitlines()
                 if line.strip() and not line.lstrip().startswith("//")]
        clocks = [line for line in lines if re.match(r"create_clock\b", line)
                  and re.search(r"-name\s+ethernet_gtx(?:\s|$)", line)]
        if len(clocks) != 1:
            raise CheckError(f"{path}: expected one ethernet_gtx PLL output clock definition")
        line = clocks[0]
        period = re.search(r"-period\s+([-+\d.eE]+)", line)
        waveform = re.search(r"-waveform\s+\{([^}]+)\}", line)
        source = re.search(r"\[get_pins\s+\{([^}]+)\}\]", line)
        if not period or not waveform or not source:
            raise CheckError(f"{path}: ethernet_gtx period/waveform/PLL pin missing")
        if source.group(1) != "u_pll_video/PLL_inst/CLKOUT3":
            raise CheckError(f"{path}: ethernet_gtx is not sourced from PLLA CLKOUT3")
        values = [float(x) for x in re.findall(r"[-+]?\d+(?:\.\d+)?", waveform.group(1))]
        if len(values) != 2 or not all(math.isfinite(x) for x in values):
            raise CheckError(f"{path}: invalid ethernet_gtx waveform")
        return {"period_ns": float(period.group(1)), "waveform_ns": values, "pll_output": source.group(1)}
    target, reference = extract(target_sdc), extract(reference_sdc)
    if target != reference or target["period_ns"] != 8.0 or target["waveform_ns"] != [0.0, 4.0]:
        raise CheckError(f"PLLA CLKOUT3/ethernet_gtx frequency or phase changed: target={target}, reference={reference}")
    return {"status": "MATCH", "target": target, "reference": reference,
            "frequency_mhz": 1000.0 / target["period_ns"]}


def extract_data_delays(sdf_path: Path) -> dict[str, dict[str, list[float]]]:
    audited = audit_file(sdf_path)
    rows = audited.get("outputs", [])
    result = {}
    for port in PORTS:
        name = {"rgmii_txd[0]": "rgmii_txd_0_obuf", "rgmii_txd[1]": "rgmii_txd_1_obuf",
                "rgmii_txd[2]": "rgmii_txd_2_obuf", "rgmii_txd[3]": "rgmii_txd_3_obuf",
                "rgmii_tx_ctl": "rgmii_tx_ctl_obuf"}[port]
        matches = [row for row in rows if row.get("obuf_instance", "").split("/")[-1] == name]
        if len(matches) != 1 or matches[0].get("status") != "ARCS_PRESENT":
            raise CheckError(f"{port}: complete PLL->ODDR->OBUF SDF route not available")
        byedge = {x["edge"]: x.get("fpga_total_to_output") for x in matches[0]["transitions"]}
        if set(byedge) != {"rise", "fall"} or any(not isinstance(byedge[e], (list, tuple)) or len(byedge[e]) != 3 for e in byedge):
            raise CheckError(f"{port}: rise/fall SDF output-transition arcs missing")
        result[port] = {edge: [float(x) for x in byedge[edge]] for edge in ("rise", "fall")}
    return result


def run_check(*, target_sdf: Path, target_vo: Path, target_cst: Path, target_sdc: Path,
              reference_sdf: Path, reference_vo: Path, reference_cst: Path, reference_sdc: Path,
              reference_evidence: Path,
              slow_alias: str = "rgmii_tx_slow", fast_alias: str = "rgmii_tx_fast") -> dict[str, Any]:
    inputs = {k: {"path": str(p.resolve()), "sha256": sha(p)} for k, p in {
        "target_sdf": target_sdf, "target_vo": target_vo, "target_cst": target_cst,
        "target_sdc": target_sdc, "reference_sdf": reference_sdf,
        "reference_vo": reference_vo, "reference_cst": reference_cst,
        "reference_sdc": reference_sdc, "reference_evidence": reference_evidence}.items()}
    report: dict[str, Any] = {"schema": "rgmii_forwarded_clock_model_v1", "status": "UNRESOLVED",
        "physical_signoff": False, "inputs": inputs, "checks": {}, "limitations": [
        "SDF delays cover FPGA routes and cells only; board skew and PHY delay corners are not established.",
        "Nominal budget uses 2 ns PHY delay, 1 ns setup/hold, 35 ps uncertainty, and zero PCB skew as assumptions.",
        "A conditional timing margin is informational and never physical board signoff."]}
    ts, rs = parse_sdf(target_sdf), parse_sdf(reference_sdf)
    evidence = json.loads(reference_evidence.read_text(encoding="utf-8"))
    provenance = evidence.get("probe_file_hashes_and_mtime_utc", {})
    provenance_expected = {
        "output_sdf": inputs["reference_sdf"]["sha256"],
        "output_vo": inputs["reference_vo"]["sha256"],
        "input_cst": inputs["reference_cst"]["sha256"],
        "modified_sdc": inputs["reference_sdc"]["sha256"],
    }
    provenance_actual = {"output_sdf": provenance.get("output_sdf"), "output_vo": provenance.get("output_vo"),
                         "input_cst": evidence.get("archived_inputs", {}).get("cst_sha256"),
                         "modified_sdc": provenance.get("modified_sdc")}
    if provenance_actual != provenance_expected:
        raise CheckError(f"reference calibration files do not match probe evidence hashes: expected={provenance_expected}, evidence={provenance_actual}")
    report["checks"]["reference_provenance"] = {"status": "MATCH", "evidence_sha256": inputs["reference_evidence"]["sha256"],
        "verified_hash_fields": provenance_expected}
    issues: list[str] = []
    report["checks"]["device_and_sdf_header"] = {"target_device": ts["part_number"], "target_device_family": ts["device"],
        "reference_device": rs["part_number"], "reference_device_family": rs["device"],
        "target_sdf_header": ts["header"], "reference_sdf_header": rs["header"]}
    if ts["part_number"] != EXPECTED_DEVICE or rs["part_number"] != EXPECTED_DEVICE or ts["device"] != rs["device"]:
        issues.append("target/reference SDF device header mismatch or unexpected device")
    header_diffs = [k for k in HEADER_KEYS if ts["header"].get(k) != rs["header"].get(k)]
    if header_diffs:
        issues.append("target/reference SDF header mismatch: " + ", ".join(header_diffs))
    report["checks"]["device_and_sdf_header"]["status"] = "MATCH" if not issues else "MISMATCH"

    tc, rc = parse_cst(target_cst), parse_cst(reference_cst)
    cst_detail = {}
    cst_errors = []
    for port, expected in EXPECTED_IO.items():
        target_port, ref_port = tc.get(port, {}), rc.get(port, {})
        target_attrs, ref_attrs = target_port.get("attributes", {}), ref_port.get("attributes", {})
        target_key = (target_port.get("io_loc"), target_attrs.get("IO_TYPE"))
        ref_key = (ref_port.get("io_loc"), ref_attrs.get("IO_TYPE"))
        conflicts = {key: (target_attrs.get(key), ref_attrs.get(key)) for key in target_attrs.keys() | ref_attrs.keys()
                     if target_attrs.get(key) != ref_attrs.get(key)}
        if target_key != expected or ref_key != expected or conflicts:
            cst_errors.append(f"{port}: target={target_port}, reference={ref_port}, expected_io_loc_type={expected}")
        cst_detail[port] = {"expected_io_loc": expected[0], "expected_io_type": expected[1],
                            "target": target_port, "reference": ref_port,
                            "conflicting_attributes": conflicts,
                            "undeclared_or_conflicting_attributes": conflicts,
                            "all_io_attributes_match": not conflicts}
    if cst_errors:
        issues.append("CST IOLOC/IO_TYPE mismatch: " + "; ".join(cst_errors))
    report["checks"]["cst_io"] = {"status": "MATCH" if not cst_errors else "MISMATCH", "ports": cst_detail}
    try:
        report["checks"]["vo_structure"] = verify_vo(target_vo, reference_vo)
    except CheckError as exc:
        report["checks"]["vo_structure"] = {"status": "MISMATCH", "detail": str(exc)}
        issues.append(str(exc))
    try:
        report["checks"]["sdc_envelope"] = verify_sdc(target_sdc, slow_alias, fast_alias)
    except CheckError as exc:
        report["checks"]["sdc_envelope"] = {"status": "MISMATCH", "detail": str(exc)}
        issues.append(str(exc))
    try:
        report["checks"]["gtx_clock_definition"] = verify_gtx_clock(target_sdc, reference_sdc)
    except CheckError as exc:
        report["checks"]["gtx_clock_definition"] = {"status": "MISMATCH", "detail": str(exc)}
        issues.append(str(exc))

    target_txc, ref_txc = txc_path(ts), txc_path(rs)
    report["checks"]["reference_txc_calibration"] = ref_txc
    # Use target routed interconnects and the separately calibrated same-device
    # cell arcs. Zero/missing target cell arcs are tool annotation omissions;
    # contradictory nonzero raw target cell arcs fail closed.
    if not ref_txc["complete"]:
        raise CheckError("reference TXC calibration SDF lacks a complete ODDR/OBUF arc set")
    if (target_txc["oddr_type"], target_txc["obuf_type"]) != (ref_txc["oddr_type"], ref_txc["obuf_type"]):
        raise CheckError("target and calibration TXC primitive cell types differ")
    vo_check = report["checks"].get("vo_structure", {})
    if (target_txc["oddr"].split("/")[-1] != vo_check.get("target_txc_oddr_instance", "").split("/")[-1]
            or ref_txc["oddr"].split("/")[-1] != vo_check.get("reference_txc_oddr_instance", "").split("/")[-1]
            or target_txc["obuf"].split("/")[-1] != TXC_OBUF or ref_txc["obuf"].split("/")[-1] != TXC_OBUF):
        issues.append("SDF TXC cell instances do not map to the target/reference VO ODDR->OBUF structure")
    cell_fields = ("oddr_clk_q0_rise_min_typ_max", "oddr_clk_q0_fall_min_typ_max", "obuf_i_o_min_typ_max")
    cell_arc_tolerance = 0.001
    borrowed, observed, contradictions = [], [], []
    arc_deltas = {}
    for field in cell_fields:
        raw = target_txc.get(field)
        calibration = ref_txc[field]
        if raw is None or (raw and all(abs(x) <= 1e-12 for x in raw)):
            borrowed.append(field)
        elif len(raw) == len(calibration) and all(abs(a - b) <= cell_arc_tolerance + 1e-9 for a, b in zip(raw, calibration)):
            observed.append(field)
            arc_deltas[field] = [round(a - b, 9) for a, b in zip(raw, calibration)]
        else:
            contradictions.append(field)
    if contradictions:
        issues.append("nonzero target TXC cell arcs contradict calibration: " + ", ".join(contradictions))
    reconstructed = {
        "clock_route_min_typ_max": target_txc["clock_route_min_typ_max"],
        "oddr_clk_q0_rise_min_typ_max": ref_txc["oddr_clk_q0_rise_min_typ_max"],
        "oddr_clk_q0_fall_min_typ_max": ref_txc["oddr_clk_q0_fall_min_typ_max"],
        "q0_to_obuf_i_min_typ_max": target_txc["q0_to_obuf_i_min_typ_max"],
        "obuf_i_o_min_typ_max": ref_txc["obuf_i_o_min_typ_max"],
    }
    for polarity, qkey in (("rise", "oddr_clk_q0_rise_min_typ_max"), ("fall", "oddr_clk_q0_fall_min_typ_max")):
        reconstructed[f"total_fpga_txc_{polarity}_min_typ_max"] = [
            reconstructed["clock_route_min_typ_max"][i] + reconstructed[qkey][i]
            + reconstructed["q0_to_obuf_i_min_typ_max"][i] + reconstructed["obuf_i_o_min_typ_max"][i]
            for i in range(3)]
    slow_recommend = math.floor(min(reconstructed["total_fpga_txc_rise_min_typ_max"][2],
                                    reconstructed["total_fpga_txc_fall_min_typ_max"][2]) * 1000.0 + 1e-9) / 1000.0
    fast_recommend = math.ceil(max(reconstructed["total_fpga_txc_rise_min_typ_max"][0],
                                   reconstructed["total_fpga_txc_fall_min_typ_max"][0]) * 1000.0 - 1e-9) / 1000.0
    sdc_check = report["checks"].get("sdc_envelope", {})
    slow_applied = sdc_check.get("slow_source_latency_ns")
    fast_applied = sdc_check.get("fast_source_latency_ns")
    coverage_available = (isinstance(slow_applied, dict) and isinstance(fast_applied, dict)
                          and set(slow_applied) == {"rise", "fall"}
                          and set(fast_applied) == {"rise", "fall"})
    slow_covered = (coverage_available and
                    all(slow_applied[edge] <= slow_recommend + 1e-9 for edge in ("rise", "fall")))
    fast_covered = (coverage_available and
                    all(fast_applied[edge] >= fast_recommend - 1e-9 for edge in ("rise", "fall")))
    envelope_covered = bool(slow_covered and fast_covered)
    report["checks"]["recommended_latency_bounds"] = {
        "slow_setup_both_edges_ns": slow_recommend, "fast_hold_both_edges_ns": fast_recommend,
        "applied_slow_source_latency_ns": slow_applied,
        "applied_fast_source_latency_ns": fast_applied,
        "slow_coverage_rule": "each applied slow source latency <= derived slow recommendation",
        "fast_coverage_rule": "each applied fast source latency >= derived fast recommendation",
        "slow_covered": bool(slow_covered), "fast_covered": bool(fast_covered),
        "status": "COVERED" if envelope_covered else "UNDER_COVERED",
        "derivation": "slow=floor(min(TXC rise/fall max) to 1 ps); fast=ceil(max(TXC rise/fall min) to 1 ps), using target NETs and calibrated same-device cell arcs"}
    if coverage_available:
        sdc_check["status"] = "MATCH" if envelope_covered else "MISMATCH"
    if not envelope_covered:
        issues.append("applied SDC source latency does not conservatively cover the target NET-derived TXC envelope")
    reconstructed.update({"status": "RECONSTRUCTED_FROM_TARGET_NETS_AND_CALIBRATED_CELL_ARCS",
        "raw_target_sdf_txc_arcs_complete": target_txc["complete"],
        "borrowed_cell_arcs": borrowed, "target_cell_arcs_observed_and_matching": observed,
        "nonzero_target_cell_arc_contradictions": contradictions,
        "cell_arc_comparison_tolerance_ns": cell_arc_tolerance, "observed_target_minus_calibration_ns": arc_deltas,
        "target_sdf_sha256": inputs["target_sdf"]["sha256"],
        "calibration_sdf_sha256": inputs["reference_sdf"]["sha256"],
        "calibration_vo_sha256": inputs["reference_vo"]["sha256"]})
    report["checks"]["target_txc_reconstructed"] = reconstructed
    report["checks"]["txc_route_calibration"] = {"status": "MATCH" if not contradictions else "MISMATCH",
        "target_routes_used": ["PLL_inst/CLKOUT3->TXC ODDR CLK", "TXC ODDR Q0->OBUF I"],
        "cell_arcs_borrowed_from_reference": borrowed,
        "nonzero_matching_target_arcs": observed, "contradictory_nonzero_target_arcs": contradictions,
        "cell_arc_comparison_tolerance_ns": cell_arc_tolerance,
        "reference_cell_arcs_complete": ref_txc["complete"]}

    data = extract_data_delays(target_sdf)
    budget_calibrated = not issues and not contradictions and coverage_available
    budgets = {}
    applied_slow_for_setup = min(slow_applied.values()) if coverage_available else None
    applied_fast_for_hold = max(fast_applied.values()) if coverage_available else None
    for port, edges in data.items():
        data_max = max(edges["rise"][2], edges["fall"][2])
        data_min = min(edges["rise"][0], edges["fall"][0])
        setup = (applied_slow_for_setup + 2.0 - 1.0 - 0.035 - data_max
                 if applied_slow_for_setup is not None else None)
        hold = (4.0 + data_min - applied_fast_for_hold - 2.0 - 1.0 - 0.035
                if applied_fast_for_hold is not None else None)
        budgets[port] = {"data_rise_min_typ_max_ns": edges["rise"], "data_fall_min_typ_max_ns": edges["fall"],
            "worst_data_max_ns": data_max, "worst_data_min_ns": data_min,
            "conditional_setup_margin_ns": round(setup, 9) if setup is not None else None,
            "conditional_hold_margin_ns": round(hold, 9) if hold is not None else None,
            "budget_is_calibrated": budget_calibrated}
    report["checks"]["nominal_phy_budget"] = {"assumptions": {"phy_delay_ns": 2.0, "setup_ns": 1.0,
        "hold_ns": 1.0, "clock_uncertainty_ns": 0.035, "board_skew_ns": 0.0,
        "half_ui_ns": 4.0, "applied_slow_source_latency_ns": slow_applied,
        "applied_fast_source_latency_ns": fast_applied,
        "effective_slow_latency_for_setup_ns": applied_slow_for_setup,
        "effective_fast_latency_for_hold_ns": applied_fast_for_hold},
        "ports": budgets, "status": "CONDITIONAL_ONLY" if budget_calibrated else "UNRESOLVED_MODEL_INPUTS"}
    negative = [port for port, row in budgets.items()
                if row["conditional_setup_margin_ns"] is not None and
                (row["conditional_setup_margin_ns"] < 0 or row["conditional_hold_margin_ns"] < 0)]
    if negative:
        issues.append("negative conditional nominal data setup/hold budget for: " + ", ".join(negative))
        report["checks"]["nominal_phy_budget"]["status"] = "FAIL_CONDITIONAL"
    report["status"] = "FAIL_CONDITIONAL" if negative else ("PASS_CONDITIONAL" if not issues else "UNRESOLVED")
    if issues:
        report["validation_errors"] = issues
    return report


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    for option in ("target-sdf", "target-vo", "target-cst", "target-sdc", "reference-sdf", "reference-vo", "reference-cst", "reference-sdc", "reference-evidence"):
        ap.add_argument("--" + option, required=True, type=Path)
    ap.add_argument("--slow-alias", default="rgmii_tx_slow")
    ap.add_argument("--fast-alias", default="rgmii_tx_fast")
    ap.add_argument("--out", type=Path)
    args = ap.parse_args(argv)
    try:
        report = run_check(**{key.replace("-", "_"): getattr(args, key.replace("-", "_")) for key in
            ("target-sdf", "target-vo", "target-cst", "target-sdc", "reference-sdf", "reference-vo", "reference-cst", "reference-sdc", "reference-evidence")},
            slow_alias=args.slow_alias, fast_alias=args.fast_alias)
        rc = 0 if report["status"] == "PASS_CONDITIONAL" else 2
    except (OSError, CheckError, ValueError, KeyError) as exc:
        report = {"schema": "rgmii_forwarded_clock_model_v1", "status": "UNRESOLVED",
                  "physical_signoff": False, "validation_error": str(exc)}
        rc = 2
    rendered = json.dumps(report, indent=2, sort_keys=True) + "\n"
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(rendered, encoding="utf-8")
    else:
        print(rendered, end="")
    return rc


if __name__ == "__main__":
    raise SystemExit(main())
