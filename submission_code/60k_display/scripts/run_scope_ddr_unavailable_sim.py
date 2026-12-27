"""Run focused scope/DDR simulations with inputs and results recorded."""
from __future__ import annotations

import datetime
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "build" / "hdmi_only"
TOOLS = Path(r"D:\modelsim\win64")
SOURCES = [
    "src/hdmi_spectrum/spectrum/scope_buffers.v",
    "src/hdmi_spectrum/spectrum/lissajous_ddr_access.v",
    "src/hdmi_spectrum/spectrum/spectrum_render.v",
    "src/hdmi_spectrum/spectrum/piano_bar_rom.v",
    "src/hdmi_spectrum/spectrum/status_panel.v",
    "sim/tb_scope_ddr_unavailable.sv",
    "sim/tb_scope_ddr_fault_abort.sv",
    "sim/tb_scope_blank.sv",
    "sim/tb_scope_pcm_scale.sv",
    "sim/tb_scope_ddr.sv",
    "sim/tb_scope_ddr_age.sv",
    "sim/tb_lissajous_ddr_access.sv",
    "piano_bar_map.mem",
]
TESTS = {
    "tb_scope_ddr_unavailable": "PASS unavailable DDR still updates waveform",
    "tb_scope_ddr_fault_abort": "PASS DDR fault abort retained unpublished plane",
    "tb_scope_blank": "PASS scope FSM hard stop",
    "tb_scope_pcm_scale": "PASS scope scale/overlap",
    "tb_scope_ddr": "PASS scope DDR envelope=",
    "tb_scope_ddr_age": "PASS sample-age abort",
    "tb_lissajous_ddr_access": "PASS accepted=",
}


def run(scratch: Path, tool: str, *args: str) -> str:
    proc = subprocess.run([str(TOOLS / f"{tool}.exe"), *args], cwd=scratch,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          text=True, errors="replace")
    if proc.returncode or "** Error:" in proc.stdout or "** Fatal:" in proc.stdout:
        raise RuntimeError(f"{tool} failed ({proc.returncode}):\n{proc.stdout[-10000:]}")
    return proc.stdout


def main() -> None:
    OUT.mkdir(parents=True, exist_ok=True)
    record = {
        "time": datetime.datetime.now().astimezone().isoformat(),
        "status": "running",
        "inputs_sha256": {p: hashlib.sha256((ROOT / p).read_bytes()).hexdigest()
                          for p in SOURCES},
        "tests": {},
    }
    output: list[str] = []
    try:
        with tempfile.TemporaryDirectory(prefix="scope_sim_", dir=OUT) as temp:
            scratch = Path(temp)
            shutil.copy2(TOOLS.parent / "modelsim.ini", scratch / "modelsim.ini")
            shutil.copy2(ROOT / "piano_bar_map.mem", scratch / "piano_bar_map.mem")
            output.append(run(scratch, "vlib", "work"))
            output.append(run(scratch, "vmap", "work", "work"))
            output.append(run(scratch, "vlog", "-sv", "-work", "work",
                              *[str(ROOT / p) for p in SOURCES if p.endswith((".v", ".sv"))]))
            for top, marker in TESTS.items():
                result = run(scratch, "vsim", "-c", "-quiet", "-lib", "work", top,
                             "-do", "onerror {quit -code 1}; run -all; quit -f")
                output.extend([f"=== {top} ===", result])
                if marker not in result:
                    raise RuntimeError(f"{top}: missing PASS marker {marker!r}\n{result[-10000:]}")
                record["tests"][top] = "PASS"
        record["status"] = "PASS"
    except Exception as exc:
        record["status"] = "FAIL"
        record["error"] = str(exc)
        raise
    finally:
        record["inputs_unchanged"] = all(
            hashlib.sha256((ROOT / p).read_bytes()).hexdigest() == digest
            for p, digest in record["inputs_sha256"].items())
        if not record["inputs_unchanged"]:
            record["status"] = "FAIL"
        (OUT / "scope_sim_results.json").write_text(
            json.dumps(record, indent=2) + "\n", encoding="utf-8")
        (OUT / "scope_sim.log").write_text("\n".join(output), encoding="utf-8")
    if record["status"] != "PASS":
        raise RuntimeError("scope simulation failed or inputs changed")
    print("PASS: " + ", ".join(TESTS))


if __name__ == "__main__":
    main()
