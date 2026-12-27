"""Check the compact FFT against the existing spectral display quality tests."""
from pathlib import Path
import subprocess
import tempfile
from gowin_toolchain import primitive_sim_library

ROOT = Path(__file__).resolve().parents[1]
TOOLS = Path(r"D:\modelsim\win64")
PRIM = primitive_sim_library()


def run(args, cwd):
    p = subprocess.run([str(x) for x in args], cwd=cwd, capture_output=True,
                       text=True, errors="replace", timeout=180)
    if p.returncode:
        raise RuntimeError(p.stdout + p.stderr)
    return p.stdout + p.stderr


def main():
    with tempfile.TemporaryDirectory(prefix="fft_compact_engine_") as tmp:
        tmp = Path(tmp)
        memdir = tmp / "src/hdmi_spectrum/fft"
        memdir.mkdir(parents=True)
        (memdir / "twiddle_pair.mem").write_bytes(
            (ROOT / "src/hdmi_spectrum/fft/twiddle_pair.mem").read_bytes())
        # The new transform trades execution time for RAM and adds one
        # twiddle-decode pipeline cycle per butterfly; allow two complete
        # channel transforms to drain. Keep all spectral assertions unchanged.
        bench = (ROOT / "sim/tb_fft_engine_quality.sv").read_text(encoding="utf-8")
        bench = bench.replace("repeat(160000)", "repeat(850000)")
        bench = bench.replace("FFT_8192 fft(", "FFT_8192_compact fft(")
        bench = bench.replace("Gowin FFT_8192 model", "compact FFT_8192 core")
        # Match HDMI-only's USE_LOGIC_FFT_TABLES=0 (synchronous block RAM).
        bench = bench.replace("spectrum_tables_dsp #(.USE_TEST_TONE(0))",
                              "spectrum_tables_dsp #(.USE_TEST_TONE(0),.USE_LOGIC_BIN_NOTE(0))")
        bench = bench.replace("fft_engine eng(",
                              "fft_engine #(.USE_REGISTER_TABLES(0)) eng(")
        bench = bench.replace(".wdog_hit(wdog));", ".wdog_hit(wdog),"
                              ".sample_store_fault(1'b0),.sample_read_ready(1'b0),"
                              ".sample_read_rsp_valid(1'b0),.sample_read_rsp_data(32'd0),"
                              ".sample_write_valid(),.sample_write_index(),"
                              ".sample_write_l(),.sample_write_r(),.sample_read_valid(),"
                              ".sample_read_index(),.fft_input_valid());")
        bench = bench.replace(".rst(fft_rst_local));", ".rst(fft_rst_local),.xn_valid(1'b1));")
        bench = bench.replace("wire [11:0] hann_addr", "GSR GSR(.GSRI(~reset));\n  wire [11:0] hann_addr")
        (tmp / "tb.sv").write_text(bench, encoding="utf-8")
        run([TOOLS / "vlib.exe", "work"], tmp)
        run([TOOLS / "vlog.exe", "-sv", PRIM,
             ROOT / "src/hdmi_spectrum/fft/fft8192_compact.v",
             ROOT / "src/hdmi_spectrum/spectrum/fft_engine.v",
             ROOT / "src/hdmi_spectrum/spectrum/spectrum_tables.v", tmp / "tb.sv"], tmp)
        for case in range(1, 5):
            out = run([TOOLS / "vsim.exe", "-c", "-onfinish", "exit",
                       "work.tb_fft_engine_quality", f"+CASE={case}",
                       "-do", "run -all; quit -code 0"], tmp)
            print(out, end="")
            if "PASS" not in out or "Fatal:" in out:
                raise RuntimeError(f"Compact FFT display quality failed: case {case}")


if __name__ == "__main__":
    main()
