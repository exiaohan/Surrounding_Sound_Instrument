"""Check all Lissajous pixels with production horizontal blanking and a negative control."""
from pathlib import Path
import hashlib
import json
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
TOOLS = Path(r"D:\modelsim\win64")
OUT = ROOT / "build" / "validation" / "lissajous_raster"
SOURCES = ["src/hdmi_spectrum/spectrum/" + name for name in
           ("lissajous_ddr_access.v", "spectrum_render.v", "piano_bar_rom.v", "status_panel.v")]
SOURCES += ["sim/tb_scope_ddr_pixel_align.sv"]


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    record = {"status": "FAIL", "inputs_sha256": {
        name: hashlib.sha256((ROOT / name).read_bytes()).hexdigest()
        for name in SOURCES + ["src/hdmi_spectrum/spectrum/spectrum_top.v"]}}
    log = []
    try:
        with tempfile.TemporaryDirectory(prefix="raster_", dir=OUT) as directory:
            scratch = Path(directory)
            shutil.copy2(TOOLS.parent / "modelsim.ini", scratch / "modelsim.ini")
            shutil.copy2(ROOT / "piano_bar_map.mem", scratch / "piano_bar_map.mem")

            def run(tool, *args, negative=False):
                result = subprocess.run([str(TOOLS / (tool + ".exe")), *map(str, args)],
                                        cwd=scratch, capture_output=True, text=True,
                                        errors="replace", timeout=180)
                output = result.stdout + result.stderr
                log.extend([tool + " " + " ".join(map(str, args)), output])
                if not negative and (result.returncode or "** Error:" in output or "** Fatal:" in output):
                    raise RuntimeError(tool + " failed")
                return output

            run("vlib", "work")
            run("vmap", "work", "work")
            run("vlog", "-sv", "-work", "work", *[ROOT / name for name in SOURCES])
            passed = run("vsim", "-c", "-quiet", "work.tb_scope_ddr_pixel_align",
                         "-do", "onerror {quit -code 1}; run -all; quit -f")
            assert "PASS DDR renderer/cache full scan pixels=230400 row-bursts=2160" in passed
            negative = run("vsim", "-c", "-quiet", "-gLEGACY_ROW_START=1",
                           "work.tb_scope_ddr_pixel_align", "-do",
                           "onerror {quit -code 1}; run -all; quit -f", negative=True)
            assert "PIXEL_MISMATCH" in negative and "** Fatal:" in negative, \
                "legacy repeated-start control did not fail as expected"
            record.update(status="PASS", visible_pixels=230400, row_bursts=2160,
                          legacy_repeated_start_rejected=True)
    finally:
        record["inputs_unchanged"] = all(
            hashlib.sha256((ROOT / name).read_bytes()).hexdigest() == digest
            for name, digest in record["inputs_sha256"].items())
        (OUT / "raster_sim.json").write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
        (OUT / "raster_sim.log").write_text("\n".join(log), encoding="utf-8")
    assert record["inputs_unchanged"]
    print("PASS: 230400 Lissajous pixels, 2160 DDR row bursts; legacy start fails; scratch removed")


if __name__ == "__main__":
    main()
