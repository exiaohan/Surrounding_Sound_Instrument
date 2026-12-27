from __future__ import annotations

import sys
import hashlib
import json
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from check_forwarded_clock_model import CheckError, run_check


PORTS = {
    "rgmii_txc": ("F20", "U_ODDR_clk"),
    "rgmii_tx_ctl": ("F21", "U_ODDR_ctl"),
    "rgmii_txd[0]": ("D21", "U_ODDR_d0"),
    "rgmii_txd[1]": ("E21", "U_ODDR_d1"),
    "rgmii_txd[2]": ("D22", "U_ODDR_d2"),
    "rgmii_txd[3]": ("E22", "U_ODDR_d3"),
}


def sdf(*, txc_route="0.602:1.242:1.881", txc_q_rise="1.16:1.16:1.16",
        txc_q_fall="1.146:1.146:1.146", txc_obuf_triplet="1.112:1.395:1.677",
        data_obuf_triplet="1.1:1.4:1.7", txc_obuf=True,
        txc_device="GW5AT-LV60PG484AC1/I0"):
    chunks = [f'''//Part Number: {txc_device}
//Device: GW5AT-60
(DELAYFILE (SDFVERSION "3.0") (DESIGN "ethernet_hdmi_top")
(VOLTAGE 0.97:0.95:0.93) (PROCESS "best=0.65: nom=1.0: worst=1.8")
(TEMPERATURE 85:25:0) (TIMESCALE 1 ns)''']
    for port, (_, oddr) in PORTS.items():
        obuf = port.replace("[", "_").replace("]", "") + "_obuf"
        if port == "rgmii_txc":
            qexpr = f"({txc_q_rise}) ({txc_q_fall})"
            obuf_arc = f"({txc_obuf_triplet})" if txc_obuf else ""
        else:
            qexpr, obuf_arc = "(1.16:1.16:1.16) (1.146:1.146:1.146)", f"({data_obuf_triplet})"
        chunks.append(f'''(CELL (CELLTYPE "ODDR") (INSTANCE {oddr})
 (DELAY (ABSOLUTE (IOPATH CLK Q0 {qexpr}))))
(CELL (CELLTYPE "OBUF") (INSTANCE {obuf})
 (DELAY (ABSOLUTE {f"(IOPATH I O {obuf_arc})" if obuf_arc else ""})))
(INTERCONNECT u_pll_video/PLL_inst/CLKOUT3 {oddr}/CLK ({txc_route if port == "rgmii_txc" else "0.61:1.25:1.90"}))
(INTERCONNECT {oddr}/Q0 {obuf}/I (0:0:0))''')
    chunks.append(")")
    return "\n".join(chunks)


def cst(*, txc_pin="F20"):
    rows = []
    for port, (pin, _) in PORTS.items():
        rows.extend([f'IO_LOC "{port}" {txc_pin if port == "rgmii_txc" else pin};',
                     f'IO_PORT "{port}" IO_TYPE=LVCMOS33 PULL_MODE=NONE BANK_VCCIO=3.3;'])
    return "\n".join(rows)


VO = r'''OBUF rgmii_txc_obuf (.I(rgmii_txc_d), .O(rgmii_txc));
ODDR u/U_ODDR_clk (.D0(clk_d0), .D1(clk_d1), .CLK(mac_tx_clk), .TX(VCC), .Q0(rgmii_txc_d), .Q1(q1));
defparam u/U_ODDR_clk .INIT=1'b0;
defparam u/U_ODDR_clk .TXCLK_POL=1'b0;
'''


def sdc(slow_rise="4.704", slow_fall="4.704", fast_rise="2.874", fast_fall="2.874"):
    return f'''create_clock -name ethernet_gtx -period 8.000 -waveform {{0 4.000}} [get_pins {{u_pll_video/PLL_inst/CLKOUT3}}]
create_generated_clock -name rgmii_tx_slow -source [get_pins {{u_pll_video/PLL_inst/CLKOUT3}}] -master_clock ethernet_gtx -edges {{1 2 3}} -edge_shift {{2 2 2}} [get_ports {{rgmii_txc}}]
create_generated_clock -name rgmii_tx_fast -add -source [get_pins {{u_pll_video/PLL_inst/CLKOUT3}}] -master_clock ethernet_gtx -edges {{1 2 3}} -edge_shift {{2 2 2}} [get_ports {{rgmii_txc}}]
set_clock_latency -source -rise {slow_rise} [get_ports {{rgmii_txc}}] -clock [get_clocks {{rgmii_tx_slow}}]
set_clock_latency -source -fall {slow_fall} [get_ports {{rgmii_txc}}] -clock [get_clocks {{rgmii_tx_slow}}]
set_clock_latency -source -rise {fast_rise} [get_ports {{rgmii_txc}}] -clock [get_clocks {{rgmii_tx_fast}}]
set_clock_latency -source -fall {fast_fall} [get_ports {{rgmii_txc}}] -clock [get_clocks {{rgmii_tx_fast}}]
set_output_delay -clock rgmii_tx_slow -add_delay -max 1 [get_ports {{rgmii_txd[*] rgmii_tx_ctl}}]
set_output_delay -clock rgmii_tx_slow -add_delay -min -1 [get_ports {{rgmii_txd[*] rgmii_tx_ctl}}]
set_output_delay -clock rgmii_tx_slow -clock_fall -add_delay -max 1 [get_ports {{rgmii_txd[*] rgmii_tx_ctl}}]
set_output_delay -clock rgmii_tx_slow -clock_fall -add_delay -min -1 [get_ports {{rgmii_txd[*] rgmii_tx_ctl}}]
set_output_delay -clock rgmii_tx_fast -add_delay -max 1 [get_ports {{rgmii_txd[*] rgmii_tx_ctl}}]
set_output_delay -clock rgmii_tx_fast -add_delay -min -1 [get_ports {{rgmii_txd[*] rgmii_tx_ctl}}]
set_output_delay -clock rgmii_tx_fast -clock_fall -add_delay -max 1 [get_ports {{rgmii_txd[*] rgmii_tx_ctl}}]
set_output_delay -clock rgmii_tx_fast -clock_fall -add_delay -min -1 [get_ports {{rgmii_txd[*] rgmii_tx_ctl}}]
'''


class ForwardedClockCheckerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.paths = {}
        for name, content in {
            "target.sdf": sdf(), "reference.sdf": sdf(),
            "target.vo": VO, "reference.vo": VO,
            "target.cst": cst(), "reference.cst": cst(), "target.sdc": sdc(), "reference.sdc": sdc(),
        }.items():
            path = self.root / name
            path.write_text(content, encoding="utf-8")
            self.paths[name] = path
        evidence_path = self.root / "reference-evidence.json"
        self.paths["reference-evidence"] = evidence_path
        evidence_path.write_text("{}", encoding="utf-8")
        self.refresh_reference_evidence()

    def refresh_reference_evidence(self):
        digest = lambda key: hashlib.sha256(self.paths[key].read_bytes()).hexdigest()
        data = {"archived_inputs": {"cst_sha256": digest("reference.cst")},
                "probe_file_hashes_and_mtime_utc": {"output_sdf": digest("reference.sdf"),
                    "output_vo": digest("reference.vo"), "modified_sdc": digest("reference.sdc")}}
        self.paths["reference-evidence"].write_text(json.dumps(data), encoding="utf-8")

    def tearDown(self):
        self.tmp.cleanup()

    def check(self, **overrides):
        paths = dict(self.paths)
        for name, content in overrides.items():
            paths[name].write_text(content, encoding="utf-8")
        if "reference-evidence" not in overrides:
            self.refresh_reference_evidence()
        return run_check(target_sdf=paths["target.sdf"], target_vo=paths["target.vo"],
            target_cst=paths["target.cst"], target_sdc=paths["target.sdc"],
            reference_sdf=paths["reference.sdf"], reference_vo=paths["reference.vo"],
            reference_cst=paths["reference.cst"], reference_sdc=paths["reference.sdc"],
            reference_evidence=paths["reference-evidence"])

    def test_complete_matching_artifacts_are_conditional_only(self):
        report = self.check()
        self.assertEqual(report["status"], "PASS_CONDITIONAL")
        self.assertFalse(report["physical_signoff"])
        self.assertEqual(report["checks"]["target_txc_reconstructed"]["total_fpga_txc_rise_min_typ_max"], [2.874, 3.797, 4.718])
        self.assertEqual(report["checks"]["recommended_latency_bounds"]["status"], "COVERED")
        self.assertEqual(report["checks"]["nominal_phy_budget"]["assumptions"]["applied_slow_source_latency_ns"],
                         {"rise": 4.704, "fall": 4.704})
        self.assertEqual(set(report["checks"]["nominal_phy_budget"]["ports"]), {
            "rgmii_txd[0]", "rgmii_txd[1]", "rgmii_txd[2]", "rgmii_txd[3]", "rgmii_tx_ctl"})

    def test_original_4_704_2_874_model_covers_matching_derived_bounds(self):
        report = self.check()
        bounds = report["checks"]["recommended_latency_bounds"]
        self.assertEqual(bounds["slow_setup_both_edges_ns"], 4.704)
        self.assertEqual(bounds["fast_hold_both_edges_ns"], 2.874)
        self.assertEqual(bounds["status"], "COVERED")
        self.assertEqual(report["status"], "PASS_CONDITIONAL")

    def test_actual_sdc_source_latencies_drive_budget(self):
        report = self.check(**{"target.sdc": sdc(slow_rise="4.650", slow_fall="4.650",
                                                  fast_rise="2.950", fast_fall="2.950")})
        self.assertEqual(report["status"], "PASS_CONDITIONAL")
        assumptions = report["checks"]["nominal_phy_budget"]["assumptions"]
        self.assertEqual(assumptions["effective_slow_latency_for_setup_ns"], 4.650)
        self.assertEqual(assumptions["effective_fast_latency_for_hold_ns"], 2.950)
        sample = report["checks"]["nominal_phy_budget"]["ports"]["rgmii_txd[0]"]
        self.assertAlmostEqual(sample["conditional_setup_margin_ns"],
            4.650 + 2.0 - 1.0 - 0.035 - sample["worst_data_max_ns"])
        self.assertAlmostEqual(sample["conditional_hold_margin_ns"],
            4.0 + sample["worst_data_min_ns"] - 2.950 - 2.0 - 1.0 - 0.035)

    def test_missing_txc_obuf_arc_uses_calibrated_cell_arc(self):
        report = self.check(**{"target.sdf": sdf(txc_obuf=False)})
        txc = report["checks"]["target_txc_reconstructed"]
        self.assertEqual(report["status"], "PASS_CONDITIONAL")
        self.assertFalse(txc["raw_target_sdf_txc_arcs_complete"])
        self.assertIn("obuf_i_o_min_typ_max", txc["borrowed_cell_arcs"])
        self.assertEqual(txc["total_fpga_txc_rise_min_typ_max"], [2.874, 3.797, 4.718])

    def test_actual_target_clock_route_is_used_in_reconstruction(self):
        report = self.check(**{"target.sdf": sdf(txc_route="0.7:1.2:1.8")})
        self.assertEqual(report["checks"]["txc_route_calibration"]["status"], "MATCH")
        self.assertEqual(report["checks"]["target_txc_reconstructed"]["clock_route_min_typ_max"], [0.7, 1.2, 1.8])
        self.assertEqual([round(x, 3) for x in report["checks"]["target_txc_reconstructed"]["total_fpga_txc_rise_min_typ_max"]], [2.972, 3.755, 4.637])
        self.assertEqual(report["checks"]["recommended_latency_bounds"]["status"], "UNDER_COVERED")

    def test_zero_target_cell_arc_is_omission_but_nonzero_conflict_fails(self):
        report = self.check(**{"target.sdf": sdf(txc_q_rise="0:0:0")})
        self.assertEqual(report["status"], "PASS_CONDITIONAL")
        self.assertIn("oddr_clk_q0_rise_min_typ_max", report["checks"]["target_txc_reconstructed"]["borrowed_cell_arcs"])
        report = self.check(**{"target.sdf": sdf(txc_q_rise="0.2:0.2:0.2")})
        self.assertEqual(report["status"], "UNRESOLVED")
        self.assertIn("oddr_clk_q0_rise_min_typ_max", report["checks"]["target_txc_reconstructed"]["nonzero_target_cell_arc_contradictions"])

    def test_one_ps_cell_arc_rounding_tolerance(self):
        report = self.check(**{"target.sdf": sdf(txc_q_rise="1.161:1.16:1.16")})
        self.assertEqual(report["checks"]["txc_route_calibration"]["status"], "MATCH")
        self.assertEqual(report["checks"]["target_txc_reconstructed"]["status"], "RECONSTRUCTED_FROM_TARGET_NETS_AND_CALIBRATED_CELL_ARCS")

    def test_device_or_io_mismatch_is_unresolved(self):
        report = self.check(**{"target.sdf": sdf(txc_device="OTHER-DEVICE")})
        self.assertEqual(report["status"], "UNRESOLVED")
        report = self.check(**{"target.cst": cst(txc_pin="F19")})
        self.assertEqual(report["checks"]["cst_io"]["status"], "MISMATCH")

    def test_cst_pull_bank_and_vo_primitive_configuration_are_checked(self):
        report = self.check(**{"target.cst": cst().replace("PULL_MODE=NONE", "PULL_MODE=UP", 1)})
        self.assertEqual(report["checks"]["cst_io"]["status"], "MISMATCH")
        report = self.check(**{"target.cst": cst().replace(" PULL_MODE=NONE", "", 1)})
        self.assertEqual(report["checks"]["cst_io"]["status"], "MISMATCH")
        report = self.check(**{"target.vo": VO.replace(".TX(VCC)", ".TX(GND)")})
        self.assertEqual(report["checks"]["vo_structure"]["status"], "MISMATCH")

    def test_cst_same_omitted_attribute_is_consistent_and_conflicts_fail(self):
        without_pull = cst().replace(" PULL_MODE=NONE", "")
        report = self.check(**{"target.cst": without_pull, "reference.cst": without_pull})
        self.assertEqual(report["checks"]["cst_io"]["status"], "MATCH")
        conflict = cst() + '\nIO_PORT "rgmii_txc" PULL_MODE=UP;\n'
        with self.assertRaisesRegex(CheckError, "conflicting IO_PORT"):
            self.check(**{"target.cst": conflict})

    def test_stale_reference_evidence_hash_is_rejected(self):
        with self.assertRaisesRegex(CheckError, "do not match probe evidence hashes"):
            self.check(**{"reference-evidence": "{}"})

    def test_missing_reference_cell_arc_is_rejected(self):
        with self.assertRaisesRegex(CheckError, "reference TXC calibration SDF lacks"):
            self.check(**{"reference.sdf": sdf(txc_obuf=False)})

    def test_missing_or_multiple_target_clock_routes_fail_closed(self):
        original = sdf()
        route = "(INTERCONNECT u_pll_video/PLL_inst/CLKOUT3 U_ODDR_clk/CLK (0.602:1.242:1.881))"
        missing = original.replace(route, "", 1)
        with self.assertRaises(CheckError):
            self.check(**{"target.sdf": missing})
        multiple = original.replace(route, route + "\n" + route, 1)
        with self.assertRaises(CheckError):
            self.check(**{"target.sdf": multiple})

    def test_slow_latency_later_than_derived_bound_fails(self):
        report = self.check(**{"target.sdf": sdf(txc_route="0.602:1.242:1.867"),
                               "target.sdc": sdc(slow_rise="4.705")})
        self.assertEqual(report["checks"]["sdc_envelope"]["status"], "MISMATCH")
        self.assertEqual(report["checks"]["recommended_latency_bounds"]["status"], "UNDER_COVERED")
        self.assertEqual(report["status"], "UNRESOLVED")
        self.assertFalse(report["checks"]["nominal_phy_budget"]["ports"]["rgmii_txd[0]"]["budget_is_calibrated"])

    def test_fast_latency_earlier_than_derived_bound_fails(self):
        report = self.check(**{"target.sdf": sdf(txc_route="0.606:1.242:1.881"),
                               "target.sdc": sdc(fast_rise="2.877", fast_fall="2.877")})
        bounds = report["checks"]["recommended_latency_bounds"]
        self.assertEqual(bounds["fast_hold_both_edges_ns"], 2.878)
        self.assertFalse(bounds["fast_covered"])
        self.assertEqual(report["checks"]["sdc_envelope"]["status"], "MISMATCH")
        self.assertEqual(report["status"], "UNRESOLVED")

    def test_target_derived_undercoverage_is_not_hidden_by_calibration_match(self):
        report = self.check(**{"target.sdf": sdf(txc_route="0.606:1.242:1.881")})
        self.assertEqual(report["checks"]["txc_route_calibration"]["status"], "MATCH")
        self.assertEqual(report["checks"]["recommended_latency_bounds"]["status"], "UNDER_COVERED")
        self.assertEqual(report["status"], "UNRESOLVED")

    def test_gtx_frequency_or_phase_change_is_unresolved(self):
        changed = sdc().replace("-period 8.000 -waveform {0 4.000}", "-period 8.000 -waveform {1 5.000}")
        report = self.check(**{"target.sdc": changed})
        self.assertEqual(report["checks"]["gtx_clock_definition"]["status"], "MISMATCH")
        self.assertEqual(report["status"], "UNRESOLVED")

    def test_negative_data_budget_cannot_pass(self):
        report = self.check(**{"target.sdf": sdf(data_obuf_triplet="10:10:10")})
        self.assertEqual(report["status"], "FAIL_CONDITIONAL")
        self.assertEqual(report["checks"]["nominal_phy_budget"]["status"], "FAIL_CONDITIONAL")
        self.assertLess(report["checks"]["nominal_phy_budget"]["ports"]["rgmii_txd[0]"]["conditional_setup_margin_ns"], 0)


if __name__ == "__main__":
    unittest.main()
