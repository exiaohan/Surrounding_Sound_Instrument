import unittest
from pathlib import Path
import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from audit_rgmii_sdf import audit_text

TOY = r'''(SDFVERSION "3.0") (DESIGN "toy") (TIMESCALE 1 ns)
(CELL (CELLTYPE "ODDR") (INSTANCE u_tx\/U_ODDR)
 (DELAY (ABSOLUTE (IOPATH CLK Q0 (1:2:3) (4:5:6)))))
(CELL (CELLTYPE "OBUF") (INSTANCE rgmii_txc_obuf) (DELAY (ABSOLUTE)))
(CELL (CELLTYPE "OBUF") (INSTANCE rgmii_txd_0_obuf)
 (DELAY (ABSOLUTE (IOPATH I O (0:0:0)))))
(INTERCONNECT u_pll\/PLL_inst/CLKOUT3 u_tx\/U_ODDR/CLK (0.1:0.2:0.3))
(INTERCONNECT u_tx\/U_ODDR/Q0 rgmii_txc_obuf/I (0:0:0))
(INTERCONNECT u_tx\/U_ODDR/Q0 rgmii_txd_0_obuf/I (0:0:0))
'''

class SdfAuditTests(unittest.TestCase):
    def setUp(self):
        self.result = audit_text(TOY, "toy.sdf", "toyhash", "toytime")
        self.by_name = {row["obuf_instance"]: row for row in self.result["outputs"]}

    def test_missing_arc_is_not_zero_and_remains_unresolved(self):
        txc = self.by_name["rgmii_txc_obuf"]
        rise = txc["transitions"][0]
        self.assertEqual(rise["oddr_q_to_obuf_i"], (0.0, 0.0, 0.0))
        self.assertIsNone(rise["obuf_i_to_o"])
        self.assertIsNone(rise["fpga_total_to_output"])
        self.assertEqual(txc["status"], "UNRESOLVED")

    def test_explicit_zero_and_rise_fall_arcs_are_preserved(self):
        txd = self.by_name["rgmii_txd_0_obuf"]
        self.assertEqual(txd["transitions"][0]["oddr_clk_to_q"], (1.0, 2.0, 3.0))
        self.assertEqual(txd["transitions"][1]["oddr_clk_to_q"], (4.0, 5.0, 6.0))
        self.assertEqual(txd["transitions"][0]["obuf_i_to_o"], (0.0, 0.0, 0.0))
        self.assertEqual(txd["transitions"][0]["fpga_total_to_output"], [1.1, 2.2, 3.3])
        self.assertEqual(txd["status"], "ARCS_PRESENT")

    def test_wrong_clock_master_fails_closed(self):
        rows = audit_text(TOY.replace("PLL_inst/CLKOUT3", "other/CLKOUT3"), "toy.sdf")["outputs"]
        txd = next(row for row in rows if row["obuf_instance"] == "rgmii_txd_0_obuf")
        self.assertFalse(txd["expected_pll_source"])
        self.assertEqual(txd["status"], "UNRESOLVED")
        self.assertTrue(any("not PLL_inst/CLKOUT3" in reason for reason in txd["reasons"]))
        self.assertIsNone(txd["transitions"][0]["fpga_total_to_output"])

    def test_ambiguous_oddr_clock_fails_closed(self):
        text = TOY + "(INTERCONNECT alternate_clock u_tx\\/U_ODDR/CLK (0:0:0))"
        rows = audit_text(text, "toy.sdf")["outputs"]
        txd = next(row for row in rows if row["obuf_instance"] == "rgmii_txd_0_obuf")
        self.assertEqual(txd["clock_incoming_count"], 2)
        self.assertEqual(txd["status"], "UNRESOLVED")

    def test_single_oddr_triplet_applies_to_rise_and_fall(self):
        toy = TOY.replace("Q0 (1:2:3) (4:5:6)", "Q0 (1:2:3)")
        rows = audit_text(toy, "toy.sdf")["outputs"]
        txd = next(row for row in rows if row["obuf_instance"] == "rgmii_txd_0_obuf")
        self.assertEqual(txd["transitions"][0]["oddr_clk_to_q"], (1.0, 2.0, 3.0))
        self.assertEqual(txd["transitions"][1]["oddr_clk_to_q"], (1.0, 2.0, 3.0))
        self.assertTrue(txd["single_iopath_triplet_applies_to_both_edges"]["oddr"])
    def test_header_order_and_scope_are_explicit(self):
        self.assertEqual(self.result["delay_triplet_order"], "min:typ:max")
        self.assertEqual(self.result["physical_signoff"], "NOT_EVALUATED")

if __name__ == "__main__":
    unittest.main()

