"""Test frozen candidate queue with real UDP/PCM parsers and TX arbitration."""
import datetime
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
FORK = ROOT / "build" / "network_queue_candidate"
TOOLS = Path(r"D:\modelsim\win64")
SOURCES = [FORK / ("src/ethernet/" + name + ".v") for name in
           ("rx_frame_queue", "udp_payload_rx", "pcm_udp_ingress", "mac_tx_arbiter")]
SOURCES += [ROOT / ("sim/" + name + ".sv") for name in
            ("tb_rx_queue_udp_pcm", "tb_mac_tx_arbiter")]


def hashes():
    return {p.relative_to(ROOT).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest() for p in SOURCES}


def main():
    result = {"time": datetime.datetime.now().astimezone().isoformat(),
              "inputs_sha256": hashes(), "status": "FAIL", "tests": {}}
    logs = []
    try:
        with tempfile.TemporaryDirectory(prefix="network_candidate_integration_", dir=ROOT / "sim") as temp:
            scratch = Path(temp)
            shutil.copy2(TOOLS.parent / "modelsim.ini", scratch / "modelsim.ini")

            def run(tool, *args):
                proc = subprocess.run([str(TOOLS / (tool + ".exe")), *map(str, args)],
                                      cwd=scratch, capture_output=True, text=True)
                output = proc.stdout + proc.stderr
                logs.extend([tool + " " + " ".join(map(str, args)), output])
                if proc.returncode or "** Error:" in output or "** Fatal:" in output or "FAIL " in output:
                    raise RuntimeError(tool + " failed")
                return output

            run("vlib", "work")
            run("vmap", "work", "work")
            run("vlog", "-sv", "-work", "work", *SOURCES)
            tests = [("tb_rx_queue_udp_pcm", ["-gQUEUE_DEPTH=2"], "PASS tb_rx_queue_udp_pcm"),
                     ("tb_mac_tx_arbiter", [], "PASS continuous simultaneous sources with random backpressure")]
            for top, options, marker in tests:
                output = run("vsim", "-c", "-quiet", "-lib", "work", top,
                             *options, "-do", "run -all; quit -f")
                if marker not in output:
                    raise RuntimeError("Missing PASS marker: " + top)
                result["tests"][top] = "PASS"
            result["status"] = "PASS"
    except Exception as exc:
        result["error"] = str(exc)
        raise
    finally:
        result["inputs_unchanged"] = hashes() == result["inputs_sha256"]
        if not result["inputs_unchanged"]:
            result["status"] = "FAIL"
        report_dir = ROOT / "build" / "validation"
        report_dir.mkdir(parents=True, exist_ok=True)
        (report_dir / "network_candidate_integration_validation.json").write_text(
            json.dumps(result, indent=2) + "\n", encoding="utf-8")
        (report_dir / "network_candidate_integration_validation.log").write_text(
            "\n".join(logs) + "\n", encoding="utf-8")
    if result["status"] != "PASS":
        raise RuntimeError("Sources changed during validation")
    print("PASS: frozen two-bank queue UDP/PCM integration and TX arbitration; temporary library removed")


if __name__ == "__main__":
    main()
