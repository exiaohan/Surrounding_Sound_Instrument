"""Compare PCM playout buffering against the 871D capture's numeric packet jitter."""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CAPTURE = ROOT / "build" / "captures" / "board_871D" / "pcm_host_capture.jsonl"
SIM = Path(r"D:\modelsim\win64")
TB = ROOT / "sim/tb_pcm_playout_burst.sv"
PLAYOUT = ROOT / "src/ethernet/pcm_playout.v"
DEFAULT_SIM_CLK_HZ = 100_000
SAMPLE_RATE = 44_100
DEFAULT_TRACE_INSERT_PACKET = 400
TRACE_WINDOW_BEFORE = 2
TRACE_WINDOW_AFTER = 21


def read_capture_intervals(path: Path) -> list[float]:
    times = []
    with path.open(encoding="utf-8") as stream:
        for line_number, line in enumerate(stream, 1):
            row = json.loads(line)
            value = row.get("capture_time")
            if not isinstance(value, (int, float)):
                raise ValueError(f"capture_time missing at row {line_number}")
            times.append(float(value))
    intervals = [(right - left) * 1000.0 for left, right in zip(times, times[1:])]
    if not intervals or any(value <= 0 for value in intervals):
        raise ValueError("capture timestamps do not form positive packet intervals")
    return intervals


def quantile(values: list[float], fraction: float) -> float:
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, int((len(ordered) - 1) * fraction))]


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def run(command: list[str], cwd: Path, timeout: int = 180) -> str:
    result = subprocess.run(command, cwd=cwd, capture_output=True, text=True,
                            errors="replace", timeout=timeout)
    output = result.stdout + result.stderr
    if result.returncode:
        raise RuntimeError(f"command failed ({result.returncode}): {' '.join(command)}\n{output[-5000:]}")
    if re.search(r"(?im)^\s*(?:\*\*\s*)?(?:FATAL|Error:)", output):
        raise RuntimeError(f"simulator reported a fatal/error:\n{output[-5000:]}")
    return output


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--duration-seconds", type=int, default=8,
                        help="scaled simulation duration per run (default: 8 seconds)")
    parser.add_argument("--clock-hz", type=int, default=DEFAULT_SIM_CLK_HZ,
                        help="simulation clock rate; 50000000 enables actual 50 MHz timing")
    parser.add_argument("--trace-insert-packet", type=int, default=DEFAULT_TRACE_INSERT_PACKET,
                        help="packet index at which the historical jitter fragment begins")
    parser.add_argument("--capture", type=Path, default=CAPTURE,
                        help="host capture JSONL (capture_time per packet)")
    parser.add_argument("--profile", choices=["historical", "isolated_40ms", "isolated_40ms_recovered", "full"],
                        default="historical",
                        help="captured fragment, short isolated gap, or a 40 ms gap with full catch-up recovery")
    parser.add_argument("--configurations", nargs="+",
                        choices=["baseline", "candidate_2304", "candidate_2560", "rate_guard", "deep_3584",
                                 "guard_1024", "guard_1280", "guard_1536"],
                        default=["baseline", "candidate_2304", "candidate_2560", "rate_guard", "deep_3584",
                                 "guard_1024"],
                        help="which buffering configurations to simulate")
    parser.add_argument("--ppm", type=int, nargs="+", default=[-100, 100],
                        help="source drift cases (default: -100 100)")
    parser.add_argument("--output-dir", type=Path,
                        help="retain raw simulator logs and a manifest in this directory")
    args = parser.parse_args()
    if args.duration_seconds < 1 or args.clock_hz <= 0 or args.trace_insert_packet < 1:
        parser.error("duration/clock must be positive and trace packet must be at least 1")
    for tool in ("vlib.exe", "vmap.exe", "vlog.exe", "vsim.exe"):
        if not (SIM / tool).is_file():
            raise FileNotFoundError(SIM / tool)
    capture = args.capture if args.capture.is_absolute() else ROOT / args.capture
    if not capture.is_file():
        raise FileNotFoundError(capture)
    output_dir = args.output_dir
    if output_dir is not None:
        if not output_dir.is_absolute():
            output_dir = ROOT / output_dir
        output_dir.mkdir(parents=True, exist_ok=True)

    intervals = read_capture_intervals(capture)
    worst = max(range(len(intervals)), key=intervals.__getitem__)
    begin = max(0, worst - TRACE_WINDOW_BEFORE)
    end = min(len(intervals), worst + TRACE_WINDOW_AFTER + 1)
    fragment = intervals[begin:end]
    if args.profile == "isolated_40ms":
        fragment = [128 / SAMPLE_RATE * 1000.0, 40.0, 1.45, 1.45, 128 / SAMPLE_RATE * 1000.0]
    elif args.profile == "isolated_40ms_recovered":
        nominal_ms = 128 / SAMPLE_RATE * 1000.0
        fragment = [nominal_ms, 40.0, *([1.45] * 26), nominal_ms]
    if args.profile == "full":
        # Whole capture from the first packet; run long enough to drain.
        fragment = intervals
        args.trace_insert_packet = 1
        args.duration_seconds = int(sum(intervals) / 1000.0) + 2
    max_trace = max(32, len(fragment))
    if args.profile == "full":
        # Error-diffused rounding: per-interval rounding to the reduced
        # simulation clock would bias the long-run producer rate (2.9025 ms
        # -> 290 cycles at 100 kHz is +862 ppm) and slowly fill the FIFO.
        edges, total = [], 0.0
        for value in fragment:
            total += value
            edges.append(round(total * args.clock_hz / 1000.0))
        interval_cycles = [max(1, b - a) for a, b in zip([0] + edges, edges)]
    else:
        interval_cycles = [max(1, round(value * args.clock_hz / 1000.0)) for value in fragment]
    capture_summary = {
        "packets": len(intervals) + 1,
        "interval_p50_ms": quantile(intervals, 0.50),
        "interval_p95_ms": quantile(intervals, 0.95),
        "interval_p99_ms": quantile(intervals, 0.99),
        "interval_max_ms": intervals[worst],
        "selected_fragment_ms": [round(value, 3) for value in fragment],
        "selected_fragment_count": len(fragment),
        "timing_source": (
            "synthetic isolated 40 ms gap followed by two 1.45 ms catch-up intervals"
            if args.profile == "isolated_40ms" else
            "synthetic 40 ms gap followed by 26 consecutive 1.45 ms catch-up intervals and nominal interval"
            if args.profile == "isolated_40ms_recovered" else
            "historical host capture; timestamps reduced to intervals only"),
    }
    print(("Packet interval summary (timestamps/addresses/payloads omitted):")
          if args.profile == "historical" else "Synthetic burst interval profile:")
    print(json.dumps(capture_summary, indent=2))

    # (label, prefill, low, high, guard, fifo_depth, level_width, extra guard params)
    production_guard = {"LOW_GUARD": 640, "LOW_GUARD2": 320, "LOW_GUARD_EXIT": 960,
                        "HIGH_GUARD": 1536, "HIGH_GUARD_EXIT": 1152}
    cases = [
        ("baseline", 1664, 1280, 2048, 0, 4096, 13, {}),
        ("candidate_2304", 2304, 2048, 2560, 0, 4096, 13, {}),
        ("candidate_2560", 2560, 2176, 2816, 0, 4096, 13, {}),
        ("rate_guard", 1664, 1280, 2048, 1, 4096, 13, {}),
        ("deep_3584", 3584, 3328, 3840, 0, 8192, 14, {}),
        # Low-latency guarded profiles; guard_1280 is the production setting.
        ("guard_1024", 1024, 896, 1152, 1, 4096, 13, production_guard),
        ("guard_1280", 1280, 1152, 1408, 1, 4096, 13,
         {"LOW_GUARD": 768, "LOW_GUARD2": 384, "LOW_GUARD_EXIT": 1152,
          "HIGH_GUARD": 1792, "HIGH_GUARD_EXIT": 1408}),
        ("guard_1536", 1536, 1408, 1664, 1, 4096, 13,
         {"LOW_GUARD": 896, "LOW_GUARD2": 448, "LOW_GUARD_EXIT": 1344,
          "HIGH_GUARD": 2048, "HIGH_GUARD_EXIT": 1664}),
    ]
    cases = [case for case in cases if case[0] in args.configurations]
    results = []
    commands = []
    raw_logs = []
    input_paths = [Path(__file__).resolve(), TB.resolve(), PLAYOUT.resolve(), capture.resolve()]
    input_hashes = {str(path.relative_to(ROOT)) if path.is_relative_to(ROOT) else str(path): sha256(path)
                    for path in input_paths}
    scratch_root = ROOT / "build"
    scratch_root.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="pcm_playout_burst_", dir=scratch_root) as directory:
        scratch = Path(directory)
        interval_file = scratch / "capture_intervals.mem"
        interval_file.write_text("".join(f"{value:x}\n" for value in interval_cycles), encoding="ascii")
        input_hashes["generated/capture_intervals.mem"] = sha256(interval_file)
        ini = SIM.parent / "modelsim.ini"
        if ini.is_file():
            shutil.copy2(ini, scratch / "modelsim.ini")
        setup_commands = [
            [str(SIM / "vlib.exe"), "work"],
            [str(SIM / "vmap.exe"), "work", "work"],
            [str(SIM / "vlog.exe"), "-sv", "-work", "work", str(PLAYOUT), str(TB)],
        ]
        for index, command in enumerate(setup_commands):
            output = run(command, scratch)
            commands.append({"stage": f"setup_{index}", "argv": command, "cwd": str(scratch)})
            if output_dir is not None:
                filename = f"setup_{index}.log"
                (output_dir / filename).write_text(output, encoding="utf-8")
                raw_logs.append(filename)
        for label, prefill, low, high, guard, depth, level_width, extra in cases:
            for ppm in args.ppm:
                parameters = {
                    "PREFILL_FRAMES": prefill,
                    "LOW_WATERMARK": low,
                    "HIGH_WATERMARK": high,
                    "JITTER_GUARD": guard,
                    "FIFO_DEPTH": depth,
                    "FIFO_LEVEL_WIDTH": level_width,
                    "MAX_TRACE": max_trace,
                    **extra,
                    "PRODUCER_PPM": ppm,
                    "RUN_SECONDS": args.duration_seconds,
                    "SIM_CLK_HZ": args.clock_hz,
                    "TRACE_INSERT_PACKET": args.trace_insert_packet,
                }
                command = [str(SIM / "vsim.exe"), "-c", "-quiet", "-lib", "work",
                           "work.tb_pcm_playout_burst"]
                command.extend(f"-g{name}={value}" for name, value in parameters.items())
                command.extend([f"+TRACE_INTERVALS={interval_file}",
                                f"+TRACE_COUNT={len(interval_cycles)}",
                                "-do", "run -all; quit -f"])
                if args.profile == "isolated_40ms_recovered":
                    command.insert(-2, "+RECOVERY_CHECK=1")
                if args.profile == "full":
                    command.insert(-2, "+ALLOW_DROP=1")
                output = run(command, scratch, timeout=3600 if args.profile == "full" else 240)
                commands.append({"case": label, "ppm": ppm, "argv": command, "cwd": str(scratch)})
                filename = f"{label}_ppm_{ppm:+d}.log"
                if output_dir is not None:
                    (output_dir / filename).write_text(output, encoding="utf-8")
                    raw_logs.append(filename)
                match = re.search(r"^#?\s*TRACE_RESULT\s+(.+)$", output, re.M)
                if not match or "PASS sample order" not in output:
                    raise RuntimeError(f"simulation omitted result/pass marker for {label}, ppm={ppm}:\n{output[-5000:]}")
                values = dict(re.findall(r"(\w+)=([\w-]+)", match.group(1)))
                result = {"configuration": label, "parameters": parameters,
                          **{key: int(value) for key, value in values.items()}}
                latency = re.search(r"LATENCY_RESULT packets=(\d+) max_ms_x10=(\d+) "
                                    r"guard_pct_x100=(\d+) hist10ms=([\d,]+)", output)
                if latency:
                    result["latency_packets"] = int(latency.group(1))
                    result["latency_max_ms"] = int(latency.group(2)) / 10
                    result["guard_time_pct"] = int(latency.group(3)) / 100
                    result["latency_hist_10ms"] = [int(v) for v in latency.group(4).split(",")]
                results.append(result)
                print(json.dumps(result, sort_keys=True))

    if output_dir is not None:
        manifest = {
            "schema": "pcm-playout-burst-run-v1",
            "created_utc": datetime.now(timezone.utc).isoformat(),
            "invocation": [sys.executable, *sys.argv],
            "project_root": str(ROOT),
            "tool": {"modelsim_bin_dir": str(SIM), "clock_hz": args.clock_hz},
            "profile": args.profile,
            "duration_seconds": args.duration_seconds,
            "trace_insert_packet": args.trace_insert_packet,
            "ppm": args.ppm,
            "configurations": args.configurations,
            "timing_summary": capture_summary,
            "inputs_sha256": input_hashes,
            "commands": commands,
            "results": results,
            "raw_logs": raw_logs,
        }
        (output_dir / "manifest.json").write_text(json.dumps(manifest, indent=2), encoding="utf-8")

    if args.clock_hz == DEFAULT_SIM_CLK_HZ:
        print("Comparison complete; reduced clock preserves the 44.1 kHz cadence and packet interval ratios.")
    else:
        print(f"Comparison complete at {args.clock_hz} Hz simulation clock.")
    print("The rate-guard case is diagnostic only; candidates use nominal playback rate and shifted watermarks.")
    if not results:
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
