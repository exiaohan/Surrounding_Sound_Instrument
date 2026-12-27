#!/usr/bin/env python3
"""Parse a Gowin place-and-route timing report (*_tr_content.html).

Gowin writes the real report to impl/pnr/<name>_tr_content.html
(<name>.tr.html is only a small frame that loads it).

Usage:
    python check_timing.py <..._tr_content.html> [--paths 5]

Exit code 0 = setup/hold clean, 1 = real setup/hold violation, 2 = parse error.

Why this script exists: the report contains several look-alike tables and every
data row is full of bare numbers, so hand-rolled regex over the flattened text
goes wrong.  Concrete traps this avoids:

  * "Path Slack" tables exist for Setup, Hold, Recovery AND Removal.  Only
    Setup/Hold feed the TNS summary.  Recovery/Removal on asynchronous reset
    pins (e.g. the RESET input of a TMDS SerDes hard block) are reported but
    never summed. The STA run-summary violated-endpoint counters are checked
    independently: they can be nonzero even when TNS or the truncated path
    tables show no negative path, and unresolved counts fail closed.
  * A 150 MHz clock has period 6.667, which looks exactly like a slack value
    once the text is flattened.
  * Gowin's generator occasionally omits a closing </td> (see the Clock
    Summary table), so cells are split on the opening tag, not on td/td pairs.

Tables are identified by their preceding <a name="..."> anchor.
"""

import argparse
import html
import re
import sys
from pathlib import Path

TAG_RE = re.compile(r"<[^>]+>")
ROW_RE = re.compile(r"<tr[^>]*>(.*?)</tr>", re.S)
TABLE_RE = re.compile(r"<table[^>]*>(.*?)</table>", re.S)
ANCHOR_RE = re.compile(r'<a\s+name="([^"]+)"', re.I)

WANTED = (
    "STA_Tool_Run_Summary",
    "Clock_Report",
    "Max_Frequency_Report",
    "Total_Negative_Slack_Report",
    "Setup_Slack_Table",
    "Hold_Slack_Table",
    "Recovery_Slack_Table",
    "Removal_Slack_Table",
)


def _cells(row_html):
    out = []
    for chunk in re.split(r"<t[dh][^>]*>", row_html)[1:]:
        text = html.unescape(TAG_RE.sub("", chunk)).strip()
        out.append(re.sub(r"\s+", " ", text))
    return out


def _rows(table_html):
    out = []
    for row in ROW_RE.findall(table_html):
        cells = _cells(row)
        if cells:
            out.append(cells)
    return out


def _tables_by_anchor(doc):
    """anchor name -> data rows (header dropped) for the tables we care about."""
    anchors = [(m.start(), m.group(1)) for m in ANCHOR_RE.finditer(doc)]
    found = {}
    for m in TABLE_RE.finditer(doc):
        name = ""
        for pos, anchor in anchors:
            if pos < m.start():
                name = anchor
            else:
                break
        name = re.sub(r"(?<=Table)\d+$", "", name)
        if name in WANTED:
            rows = _rows(m.group(1))
            if len(rows) > 1:
                found.setdefault(name, []).extend(rows[1:])
    return found


def _num(value):
    value = value.replace("\u2212", "-").replace("(MHz)", "").strip()
    m = re.match(r"[-+]?\d+(?:\.\d+)?", value)
    return float(m.group(0)) if m else None


def _worst(rows):
    candidates = [(_num(r[1]), r) for r in rows
                  if len(r) > 1 and _num(r[1]) is not None]
    if not candidates:
        return None, None
    return min(candidates, key=lambda item: item[0])


def header_violation_counts(doc):
    """Return Gowin STA header setup/hold violation counts, or None if absent.

    These counters are independent evidence. In particular, a zero TNS or a
    positive truncated path table must not override a nonzero header count.
    """
    labels = {
        "Numbers of Setup Violated Endpoints": "setup",
        "Numbers of Hold Violated Endpoints": "hold",
    }
    counts = {"setup": None, "hold": None}
    for row in _tables_by_anchor(doc).get("STA_Tool_Run_Summary", []):
        if len(row) < 2 or row[0] not in labels:
            continue
        value = row[1].replace(",", "").strip()
        if re.fullmatch(r"\d+", value):
            counts[labels[row[0]]] = int(value)
    return counts


def negative_endpoint_counts(tables, kind):
    """Count distinct negative-slack endpoints visible in merged path tables."""
    return len(negative_endpoint_set(tables, kind))


def negative_endpoint_set(tables, kind):
    """Return endpoints with negative slack in all reported tables of a class."""
    return {row[3] for row in tables.get(kind + "_Slack_Table", [])
            if len(row) >= 4 and _num(row[1]) is not None and _num(row[1]) < 0}


def negative_endpoint_family(tables, kinds):
    """Summarize a project-level union of negative endpoints across check classes.

    The family grouping is an empirical reconciliation aid for this project's
    Gowin reports, not a claim about the vendor's formal header-counter rules.
    """
    endpoint_sets = {kind.lower(): negative_endpoint_set(tables, kind) for kind in kinds}
    union = set().union(*endpoint_sets.values()) if endpoint_sets else set()
    counts = {kind: len(endpoints) for kind, endpoints in endpoint_sets.items()}
    overlap = sum(counts.values()) - len(union)
    return {
        "check_classes": [kind.lower() for kind in kinds],
        "negative_endpoints_by_class": counts,
        "unique_negative_endpoints_union": len(union),
        "duplicate_class_endpoint_observations": overlap,
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("report", help="path to *_tr_content.html")
    ap.add_argument("--paths", type=int, default=5, help="how many worst setup paths to print")
    args = ap.parse_args()

    path = Path(args.report)
    if not path.exists():
        print("ERROR: file not found: %s" % path, file=sys.stderr)
        return 2
    doc = path.read_text(encoding="utf-8", errors="replace")
    tables = _tables_by_anchor(doc)
    if not tables:
        print("ERROR: no timing tables found -- is this really *_tr_content.html?", file=sys.stderr)
        return 2
    if not tables.get("Setup_Slack_Table") or not tables.get("Hold_Slack_Table"):
        print("ERROR: missing setup/hold path table; refusing to claim timing met", file=sys.stderr)
        return 2
    header_counts = header_violation_counts(doc)
    if header_counts["setup"] is None or header_counts["hold"] is None:
        print("ERROR: missing STA header setup/hold violated-endpoint counts; refusing to claim timing met",
              file=sys.stderr)
        return 2

    ok = True

    print("== STA header violated-endpoint counts (independent of TNS/path truncation) ==")
    for kind in ("setup", "hold"):
        count = header_counts[kind]
        visible = negative_endpoint_counts(tables, kind.title())
        if count:
            ok = False
            status = "matches visible negative endpoints" if count == visible else "UNMAPPED / count differs from visible path rows"
            print("  %s: %d violated endpoints; %d distinct negative endpoints in reported path tables; %s"
                  % (kind, count, visible, status))
            print("  FAIL: nonzero STA header count is conservatively treated as unresolved timing failure.")
        else:
            print("  %s: 0 violated endpoints" % kind)

    # This union is an empirical aid for relating the summary counters to
    # separately reported recovery/removal checks. It is not an official
    # statement of Gowin's header-counter semantics and never waives failures.
    print("== Project empirical endpoint-family mapping (not vendor-defined semantics) ==")
    for label, kinds in (("setup + recovery", ("Setup", "Recovery")),
                         ("hold + removal", ("Hold", "Removal"))):
        family = negative_endpoint_family(tables, kinds)
        details = ", ".join("%s=%d" % (kind, count)
                             for kind, count in family["negative_endpoints_by_class"].items())
        print("  %s: %d unique negative endpoints (%s; %d duplicate class observations)"
              % (label, family["unique_negative_endpoints_union"], details,
                 family["duplicate_class_endpoint_observations"]))

    print("== Clock summary ==")
    for row in tables.get("Clock_Report", []):
        # NO. | Clock Name | Type | Period | Frequency(MHz) | Rise | Fall | ...
        if len(row) >= 5:
            print("  %-56s %8s ns  %9s MHz" % (row[1], row[3], row[4]))

    print("\n== Max frequency ==")
    for row in tables.get("Max_Frequency_Report", []):
        # NO. | Clock Name | Constraint | Actual Fmax | Logic Level | Entity
        if len(row) < 4:
            continue
        constraint, actual = _num(row[2]), _num(row[3])
        good = constraint is not None and actual is not None and actual >= constraint
        ok = ok and good
        print("  %-56s constraint %8s   actual %8s MHz   %s"
              % (row[1], row[2].replace("(MHz)", ""), row[3].replace("(MHz)", ""),
                 "PASS" if good else "FAIL"))

    print("\n== Vendor total negative slack (Setup + Hold only) ==")
    for row in tables.get("Total_Negative_Slack_Report", []):
        if len(row) < 3:
            continue
        value = _num(row[2])
        if value is not None and value < 0.0:
            ok = False
        print("  %-56s %-6s TNS %s" % (row[0], row[1], row[2]))

    setup = tables.get("Setup_Slack_Table", [])
    # --paths only limits printed detail. Inspect every merged table row,
    # including targeted report_timing tables appended after the global report.
    setup_worst, _ = _worst(setup)
    if setup_worst is not None and setup_worst < 0.0:
        ok = False
    if not tables.get("Hold_Slack_Table"):
        print("ERROR: no hold path table; refusing to claim timing met")
        ok = False
    print("\n== Worst setup paths ==")
    if not setup:
        print("  ERROR: no setup path table; refusing to claim timing met")
        ok = False
    for row in setup[: args.paths]:
        if len(row) < 4:
            continue
        if (_num(row[1]) or 0.0) < 0.0:
            ok = False
        print("  #%-3s slack %+9s ns" % (row[0], row[1]))
        print("        from %s" % row[2])
        print("          to %s" % row[3])

    for label, key in (("Hold", "Hold_Slack_Table"),):
        rows = tables.get(key, [])
        worst, _ = _worst(rows)
        if worst is not None:
            if worst < 0.0:
                ok = False
            print("\n== %s ==\n  worst slack %+.3f ns  (%d paths reported)" % (label, worst, len(rows)))

    # TNS omits async reset checks; every reported recovery/removal violation
    # still fails this checker and must be resolved rather than waived by TNS.
    for label, key in (("Recovery", "Recovery_Slack_Table"), ("Removal", "Removal_Slack_Table")):
        rows = tables.get(key, [])
        worst, row = _worst(rows)
        if worst is None:
            continue
        print("\n== %s (independent of TNS) ==\n  worst slack %+.3f ns  (%d paths)"
              % (label, worst, len(rows)))
        print("  endpoint: %s" % row[3])
        if worst < 0.0:
            ok = False
            print("  FAIL: asynchronous reset release does not meet the reported timing check.")

    print("\n== Verdict ==")
    print("  TIMING MET" if ok else "  TIMING VIOLATED (see FAIL / negative rows above)")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
