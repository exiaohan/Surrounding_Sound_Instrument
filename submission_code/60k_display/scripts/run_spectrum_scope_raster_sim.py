"""Exercise the real spectrum_top/timing/scope/cache/renderer wiring at 1080p.

Reuse the pixel oracle from the cache test, replacing its synthetic timing and
copied hint logic with the production spectrum_top. Known complete DDR planes
are injected; this test isolates scan wiring, not the DDR PHY or FFT quality.
"""
from pathlib import Path
import hashlib
import json
import shutil
import subprocess
import tempfile
from gowin_toolchain import primitive_sim_library

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "build" / "hdmi_only"
TOOLS = Path(r"D:\modelsim\win64")
CACHE = "dut.u_scope.g_lis_ddr.u_bitmap"


def main():
    sources = sorted((ROOT / "src/hdmi_spectrum/spectrum").glob("*.v"))
    sources += [ROOT / "src/hdmi_spectrum/fft/fft8192_compact.v",
                ROOT / "src/hdmi_spectrum/video-misc/video_timing_ctrl.v"]
    primitives = primitive_sim_library()
    bench = (ROOT / "sim/tb_scope_ddr_pixel_align.sv").read_text()
    # Retain the independent expected-color oracle and DDR response model.
    start = bench.index("  reg [13:0] pixel_x=")
    end = bench.index("  reg [127:0] mem[0:2699];")
    production = """
  GSR GSR(.GSRI(1'b1));
  wire [13:0] pixel_x=dut.pixel_x, pixel_y=dut.pixel_y;
  wire [23:0] video_pixel;
  wire req_valid,req_write; reg req_ready=0;
  wire [27:0] req_addr; wire [127:0] req_wdata; wire [15:0] req_wmask;
  reg rsp_valid=0; reg [127:0] rsp_data=0;
  reg dsp_clk=0,audio_clk=0;
  always #6.667 dsp_clk=~dsp_clk;
  always #10 audio_clk=~audio_clk;
  spectrum_top #(.USE_DDR_BITMAP(1),.USE_COMPACT_FFT(1),
    .USE_DDR_FFT_SAMPLES(0),.USE_LOGIC_FFT_TABLES(0)) dut(
    .pixel_clock(clk),.dsp_clock(dsp_clk),.audio_clock(audio_clk),
    .reset(reset),.audio_reset_n(!reset),.aud_valid(1'b0),
    .aud_l(32'd0),.aud_r(32'd0),.aud_gap(1'b0),.stream_active(1'b0),
    .key_bits0(32'd0),.key_bits1(32'd0),.key_bits2(32'd0),.key_tgl(1'b0),
    .ddr_calibration_ready(1'b1),.ddr_calibration_good(1'b1),
    .ddr_req_valid(req_valid),.ddr_req_ready(req_ready),.ddr_req_write(req_write),
    .ddr_req_addr(req_addr),.ddr_req_wdata(req_wdata),.ddr_req_wmask(req_wmask),
    .ddr_rsp_valid(rsp_valid),.ddr_rsp_data(rsp_data),
    .fft_ddr_calibrated(1'b0),.fft_ddr_fault(1'b0),.fft_ddr_req_ready(1'b0),
    .fft_ddr_rsp_valid(1'b0),.fft_ddr_rsp_data(128'd0),
    .video_pixel_even(video_pixel));
  wire scan_miss=dut.u_scope.g_lis_ddr.u_bitmap.scan_miss;
  wire access_error=dut.u_scope.g_lis_ddr.u_bitmap.error;
"""
    bench = bench[:start] + production + bench[end:]
    bench = bench.replace("module tb_scope_ddr_pixel_align", "module tb_spectrum_scope_raster")
    bench = bench.replace("[0:9]", "[0:10]").replace("p<=9", "p<=10")
    for name in ("xp", "yp", "vp"):
        bench = bench.replace(name + "[9]", name + "[10]")
    bench = bench.replace("vp[0]<=!reset;", "vp[0]<=!reset && dut.tmg_den;")
    begin = bench.index("    repeat(6) @(negedge clk); reset=0;")
    finish = bench.index("    if(checked!=640*360)")
    bench = bench[:begin] + f"""
    // Keep the injected planes immutable; exercise all production scan logic.
    force {CACHE}.begin_frame=0;
    force {CACHE}.frame_complete=0;
    repeat(6) @(negedge clk); reset=0;
    repeat(12) @(negedge clk);
    {CACHE}.display_valid=1; {CACHE}.old_valid=1;
    {CACHE}.display_plane=0; {CACHE}.old_plane=1; {CACHE}.work_plane=2;
    // Advance only the counters, then let the real timing controller run
    // every cycle of all 360 rows including both horizontal blank intervals.
    dut.video_timing_ctrl_inst0.v_pos=760;
    dut.video_timing_ctrl_inst0.h_pos=2199;
    wait(dut.video_timing_ctrl_inst0.v_pos==1121);
    repeat(30) @(negedge clk);
""" + bench[finish:]
    bench = bench.replace("PASS DDR renderer/cache full scan", "PASS production spectrum_top raster")
    paths = sources + [ROOT / "sim/tb_scope_ddr_pixel_align.sv"]
    hashes = {str(p.relative_to(ROOT)): hashlib.sha256(p.read_bytes()).hexdigest() for p in paths}
    record = {"status": "FAIL", "inputs_sha256": hashes}
    log = []
    try:
        OUT.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="spectrum_raster_", dir=OUT) as directory:
            scratch = Path(directory)
            (scratch / "tb.sv").write_text(bench)
            shutil.copy2(TOOLS.parent / "modelsim.ini", scratch / "modelsim.ini")
            for name in ("piano_map.mem", "piano_bar_map.mem"):
                shutil.copy2(ROOT / name, scratch / name)
            (scratch / "src/hdmi_spectrum/fft").mkdir(parents=True)
            shutil.copy2(ROOT / "src/hdmi_spectrum/fft/twiddle_pair.mem",
                         scratch / "src/hdmi_spectrum/fft/twiddle_pair.mem")

            def run(tool, *args):
                result = subprocess.run([str(TOOLS / (tool + ".exe")), *map(str, args)],
                                        cwd=scratch, capture_output=True, text=True,
                                        errors="replace", timeout=240)
                output = result.stdout + result.stderr
                log.extend([tool + " " + " ".join(map(str, args)), output])
                if result.returncode or "** Error:" in output or "** Fatal:" in output:
                    raise RuntimeError(tool + " failed: " + output[-3000:])
                return output

            run("vlib", "work")
            run("vmap", "work", "work")
            run("vlog", "-sv", "-work", "work", primitives, *sources, scratch / "tb.sv")
            output = run("vsim", "-c", "-quiet", "work.tb_spectrum_scope_raster", "-do",
                         "onerror {quit -code 1}; run -all; quit -f")
            assert "PASS production spectrum_top raster pixels=230400 row-bursts=2160" in output
            record.update(status="PASS", visible_pixels=230400, row_bursts=2160)
    finally:
        record["inputs_unchanged"] = all(hashlib.sha256((ROOT / p).read_bytes()).hexdigest() == h
                                         for p, h in hashes.items())
        (OUT / "spectrum_raster_sim.json").write_text(json.dumps(record, indent=2) + "\n")
        (OUT / "spectrum_raster_sim.log").write_text("\n".join(log), encoding="utf-8")
    assert record["inputs_unchanged"]
    print("PASS production spectrum_top, timing, scope, cache and renderer: 230400 pixels, 2160 bursts")


if __name__ == "__main__":
    main()
