"""Reproduce the DDR display regressions in an automatically removed library."""
import datetime
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
TOOLS = Path(r"D:\modelsim\win64")
SOURCES = ["src/hdmi_spectrum/spectrum/" + f for f in (
    "scope_buffers.v", "lissajous_ddr_access.v", "spectrum_render.v",
    "piano_bar_rom.v", "status_panel.v")]
TESTS = {
    "tb_lissajous_ddr_access": "PASS accepted=",
    "tb_scope_ddr": "PASS scope DDR envelope=",
    "tb_scope_ddr_age": "PASS sample-age abort at ",
    "tb_scope_ddr_pixel_align": "PASS DDR renderer/cache full scan pixels=230400",
}


def main():
    paths = SOURCES + ["sim/" + top + ".sv" for top in TESTS] + ["piano_bar_map.mem"]
    record = {"time": datetime.datetime.now().astimezone().isoformat(), "status": "FAIL",
              "inputs_sha256": {p: hashlib.sha256((ROOT / p).read_bytes()).hexdigest() for p in paths},
              "tests": {}}
    log = []
    try:
        with tempfile.TemporaryDirectory(prefix="ddr_display_", dir=ROOT / "sim") as temp:
            scratch = Path(temp)
            shutil.copy2(TOOLS.parent / "modelsim.ini", scratch / "modelsim.ini")
            shutil.copy2(ROOT / "piano_bar_map.mem", scratch / "piano_bar_map.mem")

            def run(tool, *args):
                process = subprocess.run([str(TOOLS / (tool + ".exe")), *map(str, args)],
                                         cwd=scratch, capture_output=True, text=True)
                output = process.stdout + process.stderr
                log.extend([tool + " " + " ".join(map(str, args)), output])
                if process.returncode or "** Error:" in output or "** Fatal:" in output:
                    raise RuntimeError(tool + " failed")
                return output

            run("vlib", "work")
            run("vmap", "work", "work")
            run("vlog", "-sv", "-work", "work", *[ROOT / p for p in paths if p.endswith((".v", ".sv"))])
            for top, marker in TESTS.items():
                output = run("vsim", "-c", "-quiet", "-lib", "work", top, "-do", "run -all; quit -f")
                if marker not in output:
                    raise RuntimeError(top + " did not produce its PASS marker")
                record["tests"][top] = {"status": "PASS", "marker": marker}
        record["status"] = "PASS"
        log.append("PASS; temporary simulation library removed.")
    except Exception as exc:
        record["error"] = str(exc)
        raise
    finally:
        record["inputs_unchanged"] = all(hashlib.sha256((ROOT / p).read_bytes()).hexdigest() == h
                                         for p, h in record["inputs_sha256"].items())
        if not record["inputs_unchanged"]:
            record["status"] = "FAIL"
        report_dir = ROOT / "build" / "validation"
        report_dir.mkdir(parents=True, exist_ok=True)
        (report_dir / "ddr_display_validation.json").write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
        (report_dir / "ddr_display_validation.log").write_text("\n".join(log) + "\n", encoding="utf-8")
    if record["status"] != "PASS":
        raise RuntimeError("Sources changed during validation")
    print("PASS: " + ", ".join(TESTS))


if __name__ == "__main__":
    main()
