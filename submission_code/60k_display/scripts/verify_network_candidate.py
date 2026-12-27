"""Verify the frozen Ethernet candidate identity and all reported STA checks."""
import hashlib
import json
from pathlib import Path
import re
import sys
import xml.etree.ElementTree as ET

import check_timing

ROOT = Path(__file__).resolve().parents[1]
CANDIDATE = ROOT / "build" / "network_queue_candidate"
BASE = "60k_show_network_queue"


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    record = json.loads((CANDIDATE / "build_inputs.json").read_text(encoding="utf-8"))
    enabled = [entry.attrib["path"] for entry in
               ET.parse(CANDIDATE / "60k_show.gprj").findall("FileList/File")
               if entry.attrib.get("enable") == "1"]
    enabled += ["60k_show.gprj", "piano_map.mem", "piano_bar_map.mem", "build.tcl"]
    current = {p: sha(CANDIDATE / p) for p in enabled}
    if (record.get("stage") != "all" or record.get("exit_code") != 0
            or not record.get("inputs_unchanged") or not record.get("outputs_updated")
            or current != record.get("inputs_sha256")):
        raise RuntimeError("No unchanged-input complete build matching candidate sources")
    expected = {"impl/pnr/" + BASE + suffix for suffix in (".fs", "_tr_content.html")}
    if set(record.get("outputs_sha256", {})) != expected:
        raise RuntimeError("Incomplete output identity record")
    delivery = ROOT / "impl/pnr/60k_show_network_queue_871D.fs"
    for name, digest in record["outputs_sha256"].items():
        artifact = CANDIDATE / name
        if name.endswith(".fs") and not artifact.is_file():
            artifact = delivery
        if sha(artifact) != digest:
            raise RuntimeError("Changed build output: " + name)

    timing = (CANDIDATE / ("impl/pnr/" + BASE + "_tr_content.html")).read_text(encoding="utf-8")
    tables = check_timing._tables_by_anchor(timing)
    header = check_timing.header_violation_counts(timing)
    fmax = [{"clock": row[1], "constraint_mhz": check_timing._num(row[2]),
             "fmax_mhz": check_timing._num(row[3])}
            for row in tables.get("Max_Frequency_Report", [])]
    worst = {kind.lower(): check_timing._worst(tables.get(kind + "_Slack_Table", []))[0]
             for kind in ("Setup", "Hold", "Recovery", "Removal")}
    met = (header == {"setup": 0, "hold": 0} and bool(fmax)
           and all(value is not None and value >= 0 for value in worst.values())
           and all(row["constraint_mhz"] is not None and row["fmax_mhz"] is not None
                   and row["fmax_mhz"] >= row["constraint_mhz"] for row in fmax))
    report = (CANDIDATE / ("impl/pnr/" + BASE + ".rpt.txt")).read_text(encoding="utf-8", errors="replace")
    resources = {}
    for label in ("Logic", "Register", "BSRAM", "DSP", "I/O Port"):
        match = re.search(r"^\s*" + re.escape(label) + r"\s*\|\s*([\d.]+)/([\d.]+)", report, re.M)
        if match:
            resources[label] = {"used": float(match[1]), "available": float(match[2])}
    fs = delivery
    original_fs = CANDIDATE / ("impl/pnr/" + BASE + ".fs")
    if (not delivery.is_file()
            or sha(delivery) != record["outputs_sha256"]["impl/pnr/" + BASE + ".fs"]
            or (original_fs.is_file() and sha(original_fs) != sha(delivery))):
        raise RuntimeError("Named delivery bitstream is missing or differs from the built candidate")
    code = re.search(r"//UserCode:\s*(0x[0-9A-Fa-f]+)", fs.read_text(encoding="utf-8")[:1500])
    result = {"status": "reported_timing_met" if met else "failed_timing",
              "scope": "software_build_identity_and_sta",
              "hardware_validation_manifest": "build/validation/network_queue_release_871d.json",
              "source_identity_verified": True, "overall_reported_timing_met": met,
              "ddr_enabled": False,
              "user_code": code.group(1) if code else None, "bitstream_sha256": sha(fs),
              "pnr_resources": resources, "sta_header_violated_endpoints": header,
              "minimum_reported_slack_ns": worst, "fmax": fmax,
              "limitations": ["No spare BSRAM capacity.",
                              "RX timing margin is very small at the conservative 125 MHz constraint.",
                              "PR1014 clock routing warnings and board RGMII corners require verification.",
                              "This candidate retains the original BSRAM display and does not test DDR."]}
    summary_dir = ROOT / "build" / "validation"
    summary_dir.mkdir(parents=True, exist_ok=True)
    (summary_dir / "network_queue_build_summary.json").write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(result, indent=2))
    return 0 if met else 1


if __name__ == "__main__":
    sys.exit(main())
