"""Load one 60K SRAM candidate; never erase or write external flash."""
import argparse
import datetime
import hashlib
import os
from pathlib import Path
import re
import subprocess
import time
import uuid

from gowin_toolchain import gowin_ide

ROOT = Path(__file__).resolve().parents[1]


def programmer_cli() -> Path:
    """Locate programmer_cli.exe via GOWIN_SH/GOWIN_HOME, then the default install."""
    return gowin_ide().parent / "Programmer" / "bin" / "programmer_cli.exe"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bitstream", type=Path)
    parser.add_argument("--report", type=Path, required=True)
    parser.add_argument("--verify", action="store_true", help="Read back SRAM; requires bit_security=0")
    parser.add_argument("--location", type=int, default=9009, help="USB location from programmer_cli --scan-cables F")
    args = parser.parse_args()
    bitstream = args.bitstream.resolve()
    report = args.report.resolve()
    if not bitstream.is_relative_to(ROOT) or not report.is_relative_to(ROOT):
        parser.error("Bitstream and report must be within the project")
    report = Path(os.path.relpath(report, Path.cwd()))
    if bitstream.suffix.lower() != ".fs" or not bitstream.is_file():
        parser.error("An existing .fs file is required")
    command = [str(programmer_cli()), "--cable-index", "4", "--location", str(args.location),
               "--device", "GW5AT-60B", "--operation_index", "4" if args.verify else "2",
               "--fsFile", str(bitstream)]
    header = (f"Time: {datetime.datetime.now().isoformat()}\nBitstream: {bitstream}\n"
              f"SHA256: {hashlib.sha256(bitstream.read_bytes()).hexdigest()}\n"
              f"Operation: SRAM Program{' and Verify' if args.verify else ''}\n")
    report.write_text(header, encoding="utf-8")
    raw_path = report.with_name(report.name + "." + uuid.uuid4().hex + ".raw")
    timed_out = False
    with raw_path.open("wb") as raw:
        process = subprocess.Popen(command, stdout=raw, stderr=subprocess.STDOUT)
        try:
            process.wait(timeout=100 if args.verify else 35)
        except subprocess.TimeoutExpired:
            timed_out = True
            process.kill()
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                pass  # Driver cleanup can hang; never wait indefinitely here.
    output = raw_path.read_bytes().decode("utf-8", errors="replace").replace("\r", "\n")
    if not timed_out:
        raw_path.unlink()
    else:
        output += f"\nERROR: programmer timeout; configuration state unknown. PID={process.pid}; raw log retained: {raw_path}\n"
    lines = []
    for line in output.splitlines():
        if not line.strip():
            continue
        if re.match(r"(?:Programing|Programming|Reading SRAM|Read|Verify).*\[", line) and "100%" not in line:
            continue
        if not lines or line != lines[-1]:
            lines.append(line)
    text = "\n".join(lines)
    report.write_text(header + text + f"\nProcess exit: {process.returncode}\nDisplay observation: pending\n", encoding="utf-8")
    print(text)
    print(f"Report: {report}")
    failed = timed_out or process.returncode != 0 or bool(re.search(r"\b(error|failed)\b", text, re.I))
    if "Finished." not in text or "100%" not in text:
        failed = True
    # The GUI and physical reconfiguration key can reload Flash after SRAM
    # programming. Independently read the running device code, not just the
    # code printed by the program operation.
    if not failed:
        with bitstream.open(errors="replace") as source:
            head = "".join(next(source, "") for _ in range(24))
        match = re.search(r"//UserCode:\s*0x([0-9a-f]+)", head, re.I)
        expected = int(match.group(1), 16) if match else None
        check_cmd = command[:command.index("--operation_index")] + ["--operation_index", "0"]
        for check in range(2):
            if check:
                time.sleep(1)
            check_raw = report.with_name(report.name + ".check." + uuid.uuid4().hex + ".raw")
            check_timeout = False
            with check_raw.open("wb") as raw:
                result = subprocess.Popen(check_cmd, stdout=raw, stderr=subprocess.STDOUT)
                try:
                    result.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    check_timeout = True
                    result.kill()
                    try:
                        result.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        pass
            current = check_raw.read_bytes().decode("utf-8", errors="replace")
            code = re.search(r"User Code is:\s*0x([0-9a-f]+)", current, re.I)
            status = re.search(r"Status Code is:\s*0x([0-9a-f]+)", current, re.I)
            valid = (not check_timeout and result.returncode == 0 and expected is not None and
                     code is not None and int(code.group(1), 16) == expected and status is not None and
                     (int(status.group(1), 16) & 0x4000000F) == 0x40000000)
            detail = f"\nIndependent runtime check {check + 1}:\n{current}\nMatch: {valid}\n"
            if check_timeout:
                detail += f"ERROR: runtime check timed out; state unknown; PID={result.pid}; raw log retained: {check_raw}\n"
            else:
                check_raw.unlink()
            with report.open("a", encoding="utf-8") as log:
                log.write(detail)
            print(detail)
            if not valid:
                failed = True
                break
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
