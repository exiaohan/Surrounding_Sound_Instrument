"""Build with a frozen input hash record; fail if any input changes mid-build."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import time
import os
import datetime
import xml.etree.ElementTree as ET
from gowin_toolchain import gowin_ide

ROOT = Path(__file__).resolve().parents[1]
GOWIN = gowin_ide() / "bin/gw_sh.exe"


def inputs():
    project = ET.parse(ROOT / "60k_show.gprj")
    paths = [ROOT / r.attrib["path"] for r in project.findall("FileList/File")
             if r.attrib.get("enable") == "1"]
    paths += [ROOT / "piano_map.mem", ROOT / "piano_bar_map.mem", ROOT / "60k_show.gprj", ROOT / "scripts/build.tcl",
              ROOT / "scripts/build_project.py", ROOT / "scripts/gowin_toolchain.py",
              ROOT / "src/hdmi_spectrum/fft/twiddle_pair.mem"]
    return {p.relative_to(ROOT).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest()
            for p in paths}


def main():
    out = Path(os.environ.get("GOWIN_BUILD_OUT", str(ROOT))).resolve()
    if not out.is_relative_to(ROOT):
        raise ValueError("GOWIN_BUILD_OUT must be inside the project")
    stage = os.environ.get("GOWIN_BUILD_STAGE", "all")
    if stage not in ("syn", "pnr", "all"):
        raise ValueError("GOWIN_BUILD_STAGE must be syn, pnr or all")
    if not GOWIN.is_file():
        raise FileNotFoundError(GOWIN)
    evidence = out
    evidence.mkdir(parents=True, exist_ok=True)
    record_path = evidence / "build_inputs.json"
    log_path = evidence / "build.log"
    started = time.time()
    record = {
        "start_time": datetime.datetime.now().astimezone().isoformat(),
        "tool": str(GOWIN), "stage": stage, "output_directory": str(out),
        "inputs_sha256": inputs(), "status": "running", "sta_passed": False,
        "hardware_validated": False, "outputs_updated": False,
    }
    record_path.write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
    env = os.environ.copy()
    env["GOWIN_BUILD_OUT"] = str(out)
    with log_path.open("w", encoding="utf-8") as log:
        process = subprocess.Popen([str(GOWIN), str(ROOT / "scripts/build.tcl")], cwd=ROOT,
            env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        for raw in iter(process.stdout.readline, b""):
            line = raw.decode("utf-8", errors="replace")
            log.write(line)
            log.flush()
            print(line, end="", flush=True)
        record["exit_code"] = process.wait()
    current = inputs()
    record["inputs_unchanged"] = current == record["inputs_sha256"]
    record["changed_inputs"] = sorted(k for k in current.keys() | record["inputs_sha256"].keys()
        if current.get(k) != record["inputs_sha256"].get(k))
    expected = [out / "impl/gwsynthesis/60k_show.vg"] if stage == "syn" else [
        out / "impl/pnr/60k_show.fs", out / "impl/pnr/60k_show_tr_content.html"]
    record["outputs_updated"] = all(p.is_file() and p.stat().st_mtime >= started for p in expected)
    record["outputs_sha256"] = {p.relative_to(ROOT).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest()
                                for p in expected if p.is_file()}
    resource = out / "impl/gwsynthesis/60k_show_syn_rsc.xml"
    if resource.is_file():
        attributes = ET.parse(resource).getroot().attrib
        record["synthesis_resources"] = {key: value for key, value in attributes.items() if key.startswith("T_")}
    built = record["exit_code"] == 0 and record["inputs_unchanged"] and record["outputs_updated"]
    record["status"] = "built" if built else "failed"
    if built and stage != "syn":
        check = subprocess.run([sys.executable, str(ROOT / "scripts/check_timing.py"), str(expected[1])],
            capture_output=True)
        (evidence / "timing_check.log").write_bytes(check.stdout + check.stderr)
        record["sta_passed"] = check.returncode == 0
        record["timing_check_exit_code"] = check.returncode
        if not record["sta_passed"]:
            record["status"] = "timing_failed"
    record["finish_time"] = datetime.datetime.now().astimezone().isoformat()
    record_path.write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
    if not built:
        print("Build failed, inputs changed, or expected outputs are stale.")
        return record["exit_code"] or 2
    return 0 if stage == "syn" or record["sta_passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
