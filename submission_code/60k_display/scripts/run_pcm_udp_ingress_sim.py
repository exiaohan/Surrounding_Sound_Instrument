"""Run the focused PCM ingress regression in an isolated ModelSim library."""
from pathlib import Path
import os
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
TOOLS = Path(os.environ.get("MODELSIM_BIN", r"D:\modelsim\win64"))


def run(args, cwd):
    result = subprocess.run([str(x) for x in args], cwd=cwd, capture_output=True,
                            text=True, errors="replace", timeout=180)
    print(result.stdout, end="")
    print(result.stderr, end="")
    if result.returncode:
        raise RuntimeError(f"Command exited {result.returncode}: {args[0]}")
    return result.stdout + result.stderr


def main():
    with tempfile.TemporaryDirectory(prefix="pcm_udp_ingress_sim_") as scratch:
        run([TOOLS / "vlib.exe", "work"], scratch)
        run([TOOLS / "vlog.exe", "-sv", ROOT / "src/ethernet/pcm_udp_ingress.v",
             ROOT / "sim/tb_pcm_udp_ingress.sv"], scratch)
        output = run([TOOLS / "vsim.exe", "-c", "-onfinish", "exit",
                      "work.tb_pcm_udp_ingress",
                      "-do", "onerror {quit -code 1}; run -all; quit -code 0"], scratch)
        if "PASS: pcm_udp_ingress" not in output or "Fatal:" in output or "** Error" in output:
            raise RuntimeError("PCM ingress regression did not pass")


if __name__ == "__main__":
    main()
