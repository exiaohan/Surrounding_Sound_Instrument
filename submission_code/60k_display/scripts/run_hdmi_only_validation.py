"""Run HDMI, display and compact-FFT regressions in isolated temporary libraries."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import datetime
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--jobs", type=int, default=2)
    parser.add_argument("--only", nargs="+", help="rerun named tests, preserving other results only if their inputs match")
    parser.add_argument("--output-dir", type=Path,
                        help="write this run's logs and manifest to another directory")
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    out = args.output_dir or ROOT / "build" / "validation"
    if not out.is_absolute():
        out = ROOT / out
    out = out.resolve()
    if not out.is_relative_to(ROOT):
        parser.error("--output-dir must stay inside the project")
    out.mkdir(parents=True, exist_ok=True)
    tests = {
        "hdmi_link": ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                      str(ROOT / "scripts/run_hdmi_sim.ps1"), "-OutputDirectory", str(out)],
        "fft_numeric": [sys.executable, "scripts/run_fft8192_compact_sim.py"],
        "fft_quality": [sys.executable, "scripts/run_fft8192_compact_engine_sim.py"],
        "ddr_display": [sys.executable, "scripts/run_ddr_display_sim.py"],
        "ddr_bridge": [sys.executable, "scripts/run_ddr_bridge_sim.py"],
        "ddr_unavailable": [sys.executable, "scripts/run_scope_ddr_unavailable_sim.py"],
        "production_raster": [sys.executable, "scripts/run_spectrum_scope_raster_sim.py"],
        "display_quality": [sys.executable, "scripts/run_display_quality_sim.py", "--log", str(out / "display_quality.log")],
        "fft_gap_guard": ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                          str(ROOT / "scripts/run_fft_gap_guard_sim.ps1"), "-LogPath", str(out / "fft_gap_guard.log")],
    }
    # Record both production sources and the regression harnesses actually used.
    paths = [ROOT / "60k_show.gprj", ROOT / "piano_map.mem", ROOT / "piano_bar_map.mem"]
    for folder, extensions in (("src", {".v", ".sv", ".mem", ".sdc", ".cst"}),
                               ("sim", {".sv", ".v"}), ("scripts", {".py", ".ps1"})):
        paths.extend(p for p in (ROOT / folder).rglob("*") if p.is_file() and p.suffix in extensions)
    hashes = {p.relative_to(ROOT).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest() for p in paths}
    manifest = out / "validation.json"
    previous_tests = {}
    if args.only:
        if any(name not in tests for name in args.only):
            parser.error("unknown test name; available: " + ", ".join(tests))
        previous = json.loads(manifest.read_text(encoding="utf-8"))
        # A log-path fix to this orchestrator does not change the underlying
        # tests. Any other changed input prevents reusing previous passes.
        ignore = "scripts/run_hdmi_only_validation.py"
        old_hashes = {k: v for k, v in previous["inputs_sha256"].items() if k != ignore}
        new_hashes = {k: v for k, v in hashes.items() if k != ignore}
        if old_hashes != new_hashes or not previous.get("inputs_unchanged"):
            raise RuntimeError("Regression inputs changed; run the full suite")
        previous_tests = previous["tests"]
        tests = {name: command for name, command in tests.items() if name in args.only}
    record = {"start_time": datetime.datetime.now().astimezone().isoformat(),
              "status": "running", "inputs_sha256": hashes, "tests": previous_tests,
              "reused_tests": sorted(set(previous_tests) - tests.keys())}
    manifest.write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
    with tempfile.TemporaryDirectory(prefix="scratch_", dir=out) as scratch:
        env = os.environ.copy()
        env.update(TEMP=scratch, TMP=scratch, PYTHONDONTWRITEBYTECODE="1", PYTHONIOENCODING="utf-8")

        def run(item):
            name, command = item
            with (out / (name + "_console.log")).open("w", encoding="utf-8") as log:
                result = subprocess.run(command, cwd=ROOT, env=env, stdout=log, stderr=subprocess.STDOUT,
                    creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
            print(f"{name}: {'PASS' if result.returncode == 0 else 'FAIL'}", flush=True)
            return name, {"command": command, "exit_code": result.returncode,
                          "status": "PASS" if result.returncode == 0 else "FAIL"}

        with ThreadPoolExecutor(max_workers=args.jobs) as pool:
            record["tests"].update(dict(pool.map(run, tests.items())))
    record["inputs_unchanged"] = all(p.is_file() and hashlib.sha256(p.read_bytes()).hexdigest() ==
        hashes[p.relative_to(ROOT).as_posix()] for p in paths)
    record["status"] = "PASS" if record["inputs_unchanged"] and all(
        result["exit_code"] == 0 for result in record["tests"].values()) else "FAIL"
    record["finish_time"] = datetime.datetime.now().astimezone().isoformat()
    manifest.write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
    print(record["status"] + "; temporary simulation libraries removed.")
    return 0 if record["status"] == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main())
