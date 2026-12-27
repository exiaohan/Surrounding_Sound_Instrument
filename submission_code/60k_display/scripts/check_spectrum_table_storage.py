"""Exhaustively preserve the DSP lookup values while comparing RAM mapping."""
from pathlib import Path
import re
import subprocess
import tempfile
import xml.etree.ElementTree as ET

from gowin_toolchain import gowin_ide

ROOT = Path(__file__).resolve().parents[1]
MODELSIM = Path(r"D:\modelsim\win64")


def gowin_synthesis() -> Path:
    """Locate GowinSynthesis.exe via GOWIN_SH/GOWIN_HOME, then the default install."""
    return gowin_ide() / "bin" / "GowinSynthesis.exe"


def run(args, cwd):
    p = subprocess.run([str(x) for x in args], cwd=cwd, capture_output=True,
                       text=True, errors="replace", timeout=180)
    if p.returncode:
        raise RuntimeError(p.stdout + p.stderr)
    return p.stdout + p.stderr


def main():
    source = ROOT / "src/hdmi_spectrum/spectrum/spectrum_tables.v"
    baseline = ROOT / "build/memory_optimization_baseline/spectrum_tables.v"
    old = baseline.read_text(encoding="utf-8")
    new = source.read_text(encoding="utf-8")
    # Check every literal assignment, not merely the storage directive.
    assignments = lambda s: re.findall(r"(\w+)\[(\d+)\]\s*=\s*([^;]+);", s)
    if assignments(old) != assignments(new):
        raise RuntimeError("ROM contents changed")
    bench = r'''
module tb;
reg clk=0; always #5 clk=~clk;
reg [11:0] addr=0;
wire [15:0] a,b;
wire [6:0] c,d;
wire [5:0] e,f;
spectrum_tables_dsp original(.clk(clk),.hann_addr(addr),.hann_data(a),
 .bnote_addr(addr),.bnote_data(c),.l2_addr(addr[5:0]),.l2_data(e),
 .sine_addr_l(10'd0),.sine_addr_r(10'd0),.sine_data_l(),.sine_data_r());
spectrum_tables_dsp_candidate candidate(.clk(clk),.hann_addr(addr),.hann_data(b),
 .bnote_addr(addr),.bnote_data(d),.l2_addr(addr[5:0]),.l2_data(f),
 .sine_addr_l(10'd0),.sine_addr_r(10'd0),.sine_data_l(),.sine_data_r());
integer i;
initial begin
 for(i=0;i<4096;i=i+1) begin
  @(negedge clk); addr=i;
  @(posedge clk); #0.01;
  if({a,c,e} !== {b,d,f}) $fatal(1,"table mismatch addr=%0d",i);
 end
 $display("PASS all 4096 DSP table addresses and registered latency"); $finish;
end
endmodule
'''
    results = {}
    with tempfile.TemporaryDirectory(prefix="spectrum_table_storage_") as tmp:
        tmp = Path(tmp)
        (tmp / "old.v").write_text(old, encoding="utf-8")
        (tmp / "new.v").write_text(new.replace("module spectrum_tables_dsp",
            "module spectrum_tables_dsp_candidate").replace("module spectrum_tables_pix",
            "module spectrum_tables_pix_candidate"), encoding="utf-8")
        (tmp / "tb.sv").write_text(bench, encoding="utf-8")
        run([MODELSIM / "vlib.exe", "work"], tmp)
        run([MODELSIM / "vlog.exe", "-sv", "old.v", "new.v", "tb.sv"], tmp)
        out = run([MODELSIM / "vsim.exe", "-c", "-onfinish", "exit", "work.tb",
                   "-do", "run -all; quit -code 0"], tmp)
        if "PASS" not in out or "Fatal:" in out:
            raise RuntimeError(out)
        print("PASS all 4096 DSP table addresses and registered latency")
        for name, top in [("old", "spectrum_tables_dsp"),
                          ("new", "spectrum_tables_dsp_candidate")]:
            run([gowin_synthesis(), "-i", tmp / f"{name}.v", "-o", tmp / f"{name}.vg",
                 "-top", top, "-pn", "GW5AT-LV60PG484AC1/I0"], tmp)
            report = ET.parse(tmp / f"{name}_syn_rsc.xml").getroot()
            results[name] = {key: report.attrib.get(key, "0")
                            for key in ("Bsram", "Lut", "Register", "Ssram")}
        if int(results["new"]["Bsram"]) >= int(results["old"]["Bsram"]):
            raise RuntimeError(f"No BSRAM reduction: {results}")
        print(results)


if __name__ == "__main__":
    main()
