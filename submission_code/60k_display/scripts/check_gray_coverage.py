#!/usr/bin/env python3
"""Audit targeted Gowin setup paths for asynchronous FIFO Gray synchronizers.

This proves reported path coverage, bit correspondence, and positive setup
slack. It does not by itself prove that an 8 ns max-delay exception was
accepted; inspect the exception and per-path constraint details separately.
"""

import argparse
import json
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import check_timing  # noqa: E402


GROUPS = (
    ("pcm_wr", "u_pcm_fifo", "wr_gray_rsync1", "wr_gray", "wr_bin", 13),
    ("pcm_rd", "u_pcm_fifo", "rd_gray_wsync1", "rd_consume_gray", "rd_consume_bin", 13),
    ("arp_wr", "u_arp_tx_fifo", "wr_gray_rsync1", "wr_gray", "wr_bin", 8),
    ("arp_rd", "u_arp_tx_fifo", "rd_gray_wsync1", "rd_consume_gray", "rd_consume_bin", 8),
)


def _pin_token(value):
    return re.sub(r"\s+", "", value).replace("\\", "")


def _parse_dest(value):
    value = _pin_token(value)
    for _, inst, sync, _, _, width in GROUPS:
        m = re.fullmatch(re.escape(inst) + r"/" + re.escape(sync) + r"_(\d+)_s0/D", value)
        if m:
            idx = int(m.group(1))
            if idx < width:
                return inst, sync, idx
            return inst, sync, None
    return None


def _source_ok(group, idx, source):
    _, inst, _, gray, binary, width = group
    source = _pin_token(source)
    # Gowin may suffix a mapped register with a stage number; the logical
    # net and bit index are the evidence here, not that implementation suffix.
    allowed = [rf"{re.escape(inst)}/{re.escape(gray)}_{idx}_s\d+/Q"]
    if idx == width - 1:
        allowed.append(rf"{re.escape(inst)}/{re.escape(binary)}_{idx}_s\d+/Q")
    return any(re.fullmatch(pattern, source) for pattern in allowed)


def audit(report_path):
    doc = Path(report_path).read_text(encoding="utf-8", errors="replace")
    tables = check_timing._tables_by_anchor(doc)
    rows = tables.get("Setup_Slack_Table", [])
    out = {
        "report": str(Path(report_path)),
        "status": "UNRESOLVED",
        "claim": "coverage_reported_positive",
        "scope": "reported setup-path coverage, exact source/destination bit correspondence, and positive reported slack only",
        "setup_rows_merged": len(rows),
        "groups": {},
        "rejected_paths": [],
        "negative_paths": [],
        "missing_slack_paths": [],
    }
    indexed = {}
    for row in rows:
        if len(row) < 4:
            continue
        src, dst = row[2], row[3]
        parsed = _parse_dest(dst)
        if not parsed:
            continue
        inst, sync, idx = parsed
        candidates = [g for g in GROUPS if g[1] == inst and g[2] == sync]
        if idx is None or not candidates:
            out["rejected_paths"].append({"source": src, "destination": dst,
                                           "reason": "destination index out of range"})
            continue
        group = candidates[0]
        slack = check_timing._num(row[1])
        record = {"source": src, "destination": dst, "slack_ns": slack,
                  "source_valid": _source_ok(group, idx, src)}
        indexed.setdefault((group[0], idx), []).append(record)
        if not record["source_valid"]:
            out["rejected_paths"].append({**record, "reason": "source is not the corresponding Gray bit or permitted same-bit MSB binary alias"})
        if slack is None:
            out["missing_slack_paths"].append({"source": src, "destination": dst})
        elif slack < 0:
            out["negative_paths"].append({**record, "reason": "negative setup slack"})

    missing_total = 0
    for group in GROUPS:
        name, inst, sync, _, _, width = group
        bits = []
        missing = []
        for idx in range(width):
            paths = indexed.get((name, idx), [])
            valid = [p for p in paths if p["source_valid"] and p["slack_ns"] is not None and p["slack_ns"] >= 0]
            if not paths or not valid:
                missing.append(idx)
            bits.append({"index": idx, "destination": f"{inst}/{sync}_{idx}_s0/D",
                         "paths": paths, "covered_positive": bool(valid)})
        missing_total += len(missing)
        out["groups"][name] = {"instance": inst, "destination_stage": sync,
                               "expected_indices": list(range(width)),
                               "missing_indices": missing, "bits": bits}

    out["missing_or_unresolved_count"] = missing_total + len(out["missing_slack_paths"])
    if out["negative_paths"] or out["rejected_paths"]:
        out["status"] = "FAIL"
        code = 1
    elif out["missing_or_unresolved_count"]:
        out["status"] = "UNRESOLVED"
        code = 2
    else:
        out["status"] = "coverage_reported_positive"
        code = 0
    return out, code


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("report", help="Gowin *_tr_content.html timing report")
    ap.add_argument("--json", required=True, help="write machine-readable audit JSON")
    args = ap.parse_args(argv)
    try:
        result, code = audit(args.report)
    except (OSError, UnicodeError) as exc:
        result = {"report": args.report, "status": "UNRESOLVED", "error": str(exc)}
        code = 2
    out = Path(args.json)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(result, indent=2), encoding="utf-8")
    print(f"{result['status']}: {result.get('missing_or_unresolved_count', 'n/a')} missing/unresolved; JSON {out}")
    return code


if __name__ == "__main__":
    raise SystemExit(main())
