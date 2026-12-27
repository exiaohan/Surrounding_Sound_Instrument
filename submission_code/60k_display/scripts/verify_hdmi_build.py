"""Verify a completed HDMI-only Gowin build and preserve machine-readable evidence."""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_BUILD_DIR = ROOT / "build" / "hdmi_only"
FORBIDDEN = re.compile(r"(?:usb_video|ch569|jpeg|mjpeg|hspi)", re.IGNORECASE)
RESOURCE_FIELDS = (
    "T_Lut", "T_Register", "T_Bsram", "T_Ssram", "T_Alu",
    "T_MULTALU27X18", "T_MULT12X12", "T_MULTADDALU12X12",
)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def checked_hashes(label: str, records: object, base: Path, failures: list[str]) -> dict:
    if not isinstance(records, dict) or not records:
        failures.append(f"{label} SHA-256 record is missing or empty")
        return {}
    results = {}
    for name, expected in records.items():
        path = (base / name).resolve()
        if not path.is_file():
            failures.append(f"{label} file missing: {path}")
            results[name] = {"expected": expected, "actual": None, "match": False}
            continue
        actual = sha256(path)
        match = actual == expected
        results[name] = {"expected": expected, "actual": actual, "match": match}
        if not match:
            failures.append(f"{label} SHA-256 mismatch: {name}")
    return results


def resource_counts(path: Path) -> dict[str, int]:
    root = ET.parse(path).getroot()
    counts = {}
    for field in RESOURCE_FIELDS:
        raw = root.attrib.get(field)
        if raw is None:
            continue
        match = re.match(r"\s*(\d+)", raw)
        if match:
            counts[field] = int(match.group(1))
    return counts


def without_comments(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", " ", text, flags=re.S)
    return re.sub(r"//[^\r\n]*", " ", text)


def verify_project(failures: list[str]) -> dict:
    project = ET.parse(ROOT / "60k_show.gprj").getroot()
    enabled = [entry.attrib["path"] for entry in project.findall("FileList/File")
               if entry.attrib.get("enable") == "1"]
    missing = [name for name in enabled if not (ROOT / name).is_file()]
    forbidden = [name for name in enabled if FORBIDDEN.search(name)]
    if missing:
        failures.append("Enabled GPRJ files are missing: " + ", ".join(missing))
    if forbidden:
        failures.append("Enabled GPRJ still includes USB/CH569/JPEG files: " + ", ".join(forbidden))

    top_path = ROOT / "src/ethernet_hdmi_top.v"
    top_text = without_comments(top_path.read_text(encoding="utf-8", errors="replace"))
    top_match = re.search(r"\bmodule\s+ethernet_hdmi_top\b(.*?)\bendmodule\b", top_text, re.S)
    if not top_match:
        failures.append("Could not locate ethernet_hdmi_top module")
        top_body = top_text
    else:
        top_body = top_match.group(1)
    top_forbidden = re.compile(r"\b(?:USE_USB_VIDEO|USB_VIDEO_PORTS|hspi_[A-Za-z0-9_$]*|hdmi_mjpeg_hspi)\b", re.I)
    top_hits = sorted(set(top_forbidden.findall(top_body)))
    if top_hits:
        failures.append("ethernet_hdmi_top still declares/uses USB video signals: " + ", ".join(top_hits))
    expected_profile = {"USE_COMPACT_FFT": 1, "USE_DDR_FFT_SAMPLES": 0, "USE_LOGIC_FFT_TABLES": 0}
    actual_profile = {}
    for parameter, expected in expected_profile.items():
        match = re.search(r"\bparameter\s+integer\s+" + parameter + r"\s*=\s*(\d+)", top_body)
        actual_profile[parameter] = int(match.group(1)) if match else None
        if actual_profile[parameter] != expected:
            failures.append(f"HDMI profile requires {parameter}={expected}")
    playout = re.search(r"\bpcm_playout\s*#\s*\((.*?)\)\s*u_playout\b", top_body, re.S)
    playout_profile = {}
    # 2026-11-01 low-latency guarded profile: 4096-frame FIFO, 1280 prefill.
    for parameter, expected in {"PREFILL_FRAMES": 1280, "LOW_WATERMARK": 1152, "HIGH_WATERMARK": 1408,
                                "LEVEL_WIDTH": 13, "JITTER_GUARD": 1, "LOW_GUARD": 768,
                                "LOW_GUARD2": 384, "LOW_GUARD_EXIT": 1152, "HIGH_GUARD": 1792,
                                "HIGH_GUARD_EXIT": 1408}.items():
        match = re.search(r"\." + parameter + r"\s*\(\s*(\d+)\s*\)", playout.group(1)) if playout else None
        playout_profile[parameter] = int(match.group(1)) if match else None
        if playout_profile[parameter] != expected:
            failures.append(f"Continuity profile requires {parameter}={expected}")
    fifo = re.search(r"ADDR_BITS\s*\(\s*(\d+)\s*\)[^;]*?\)\s*u_pcm_fifo\b",
                     top_body, re.S)
    playout_profile["PCM_FIFO_ADDR_BITS"] = int(fifo.group(1)) if fifo else None
    if playout_profile["PCM_FIFO_ADDR_BITS"] != 12:
        failures.append("Continuity profile requires u_pcm_fifo ADDR_BITS=12 (4096 frames)")

    pll_path = ROOT / "src/hdmi_spectrum/gowin_pll/gowin_pll.v"
    pll_text = without_comments(pll_path.read_text(encoding="utf-8", errors="replace"))
    if re.search(r"\bENABLE_HSPI\b|\bclkout6\b", pll_text):
        failures.append("Gowin_PLL wrapper still contains ENABLE_HSPI or clkout6")
    clk6 = re.search(r"\bdefparam\s+PLL_inst\.CLKOUT6_EN\s*=\s*([^;]+);", pll_text, re.I)
    if not clk6 or clk6.group(1).strip().strip('"').upper() != "FALSE":
        failures.append("Gowin_PLL must set PLL_inst.CLKOUT6_EN to FALSE")
    return {"enabled_files": enabled, "missing_enabled_files": missing, "fft_profile": actual_profile,
            "playout_profile": playout_profile,
            "forbidden_enabled_files": forbidden, "top_forbidden_identifiers": top_hits,
            "pll_clkout6_enable": clk6.group(1).strip() if clk6 else None}


def verify_netlist(path: Path, failures: list[str]) -> dict:
    if not path.is_file():
        failures.append(f"Synthesis netlist missing: {path}")
        return {"path": str(path), "modules": [], "instances": [], "forbidden_names": []}
    text = path.read_text(encoding="utf-8", errors="replace")
    # Protected vendor/IP payloads are opaque and may contain arbitrary strings.
    text = re.sub(
        r"(?ms)^\s*`pragma\s+(?:protect\s+)?begin_protected.*?"
        r"^\s*`pragma\s+(?:protect\s+)?end_protected\s*$", " ", text,
    )
    text = without_comments(text)
    modules = re.findall(r"(?im)^\s*module\s+([A-Za-z_$][\w$]*)", text)
    instances = []
    module_pattern = re.compile(r"(?ms)^\s*module\s+[A-Za-z_$][\w$]*\b.*?^\s*endmodule\b")
    instance_pattern = re.compile(
        r"(?m)^\s*([A-Za-z_$][\w$]*)\s+(?:#\s*\(.*?\)\s*)?"
        r"([A-Za-z_$][\w$]*)\s*(?:\[[^\]]+\]\s*)?\("
    )
    keywords = {"input", "output", "inout", "wire", "reg", "logic", "parameter", "localparam", "assign"}
    for body_match in module_pattern.finditer(text):
        for module_name, instance_name in instance_pattern.findall(body_match.group(0)):
            if module_name.casefold() not in keywords:
                instances.append({"module": module_name, "instance": instance_name})
    forbidden_names = sorted({name for name in modules if FORBIDDEN.search(name)} |
                             {name for item in instances for name in item.values() if FORBIDDEN.search(name)})
    if forbidden_names:
        failures.append("Synthesis netlist contains forbidden module/instance names: " + ", ".join(forbidden_names))
    return {"path": str(path), "modules": modules, "instances": instances,
            "forbidden_names": forbidden_names}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, default=DEFAULT_BUILD_DIR,
                        help="completed build output directory (default: build/hdmi_only)")
    args = parser.parse_args()
    build_dir = args.build_dir if args.build_dir.is_absolute() else ROOT / args.build_dir
    build_dir = build_dir.resolve()
    failures: list[str] = []
    evidence: dict = {"build_dir": str(build_dir), "checks": {}, "failures": failures}
    record_path = build_dir / "build_inputs.json"

    try:
        if not record_path.is_file():
            raise FileNotFoundError(f"Build record missing: {record_path}")
        record = json.loads(record_path.read_text(encoding="utf-8"))
        evidence["build_record"] = {key: record.get(key) for key in
            ("status", "stage", "inputs_unchanged", "outputs_updated", "sta_passed", "hardware_validated")}
        if record.get("status") != "built":
            failures.append(f"Build status must be 'built', got {record.get('status')!r}")
        if record.get("stage") not in ("all", "pnr"):
            failures.append(f"Build stage must be all or pnr, got {record.get('stage')!r}")
        for field in ("inputs_unchanged", "outputs_updated", "sta_passed"):
            if record.get(field) is not True:
                failures.append(f"Build record requires {field}=true")
        if record.get("hardware_validated") is not False:
            failures.append("Build record must preserve hardware_validated=false")

        evidence["input_hashes"] = checked_hashes("Input", record.get("inputs_sha256"), ROOT, failures)
        evidence["output_hashes"] = checked_hashes("Output", record.get("outputs_sha256"), ROOT, failures)

        expected_outputs = {
            (build_dir / "impl/pnr/60k_show.fs").resolve(),
            (build_dir / "impl/pnr/60k_show_tr_content.html").resolve(),
        }
        recorded_outputs = {(ROOT / name).resolve() for name in (record.get("outputs_sha256") or {})}
        if not expected_outputs.issubset(recorded_outputs):
            failures.append("Build output hashes must include the fresh PNR bitstream and complete timing report")
        recorded_dir = Path(record["output_directory"]).resolve() if record.get("output_directory") else None
        if recorded_dir and recorded_dir != build_dir:
            relative_build = build_dir.relative_to(ROOT)
            expected_suffix = (ROOT.name, *relative_build.parts)
            recorded_suffix = tuple(part.casefold() for part in recorded_dir.parts[-len(expected_suffix):])
            expected_suffix = tuple(part.casefold() for part in expected_suffix)
            hashes_match = all(item.get("match") for item in evidence["input_hashes"].values())
            hashes_match = hashes_match and all(item.get("match") for item in evidence["output_hashes"].values())
            if recorded_suffix != expected_suffix or not hashes_match:
                failures.append(f"Build record output_directory does not match --build-dir: {recorded_dir}")
            else:
                evidence["build_record"]["output_directory_migrated"] = True

        timing_report = build_dir / "impl/pnr/60k_show_tr_content.html"
        timing_command = [sys.executable, str(ROOT / "scripts/check_timing.py"), str(timing_report)]
        timing = subprocess.run(timing_command, cwd=ROOT, capture_output=True, text=True, errors="replace")
        evidence["timing_recheck"] = {"command": timing_command, "returncode": timing.returncode,
                                      "stdout": timing.stdout, "stderr": timing.stderr}
        if timing.returncode != 0:
            failures.append(f"Fresh full timing report failed check_timing.py (exit {timing.returncode})")

        # The forwarded TX clock follows this routed build, not a previous
        # image. Check that the SDC encloses its FPGA delay at both corners.
        # Reference calibration files come from an optional probe run under
        # build/rgmii_txc_sdf_probe; when that directory is absent the check is
        # recorded as skipped instead of failing the whole verification.
        probe = build_dir.parent / "rgmii_txc_sdf_probe"
        probe_inputs = {
            "reference_sdf": probe / "impl/pnr/60k_show.sdf",
            "reference_vo": probe / "impl/pnr/60k_show.vo",
            "reference_cst": probe / "fm6_60k.cst",
            "reference_sdc": probe / "txc_probe.sdc",
            "reference_evidence": probe / "probe_evidence.json",
        }
        rgmii_path = build_dir / "rgmii_forwarded_clock.json"
        missing_probe = [str(path) for path in probe_inputs.values() if not path.is_file()]
        if missing_probe:
            evidence["rgmii_model_recheck"] = {"status": "SKIPPED", "probe_dir": str(probe),
                "reason": "RGMII calibration probe not present; rerun the probe to enable this check",
                "missing": missing_probe}
        else:
            rgmii_command = [sys.executable, str(ROOT / "scripts/check_forwarded_clock_model.py"),
                "--target-sdf", str(build_dir / "impl/pnr/60k_show.sdf"),
                "--target-vo", str(build_dir / "impl/pnr/60k_show.vo"),
                "--target-cst", str(ROOT / "src/fm6_60k.cst"),
                "--target-sdc", str(ROOT / "src/fm6_60k.sdc"),
                "--reference-sdf", str(probe_inputs["reference_sdf"]),
                "--reference-vo", str(probe_inputs["reference_vo"]),
                "--reference-cst", str(probe_inputs["reference_cst"]),
                "--reference-sdc", str(probe_inputs["reference_sdc"]),
                "--reference-evidence", str(probe_inputs["reference_evidence"]),
                "--out", str(rgmii_path)]
            rgmii = subprocess.run(rgmii_command, cwd=ROOT, capture_output=True, text=True, errors="replace")
            evidence["rgmii_model_recheck"] = {"command": rgmii_command, "returncode": rgmii.returncode,
                "stdout": rgmii.stdout, "stderr": rgmii.stderr,
                "result": json.loads(rgmii_path.read_text(encoding="utf-8")) if rgmii_path.is_file() else None}
            if rgmii.returncode != 0:
                failures.append("RGMII routed forwarded-clock model is not covered by the current SDC")

        evidence["project"] = verify_project(failures)
        evidence["netlist"] = verify_netlist(build_dir / "impl/gwsynthesis/60k_show.vg", failures)

        resource_path = build_dir / "impl/gwsynthesis/60k_show_syn_rsc.xml"
        if not resource_path.is_file():
            failures.append(f"Synthesis resource XML missing: {resource_path}")
        else:
            current = resource_counts(resource_path)
            baseline_path = build_dir.parent / "baseline/impl/gwsynthesis/hdmi_baseline_syn_rsc.xml"
            baseline = resource_counts(baseline_path) if baseline_path.is_file() else None
            evidence["resources"] = {"current_xml": str(resource_path), "current": current,
                                     "baseline_xml": str(baseline_path) if baseline is not None else None,
                                     "baseline": baseline, "comparison": {}}
            if "T_Bsram" not in current:
                failures.append("Current synthesis resource XML has no total BSRAM count")
            elif current["T_Bsram"] > 118:
                failures.append(f"Current BSRAM count {current['T_Bsram']} exceeds 118")
            if baseline is not None:
                for field in RESOURCE_FIELDS:
                    if field in current and field in baseline:
                        evidence["resources"]["comparison"][field] = {
                            "baseline": baseline[field], "current": current[field],
                            "delta": current[field] - baseline[field],
                        }

        evidence["hardware_validation"] = False
        evidence["result"] = "PASS" if not failures else "FAIL"
    except Exception as exc:
        failures.append(f"Verifier error: {type(exc).__name__}: {exc}")
        evidence["result"] = "FAIL"

    build_dir.mkdir(parents=True, exist_ok=True)
    verification_path = build_dir / "verification.json"
    verification_path.write_text(json.dumps(evidence, indent=2) + "\n", encoding="utf-8")
    if failures:
        print("HDMI build verification FAILED:", file=sys.stderr)
        for failure in failures:
            print(f"- {failure}", file=sys.stderr)
        print(f"Machine-readable details: {verification_path}", file=sys.stderr)
        return 1
    counts = evidence.get("resources", {}).get("current", {})
    print("HDMI build verification PASS")
    print("Resources: " + ", ".join(f"{key.removeprefix('T_')}={value}" for key, value in counts.items()))
    print("Hardware validation: not validated")
    print(f"Machine-readable details: {verification_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
