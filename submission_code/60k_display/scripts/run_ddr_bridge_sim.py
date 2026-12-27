"""Run the focused DDR request bridge CDC/protocol simulation in a disposable ModelSim library."""
from pathlib import Path
import datetime
import json
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
TOOLS = Path(r"D:\modelsim\win64")


def main():
    log = ["DDR request bridge validation", datetime.datetime.now().astimezone().isoformat()]
    result = {"status": "FAIL", "checks": ["async clocks", "independent random cmd/data backpressure", "write ack after both accepts", "delayed read bundled bus", "successive requests without loss/duplication", "reset interruption", "uncalibrated gating", "misaligned address sticky fault", "watchdog sticky fault"]}
    try:
        with tempfile.TemporaryDirectory(prefix="sim_ddr_bridge_", dir=ROOT / "sim") as temp:
            scratch = Path(temp)
            shutil.copy2(TOOLS.parent / "modelsim.ini", scratch / "modelsim.ini")

            def run(tool, *args):
                p = subprocess.run([str(TOOLS / (tool + ".exe")), *map(str, args)], cwd=scratch,
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
                log.extend([tool + " " + " ".join(map(str, args)), p.stdout])
                if p.returncode or "** Fatal:" in p.stdout or "** Error:" in p.stdout:
                    raise RuntimeError(f"{tool} failed ({p.returncode})")
                return p.stdout

            run("vlib", "work")
            run("vmap", "work", "work")
            run("vlog", "-work", "work", "-sv",
                ROOT / "src/hdmi_spectrum/spectrum/reset_sync.v",
                ROOT / "src/ddr/ddr_request_bridge.v",
                ROOT / "sim/tb_ddr_request_bridge.sv")
            out = run("vsim", "-c", "-quiet", "-lib", "work", "tb_ddr_request_bridge",
                      "-do", "run -all; quit -f")
            if "TB_DDR_REQUEST_BRIDGE_PASS" not in out:
                raise RuntimeError("simulation completed without PASS marker")
            marker = re.search(r"TB_DDR_REQUEST_BRIDGE_PASS cmd=(\d+) data=(\d+) reads=(\d+) responses=(\d+) cmd_stalls=(\d+) data_stalls=(\d+)", out)
            if not marker:
                raise RuntimeError("missing simulation counters")
            result["counts"] = dict(zip(("commands", "write_data_beats", "reads", "responses", "command_stall_cycles", "write_data_stall_cycles"), map(int, marker.groups())))
        result["status"] = "PASS"
        result["summary"] = "Two-clock protocol scenarios passed; temporary simulator library removed."
        log.append("PASS; temporary work library removed.")
    except Exception as exc:
        result["error"] = str(exc)
        log.append("FAIL: " + str(exc))
        raise
    finally:
        report_dir = ROOT / "build" / "validation"
        report_dir.mkdir(parents=True, exist_ok=True)
        (report_dir / "ddr_bridge_validation.log").write_text("\n".join(log) + "\n", encoding="utf-8")
        (report_dir / "ddr_bridge_validation.json").write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
        report = ["# DDR request bridge validation", "", f"Result: **{result['status']}**.", "",
                  "The ModelSim testbench uses asynchronous 150 MHz pixel and 100 MHz memory clocks and a controller model with independently pseudorandom command and write-data ready signals. It checks calibration gating, x16/BL8 address alignment, stable command and write-data bundles under stalls, write data and mask, write completion after both channel accepts, delayed read return data, three successive requests without loss or duplication, reset during a stalled operation, and sticky alignment/watchdog faults.", "",
                  "Observed counts: " + (", ".join(f"{k}={v}" for k, v in result.get("counts", {}).items()) if result.get("counts") else "unavailable") + ".", "",
                  "This validates RTL protocol behavior against the stated abstract controller interface. It does not model the physical Gowin DDR PHY, board timing, calibration behavior on hardware, or Ethernet traffic; those still require the planned device test.", "",
                  "Run with `python scripts/run_ddr_bridge_sim.py`. The ModelSim work library is created in a temporary directory under `sim/` and removed automatically."]
        (report_dir / "ddr_bridge_validation.md").write_text("\n".join(report) + "\n", encoding="utf-8")
    print(log[-1])


if __name__ == "__main__":
    main()
