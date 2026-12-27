"""Unit tests for exact, merged-table Gray synchronizer coverage auditing."""

import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import check_gray_coverage as gray  # noqa: E402


GROUPS = gray.GROUPS


def row_for(group, idx, slack="0.250", source_override=None, dest_override=None):
    _, inst, sync, srcstem, _, width = group
    source = source_override or f"{inst}/{srcstem}_{idx}_s1/Q"
    dest = dest_override or f"{inst}/{sync}_{idx}_s0/D"
    return f"<tr><td>1</td><td>{slack}</td><td>{source}</td><td>{dest}</td></tr>"


def report_with(setup_tables, recovery_rows=""):
    parts = []
    for i, body in enumerate(setup_tables, 1):
        parts.append(f'<a name="Setup_Slack_Table{i}"></a><table><tr><th>No</th><th>Slack</th><th>From</th><th>To</th></tr>{body}</table>')
    if recovery_rows:
        parts.append(f'<a name="Recovery_Slack_Table1"></a><table><tr><th>No</th><th>Slack</th><th>From</th><th>To</th></tr>{recovery_rows}</table>')
    return "\n".join(parts)


def run_doc(doc, recovery_rows=""):
    with tempfile.TemporaryDirectory() as td:
        path = Path(td) / "fake_tr_content.html"
        path.write_text(doc + "\n" + (f'<a name=\"Recovery_Slack_Table1\"></a><table><tr><th>No</th><th>Slack</th><th>From</th><th>To</th></tr>{recovery_rows}</table>' if recovery_rows else ""), encoding="utf-8")
        return gray.audit(path)


def complete_rows(binary_msb=False):
    rows = []
    for group in GROUPS:
        _, inst, _, _, binary, width = group
        for idx in range(width):
            source = f"{inst}/{binary}_{idx}_s1/Q" if binary_msb and idx == width - 1 else None
            rows.append(row_for(group, idx, source_override=source))
    return rows


class GrayCoverageTests(unittest.TestCase):
    def test_all_42_bits_covered_and_tables_are_merged(self):
        rows = complete_rows()
        doc = report_with(["".join(rows[:21]), "".join(rows[21:])])
        result, code = run_doc(doc)
        self.assertEqual(code, 0)
        self.assertEqual(result["status"], "coverage_reported_positive")
        self.assertEqual(sum(len(g["expected_indices"]) for g in result["groups"].values()), 42)
        self.assertEqual(result["setup_rows_merged"], 42)

    def test_missing_msb_is_unresolved(self):
        rows = complete_rows()
        rows = [r for r in rows if not any(r"_12_s0/D" in r and "u_pcm_fifo" in r for _ in [0])]
        result, code = run_doc(report_with(["".join(rows)]))
        self.assertEqual(code, 2)
        self.assertEqual(result["groups"]["pcm_wr"]["missing_indices"], [12])

    def test_same_bit_binary_msb_alias_is_accepted(self):
        result, code = run_doc(report_with(["".join(complete_rows(binary_msb=True))]))
        self.assertEqual(code, 0)
        self.assertIn("u_pcm_fifo/wr_bin_12_s1/Q",
                      result["groups"]["pcm_wr"]["bits"][12]["paths"][0]["source"])

    def test_candidate_gray_source_does_not_cover_destination(self):
        rows = complete_rows()
        target = GROUPS[0]
        rows[0] = row_for(target, 0, source_override="u_pcm_fifo/wr_gray_plus1_0_s1/Q")
        result, code = run_doc(report_with(["".join(rows)]))
        self.assertEqual(code, 1)
        self.assertEqual(result["rejected_paths"][0]["destination"], "u_pcm_fifo/wr_gray_rsync1_0_s0/D")
        self.assertFalse(result["groups"]["pcm_wr"]["bits"][0]["covered_positive"])

    def test_recovery_reset_paths_are_not_pointer_d_coverage(self):
        recovery = row_for(GROUPS[0], 12, source_override="u_eth_tx_reset/reset_pipe_2_s0/Q",
                           dest_override="u_pcm_fifo/wr_gray_rsync1_12_s0/PRESET")
        result, code = run_doc(report_with([], recovery))
        self.assertEqual(code, 2)
        self.assertEqual(result["setup_rows_merged"], 0)
        self.assertEqual(result["groups"]["pcm_wr"]["missing_indices"], list(range(13)))

    def test_negative_slack_in_later_setup_table_is_failure(self):
        rows = complete_rows()
        final = row_for(GROUPS[-1], 7, slack="-0.001")
        result, code = run_doc(report_with(["".join(rows), final]))
        self.assertEqual(code, 1)
        self.assertEqual(len(result["negative_paths"]), 1)
        self.assertEqual(result["negative_paths"][0]["destination"], "u_arp_tx_fifo/rd_gray_wsync1_7_s0/D")

    def test_missing_slack_is_unresolved(self):
        row = row_for(GROUPS[0], 0, slack="-")
        result, code = run_doc(report_with([row]))
        self.assertEqual(code, 2)
        self.assertEqual(result["missing_slack_paths"][0]["destination"], "u_pcm_fifo/wr_gray_rsync1_0_s0/D")


if __name__ == "__main__":
    unittest.main()
