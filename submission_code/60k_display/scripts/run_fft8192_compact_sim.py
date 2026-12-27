#!/usr/bin/env python3
"""Run the standalone compact FFT against independent NumPy FFT vectors."""
from __future__ import annotations

import csv
import math
import os
from pathlib import Path
import random
import re
import shutil
import subprocess
import tempfile

import numpy as np
from gowin_toolchain import primitive_sim_library

ROOT = Path(__file__).resolve().parents[1]
RTL = ROOT / "src/hdmi_spectrum/fft/fft8192_compact.v"
TB = ROOT / "sim/tb_fft8192_compact.sv"
MODELSIM = Path(r"D:\modelsim\win64")
PRIM = primitive_sim_library()
N = 8192


def vector(name: str) -> np.ndarray:
    n = np.arange(N, dtype=np.float64)
    if name == "impulse_complex":
        x = np.zeros(N, dtype=np.complex128)
        x[0] = 12000 - 7000j
    elif name == "dc":
        x = np.full(N, 128 - 64j, dtype=np.complex128)
    elif name == "tone_positive":
        x = 5000 * np.exp(2j * np.pi * 37 * n / N)
    elif name == "tone_negative":
        x = 3000 * np.exp(-2j * np.pi * 211 * n / N)
    elif name == "random_complex":
        rng = random.Random(0x8192)
        x = np.array([complex(rng.randrange(-2048, 2048), rng.randrange(-2048, 2048)) for _ in range(N)])
    elif name == "quiet_tone":
        x = 25 * np.exp(2j * np.pi * 73 * n / N)
    else:
        raise ValueError(name)
    # Mirror the testbench's signed 16-bit conversion (round-to-nearest via $rtoi truncation).
    return np.trunc(x.real).astype(np.int16).astype(np.float64) + 1j * np.trunc(x.imag).astype(np.int16).astype(np.float64)


def write_input(path: Path, x: np.ndarray) -> None:
    with path.open("w", encoding="ascii", newline="\n") as f:
        for re_, im_ in zip(x.real.astype(np.int32), x.imag.astype(np.int32)):
            f.write(f"{(int(re_) & 0xffff):04x}{(int(im_) & 0xffff):04x}\n")


def run_case(work: Path, name: str, stall: bool = False) -> tuple[np.ndarray, int]:
    x = vector(name)
    src = work / f"{name}.hex"
    dst = work / f"{name}.csv"
    write_input(src, x)
    log = work / f"{name}.log"
    command = [str(MODELSIM / "vsim.exe"), "-c", "-lib", "work", "-gUSE_STALL=" + ("1" if stall else "0"), "tb_fft8192_compact",
               f"+INPUT={src}", f"+OUTPUT={dst}", "-do", "run -all; quit -f"]
    with log.open("w", encoding="utf-8") as fp:
        p = subprocess.run(command, cwd=work, stdout=fp, stderr=subprocess.STDOUT, timeout=180)
    output = log.read_text(encoding="utf-8", errors="replace")
    if p.returncode or "PASS accepted=8192 outputs=8192" not in output or "FATAL" in output:
        raise RuntimeError(f"ModelSim failed for {name}:\n{output[-3000:]}")
    rows = np.loadtxt(dst, delimiter=",", dtype=np.int64)
    if rows.shape != (N, 3) or not np.array_equal(rows[:, 0], np.arange(N)):
        raise RuntimeError(f"bad output order/length for {name}: shape={rows.shape}")
    got = rows[:, 1].astype(np.float64) + 1j * rows[:, 2].astype(np.float64)
    m = re.search(r"latency=(\d+)", output)
    return got, int(m.group(1)) if m else -1


def main() -> None:
    for p in (MODELSIM / "vlib.exe", MODELSIM / "vlog.exe", MODELSIM / "vsim.exe", PRIM, RTL, TB):
        if not p.is_file():
            raise FileNotFoundError(p)
    scratch_root = ROOT / "build" / "compact_fft"
    scratch_root.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="fft8192_compact_", dir=scratch_root) as td:
        work = Path(td)
        shutil.copy2(RTL.parent / "twiddle_pair.mem", work / "twiddle_pair.mem")
        # The RTL's relative ROM paths are project-root relative.
        memdir = work / "src/hdmi_spectrum/fft"
        memdir.mkdir(parents=True)
        shutil.copy2(RTL.parent / "twiddle_pair.mem", memdir / "twiddle_pair.mem")
        subprocess.run([str(MODELSIM / "vlib.exe"), "work"], cwd=work, check=True, stdout=subprocess.DEVNULL)
        compile_log = work / "compile.log"
        with compile_log.open("w", encoding="utf-8") as fp:
            p = subprocess.run([str(MODELSIM / "vlog.exe"), "-work", "work", str(PRIM), str(RTL), str(TB)], cwd=work, stdout=fp, stderr=subprocess.STDOUT)
        if p.returncode:
            raise RuntimeError(compile_log.read_text(encoding="utf-8", errors="replace")[-5000:])
        print("Case,peak_bin,max_abs_error,rms_error,latency_cycles")
        for name in ("impulse_complex", "dc", "tone_positive", "tone_negative", "random_complex", "quiet_tone"):
            x = vector(name)
            got, latency = run_case(work, name)
            ref = np.fft.fft(x) / N
            err = np.abs(got - ref)
            peak = int(np.argmax(np.abs(got)))
            # Fixed-point stage truncation and Q1.15 twiddle quantization are expected;
            # require <= 12 LSB peak complex error and <= 3 LSB RMS.
            maxerr, rmserr = float(err.max()), float(np.sqrt(np.mean(err * err)))
            if maxerr > 12.0 or rmserr > 3.0:
                raise AssertionError(f"{name}: error too large max={maxerr:.3f} rms={rmserr:.3f}")
            if name == "tone_positive" and abs(peak - 37) > 1:
                raise AssertionError(f"positive tone peak at {peak}, expected 37")
            if name == "tone_negative" and abs(peak - (N - 211)) > 1:
                raise AssertionError(f"negative tone peak at {peak}, expected {N-211}")
            print(f"{name},{peak},{maxerr:.4f},{rmserr:.4f},{latency}")
        x = vector("random_complex")
        got, latency = run_case(work, "random_complex", stall=True)
        err = np.abs(got-np.fft.fft(x)/N)
        if float(err.max())>12.0 or float(np.sqrt(np.mean(err*err)))>3.0:
            raise AssertionError("stalled-input random vector exceeded error tolerance")
        print(f"random_complex_stall,{int(np.argmax(np.abs(got)))},{float(err.max()):.4f},{float(np.sqrt(np.mean(err*err))):.4f},{latency}")
        print("PASS: standalone FFT agrees with NumPy FFT/N within declared fixed-point tolerance")


if __name__ == "__main__":
    main()
