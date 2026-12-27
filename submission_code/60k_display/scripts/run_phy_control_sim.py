"""Run the RTL8211F control regression in an isolated ModelSim library."""
from pathlib import Path
import os
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
TOOLS = Path(os.environ.get("MODELSIM_BIN", r"D:\modelsim\win64"))


def run(args, cwd):
    p = subprocess.run([str(x) for x in args], cwd=cwd, capture_output=True,
                       text=True, errors="replace", timeout=180)
    print(p.stdout, end="")
    print(p.stderr, end="")
    if p.returncode:
        raise RuntimeError(f"Command failed ({p.returncode}): {args[0]}")
    return p.stdout + p.stderr


def main():
    with tempfile.TemporaryDirectory(prefix="rtl8211f_control_sim_") as tmp:
        run([TOOLS / "vlib.exe", "work"], tmp)
        run([TOOLS / "vlog.exe", "-sv", ROOT / "src/ethernet/rtl8211f_control.v",
             ROOT / "sim/tb_rtl8211f_control.sv"], tmp)
        output = run([TOOLS / "vsim.exe", "-c", "-onfinish", "exit",
                      "work.tb_rtl8211f_control",
                      "-do", "onerror {quit -code 1}; run -all; quit -code 0"], tmp)
        if "PASS tb_rtl8211f_control" not in output or "FAIL" in output:
            raise RuntimeError("RTL8211F control regression did not pass")


if __name__ == "__main__":
    main()
