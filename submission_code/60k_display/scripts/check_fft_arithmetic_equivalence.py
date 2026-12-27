"""Compare the four-product FFT with the saved three-product core, bit for bit."""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

import numpy as np
import run_fft8192_compact_sim as fft

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "build" / "fft_arithmetic"
REFERENCE = OUT / "three_multiplier_reference.v"


def main():
    paths = [REFERENCE, fft.RTL, fft.TB, Path(__file__)]
    hashes = {p.relative_to(ROOT).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest() for p in paths}
    record = {"inputs_sha256": hashes, "status": "running", "cases": []}
    OUT.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="equivalence_", dir=OUT) as directory:
        scratch = Path(directory)
        works = []
        for name, source in (("reference", REFERENCE), ("candidate", fft.RTL)):
            work = scratch / name
            mem = work / "src/hdmi_spectrum/fft"
            mem.mkdir(parents=True)
            shutil.copy2(fft.RTL.parent / "twiddle_pair.mem", mem / "twiddle_pair.mem")
            shutil.copy2(fft.MODELSIM.parent / "modelsim.ini", work / "modelsim.ini")
            for command in ([fft.MODELSIM / "vlib.exe", "work"],
                            [fft.MODELSIM / "vlog.exe", "-sv", fft.PRIM, source, fft.TB]):
                result = subprocess.run(list(map(str, command)), cwd=work, capture_output=True)
                if result.returncode:
                    raise RuntimeError(result.stdout.decode(errors="replace") + result.stderr.decode(errors="replace"))
            works.append(work)
        cases = [(name, False) for name in ("impulse_complex", "dc", "tone_positive", "tone_negative", "random_complex", "quiet_tone")]
        cases.append(("random_complex", True))
        for name, stall in cases:
            reference, old_latency = fft.run_case(works[0], name, stall)
            candidate, new_latency = fft.run_case(works[1], name, stall)
            if not np.array_equal(reference, candidate) or old_latency != new_latency:
                raise AssertionError(f"FFT arithmetic/schedule differs: {name}, stall={stall}")
            record["cases"].append({"name": name, "stall": stall, "complex_bins": fft.N,
                                    "bit_identical": True, "latency_cycles": new_latency})
            print(f"PASS {name}, stall={stall}: all {fft.N} complex bins identical, latency={new_latency}", flush=True)
    record["inputs_unchanged"] = all(hashlib.sha256(p.read_bytes()).hexdigest() == hashes[p.relative_to(ROOT).as_posix()] for p in paths)
    record["status"] = "PASS" if record["inputs_unchanged"] else "FAIL"
    (OUT / "equivalence.json").write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
    if record["status"] != "PASS":
        raise RuntimeError("FFT inputs changed during comparison")
    print("PASS bit-exact arithmetic and unchanged FFT schedule; temporary libraries removed.")


if __name__ == "__main__":
    main()
