#!/usr/bin/env python3
"""Extract routed RGMII TX output arcs from a Gowin SDF; evidence only, not board signoff."""
from __future__ import annotations
import argparse, hashlib, json, re
from datetime import datetime, timezone
from pathlib import Path

TRIPLET = re.compile(r"\(?\s*(-?\d+(?:\.\d+)?)\s*:\s*(-?\d+(?:\.\d+)?)\s*:\s*(-?\d+(?:\.\d+)?)\s*\)?")
CELL_HEAD = re.compile(r"\(CELL\s*\(CELLTYPE\s+\"([^\"]+)\"\)\s*\(INSTANCE\s+([^\s)]+)\)", re.S)
INTERCONNECT = re.compile(r"\(INTERCONNECT\s+([^\s()]+)\s+([^\s()]+)\s+\(([^()]*)\)\s*\)", re.S)
IOPATH_HEAD = re.compile(r"\(IOPATH\s+([^\s()]+)\s+([^\s()]+)", re.S)

def norm(s: str) -> str:
    return s.replace(r"\/", "/").replace(r"\[", "[").replace(r"\]", "]").replace(r"\.", ".")

def balanced_end(data: str, start: int) -> int:
    depth = 0; quote = False; escaped = False
    for i in range(start, len(data)):
        c = data[i]
        if escaped: escaped = False; continue
        if c == "\\": escaped = True; continue
        if c == '"': quote = not quote
        elif not quote:
            if c == "(": depth += 1
            elif c == ")":
                depth -= 1
                if depth == 0: return i + 1
    raise ValueError(f"unclosed S-expression at byte {start}")

def audit_text(data: str, source="<memory>", sha256=None, mtime=None):
    cells = {}; pos = 0
    while True:
        start = data.find("(CELL", pos)
        if start < 0: break
        end = balanced_end(data, start); block = data[start:end]; h = CELL_HEAD.search(block)
        if h:
            arcs = {}
            for a in IOPATH_HEAD.finditer(block):
                expr = block[a.start():balanced_end(block, a.start())]
                vals = [tuple(float(v) for v in x.groups()) for x in TRIPLET.finditer(expr)]
                arcs[(a.group(1), a.group(2))] = vals
            cells[norm(h.group(2))] = {"type": h.group(1), "arcs": arcs}
        pos = end
    nets = []
    for m in INTERCONNECT.finditer(data):
        mt = TRIPLET.fullmatch(m.group(3))
        nets.append((norm(m.group(1)), norm(m.group(2)), tuple(float(v) for v in mt.groups()) if mt else None))

    outputs = []
    for obuf, cell in cells.items():
        if cell["type"] != "OBUF" or not re.search(r"rgmii_tx(?:c|d|_ctl)", obuf, re.I): continue
        reasons = []
        incoming = [(src, delay) for src, dst, delay in nets if dst == obuf + "/I"]
        src, qnet = incoming[0] if len(incoming) == 1 else (None, None)
        if len(incoming) != 1: reasons.append(f"OBUF input interconnect count is {len(incoming)}")
        qm = re.match(r"(.+)/(Q[01])$", src or ""); oddr, qpin = (qm.group(1), qm.group(2)) if qm else (None, None)
        if not qm: reasons.append("OBUF input source does not resolve to ODDR Q0/Q1")
        oddr_cell = cells.get(oddr, {})
        clk_incoming = [(fr, d) for fr, to, d in nets if oddr and to == oddr + "/CLK"]
        clk_source, clk_net = clk_incoming[0] if len(clk_incoming) == 1 else (None, None)
        if len(clk_incoming) != 1: reasons.append(f"ODDR clock interconnect count is {len(clk_incoming)}")
        expected_pll = bool(re.search(r"(?:^|/)PLL_inst/CLKOUT3$", clk_source or ""))
        if not expected_pll: reasons.append("ODDR clock source is not PLL_inst/CLKOUT3")
        clk_arc = oddr_cell.get("arcs", {}).get(("CLK", qpin), [])
        obuf_arc = cell["arcs"].get(("I", "O"), [])
        transitions = []
        for idx, label in enumerate(("rise", "fall")):
            arc_index = idx if len(clk_arc) > 1 else 0
            oddr_delay = clk_arc[arc_index] if arc_index < len(clk_arc) else None
            out_index = idx if len(obuf_arc) > 1 else 0
            out_delay = obuf_arc[out_index] if out_index < len(obuf_arc) else None
            complete = (expected_pll and len(incoming) == 1 and len(clk_incoming) == 1 and
                        all(x is not None for x in (clk_net, oddr_delay, qnet, out_delay)))
            total = [sum(v) for v in zip(clk_net, oddr_delay, qnet, out_delay)] if complete else None
            transitions.append({"edge": label, "clock_source_to_oddr_clk": clk_net,
                                "oddr_clk_to_q": oddr_delay, "oddr_q_to_obuf_i": qnet,
                                "obuf_i_to_o": out_delay, "fpga_total_to_output": total,
                                "complete_from_expected_pll": complete})
        outputs.append({"obuf_instance": obuf, "obuf_input_source": src, "oddr_instance": oddr, "oddr_q_pin": qpin,
                        "obuf_incoming_count": len(incoming), "clock_incoming_count": len(clk_incoming),
                        "clock_source": clk_source, "expected_pll_source": expected_pll,
                        "oddr_arc_triplets": len(clk_arc), "obuf_arc_triplets": len(obuf_arc),
                        "single_iopath_triplet_applies_to_both_edges": {"oddr": len(clk_arc) == 1, "obuf": len(obuf_arc) == 1},
                        "transitions": transitions,
                        "status": "ARCS_PRESENT" if all(t["complete_from_expected_pll"] for t in transitions) else "UNRESOLVED",
                        "reasons": reasons})
    header = {}
    for key in ("SDFVERSION", "DESIGN", "VENDOR", "PROGRAM", "VERSION", "VOLTAGE", "PROCESS", "TEMPERATURE", "TIMESCALE"):
        m = re.search(r"\(" + key + r"\s+(\"[^\"]*\"|[^)]+)\)", data[:8192])
        if m: header[key.lower()] = m.group(1).strip().strip('"')
    return {"source": source, "sha256": sha256, "mtime": mtime, "header": header, "delay_triplet_order": "min:typ:max",
            "outputs": outputs, "physical_signoff": "NOT_EVALUATED", "board_phy_corner": "NOT_IN_SDF"}

def audit_file(path: Path):
    raw = path.read_bytes(); st = path.stat()
    return audit_text(raw.decode("latin1"), str(path), hashlib.sha256(raw).hexdigest(), datetime.fromtimestamp(st.st_mtime, timezone.utc).isoformat())

def main():
    ap = argparse.ArgumentParser(description=__doc__); ap.add_argument("--sdf", required=True, type=Path); ap.add_argument("--json", type=Path)
    args = ap.parse_args(); result = audit_file(args.sdf); out = json.dumps(result, indent=2)
    if args.json: args.json.write_text(out + "\n", encoding="utf-8")
    else: print(out)
if __name__ == "__main__": main()


