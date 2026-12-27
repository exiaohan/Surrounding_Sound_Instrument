from __future__ import annotations

import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve()
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

from analyze_rgmii_corners import AuditError, analyze_audit, finite_triplet  # noqa: E402
from audit_rgmii_sdf import audit_text  # noqa: E402


EXPECTED = {
    "rgmii_txc_obuf": "rgmii_txc",
    "rgmii_tx_ctl_obuf": "rgmii_tx_ctl",
    "rgmii_txd_0_obuf": "rgmii_txd[0]",
    "rgmii_txd_1_obuf": "rgmii_txd[1]",
    "rgmii_txd_2_obuf": "rgmii_txd[2]",
    "rgmii_txd_3_obuf": "rgmii_txd[3]",
}


def triplet(values: list[float]) -> str:
    return "(" + ":".join(f"{v:g}" for v in values) + ")"


def fixture_sdf(*, timescale: str = "1 ns", wrong_pll: bool = False,
                missing: str | None = None, ambiguous: bool = False,
                extreme_data: bool = False, zero_txc: bool = False) -> str:
    text = [
        '(DELAYFILE (SDFVERSION "3.0") (DESIGN "ethernet_hdmi_top") '
        '(VOLTAGE 0.97:0.95:0.93) (PROCESS "best=0.65: nom=1.0: worst=1.8") '
        '(TEMPERATURE 85:25:0) (TIMESCALE ' + timescale + ')'
    ]
    for index, (obuf, _signal) in enumerate(EXPECTED.items()):
        if obuf == missing:
            continue
        oddr = f"inst_{index}_oddr"
        pll = "other_clk" if wrong_pll and index == 0 else "u_pll_video/PLL_inst/CLKOUT3"
        if obuf == "rgmii_txc_obuf":
            rise, fall = ([0, 0, 0], [0, 0, 0]) if zero_txc else ([1, 5, 9], [2, 6, 10])
        elif obuf == "rgmii_txd_0_obuf":
            if extreme_data:
                rise, fall = [10, 10, 10], [0, 0, 0]
            else:
                rise, fall = [.5, 3, 8], [.25, 4, 7]
        else:
            rise, fall = [1.1 + index, 2.1 + index, 3.1 + index], [1.2 + index, 2.2 + index, 3.2 + index]
        text.append(
            f'(CELL (CELLTYPE "ODDR") (INSTANCE {oddr}) '
            f'(DELAY (ABSOLUTE (IOPATH CLK Q0 {triplet(rise)} {triplet(fall)}))))'
        )
        text.append(
            f'(CELL (CELLTYPE "OBUF") (INSTANCE {obuf}) '
            '(DELAY (ABSOLUTE (IOPATH I O (0:0:0)))))'
        )
        text.append(f'(INTERCONNECT {pll} {oddr}/CLK (0:0:0))')
        text.append(f'(INTERCONNECT {oddr}/Q0 {obuf}/I (0:0:0))')
        if ambiguous and index == 0:
            text.append(f'(INTERCONNECT {oddr}/Q0 {obuf}/I (0:0:0))')
    text.append(')')
    return "\n".join(text)


class RgmiiCornerAuditTests(unittest.TestCase):
    def setUp(self) -> None:
        self.audit = audit_text(fixture_sdf(), source="toy.sdf", sha256="toyhash", mtime="toytime")

    def test_clock_edges_use_same_corner_worst_data_polarity(self) -> None:
        report = analyze_audit(self.audit)
        self.assertEqual(report["status"], "CONDITIONAL_NOMINAL")
        self.assertIs(report["overall_physical_signoff"], False)
        rise = report["results"]["rgmii_txd[0]"]["rise"]
        fall = report["results"]["rgmii_txd[0]"]["fall"]
        # Output transition polarity is independent of whether the clock beat is rising or falling.
        self.assertEqual(rise["setup_vs_txc_clock_edge_ns_min_typ_max"], [1.5, 2.0, 2.0])
        self.assertEqual(rise["hold_vs_next_opposite_txc_clock_launch_ns_min_typ_max"], [0.25, -1.0, -1.0])
        self.assertEqual(fall["setup_vs_txc_clock_edge_ns_min_typ_max"], [2.5, 3.0, 3.0])
        self.assertEqual(fall["hold_vs_next_opposite_txc_clock_launch_ns_min_typ_max"], [-0.75, -2.0, -2.0])
        self.assertEqual(rise["setup_worst_data_transition_by_corner"][1]["output_transition_polarity"], "fall")
        self.assertEqual(fall["setup_worst_data_transition_by_corner"][1]["output_transition_polarity"], "fall")
        self.assertEqual(rise["corner_order"], ["min", "typ", "max"])

    def test_extreme_data_polarities_bound_both_clock_edges(self) -> None:
        audit = audit_text(fixture_sdf(extreme_data=True, zero_txc=True), source="extreme.sdf")
        report = analyze_audit(audit)
        rise = report["results"]["rgmii_txd[0]"]["rise"]
        fall = report["results"]["rgmii_txd[0]"]["fall"]
        # DATA rise=10, fall=0: both TXC edges use rise for setup and fall for hold.
        self.assertEqual([v["delay_ns"] for v in rise["setup_worst_data_transition_by_corner"]], [10.0] * 3)
        self.assertEqual([v["delay_ns"] for v in fall["setup_worst_data_transition_by_corner"]], [10.0] * 3)
        self.assertEqual([v["delay_ns"] for v in rise["hold_worst_data_transition_by_corner"]], [0.0] * 3)
        self.assertEqual([v["delay_ns"] for v in fall["hold_worst_data_transition_by_corner"]], [0.0] * 3)
        self.assertEqual(rise["setup_vs_txc_clock_edge_ns_min_typ_max"], [-9.0] * 3)
        self.assertEqual(fall["setup_vs_txc_clock_edge_ns_min_typ_max"], [-9.0] * 3)
        self.assertEqual(rise["hold_vs_next_opposite_txc_clock_launch_ns_min_typ_max"], [1.0] * 3)
        self.assertEqual(fall["hold_vs_next_opposite_txc_clock_launch_ns_min_typ_max"], [1.0] * 3)

    def test_board_and_phy_values_are_explicit_assumptions(self) -> None:
        report = analyze_audit(self.audit)
        assumptions = report["assumptions"]
        self.assertTrue(assumptions["board_skew_is_assumed_zero_not_measured"])
        self.assertTrue(assumptions["phy_txdly_is_exact_nominal_assumption_not_a_min_max_spec"])
        self.assertTrue(assumptions["phy_setup_hold_are_nominal_assumptions_for_this_relative_diagnostic"])

    def test_mismatched_probe_provenance_is_rejected(self) -> None:
        evidence = {"probe_file_hashes_and_mtime_utc": {"output_sdf": "another-build"}}
        with self.assertRaises(AuditError):
            analyze_audit(self.audit, evidence)
        evidence["probe_file_hashes_and_mtime_utc"]["output_sdf"] = "toyhash"
        result = analyze_audit(self.audit, evidence)
        self.assertTrue(result["probe_evidence_sdf_hash_verified"])
        self.assertIn("toy.sdf", result["subject"])

    def assert_rejected(self, text: str) -> None:
        with self.assertRaises(AuditError):
            analyze_audit(audit_text(text, source="bad.sdf"))

    def test_fail_closed_wrong_timescale(self) -> None:
        self.assert_rejected(fixture_sdf(timescale="1 ps"))

    def test_fail_closed_incomplete_output_set(self) -> None:
        self.assert_rejected(fixture_sdf(missing="rgmii_txd_3_obuf"))

    def test_fail_closed_wrong_pll(self) -> None:
        self.assert_rejected(fixture_sdf(wrong_pll=True))

    def test_fail_closed_ambiguous_incoming_arc(self) -> None:
        self.assert_rejected(fixture_sdf(ambiguous=True))

    def test_fail_closed_nonfinite_delay(self) -> None:
        with self.assertRaises(AuditError):
            finite_triplet([0.0, float("nan"), 1.0], "toy")

    def test_fail_closed_unknown_triplet_order(self) -> None:
        audit = dict(self.audit)
        audit["delay_triplet_order"] = "typ:min:max"
        with self.assertRaises(AuditError):
            analyze_audit(audit)

    def test_fail_closed_missing_clock_arc(self) -> None:
        text = fixture_sdf().replace(
            '(INTERCONNECT u_pll_video/PLL_inst/CLKOUT3 inst_0_oddr/CLK (0:0:0))',
            '',
            1,
        )
        self.assert_rejected(text)


if __name__ == "__main__":
    unittest.main()
