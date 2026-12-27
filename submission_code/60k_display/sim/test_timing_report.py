"""Timing parser regression: late external violations must never be hidden."""
import contextlib
import importlib.util
import io
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/check_timing.py"
SPEC = importlib.util.spec_from_file_location("check_timing", SCRIPT)
TIMING = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(TIMING)


def table(name, slack):
    return (f'<a name="{name}"></a><table><tr><td>No</td><td>Slack</td>'
            f'<td>From</td><td>To</td></tr><tr><td>1</td><td>{slack}</td>'
            '<td>launch/Q</td><td>capture/D</td></tr></table>')


def path_table(name, paths):
    rows = ''.join(f'<tr><td>{i}</td><td>{slack}</td><td>launch/Q</td><td>{endpoint}</td></tr>'
                   for i, (slack, endpoint) in enumerate(paths, 1))
    return (f'<a name="{name}"></a><table><tr><td>No</td><td>Slack</td>'
            f'<td>From</td><td>To</td></tr>{rows}</table>')


def sta_header(setup=0, hold=0):
    return ('<a name="STA_Tool_Run_Summary"></a><table>'
            '<tr><td>Item</td><td>Value</td></tr>'
            '<tr><td>Setup Delay Model</td><td>ideal</td></tr>'
            f'<tr><td>Numbers of Setup Violated Endpoints</td><td>{setup}</td></tr>'
            f'<tr><td>Numbers of Hold Violated Endpoints</td><td>{hold}</td></tr>'
            '</table>')


class TimingReportTest(unittest.TestCase):
    def check_report(self, document, paths=0, setup_count=0, hold_count=0, header=True):
        if header:
            document = sta_header(setup_count, hold_count) + document
        with patch.object(sys, "argv", [str(SCRIPT), "report.html", "--paths", str(paths)]), \
             patch.object(Path, "exists", return_value=True), \
             patch.object(Path, "read_text", return_value=document), \
             contextlib.redirect_stdout(io.StringIO()), \
             contextlib.redirect_stderr(io.StringIO()):
            return TIMING.main()

    def test_late_setup_violation_with_no_printed_paths(self):
        doc = table("Setup_Slack_Table1", "0.008")
        doc += table("Setup_Slack_Table2", "-3.770")
        doc += table("Hold_Slack_Table1", "0.185")
        self.assertEqual(self.check_report(doc), 1)

    def test_hold_violation(self):
        doc = table("Setup_Slack_Table1", "0.008")
        doc += table("Hold_Slack_Table2", "-0.100")
        self.assertEqual(self.check_report(doc), 1)

    def test_missing_hold_is_parse_error(self):
        self.assertEqual(self.check_report(table("Setup_Slack_Table1", "0.008")), 2)

    def test_missing_setup_is_parse_error(self):
        self.assertEqual(self.check_report(table("Hold_Slack_Table1", "0.185")), 2)

    def test_missing_sta_header_counts_is_parse_error(self):
        doc = table("Setup_Slack_Table1", "0.1") + table("Hold_Slack_Table1", "0.1")
        self.assertEqual(self.check_report(doc, header=False), 2)

    def test_nonzero_header_hold_count_fails_when_tns_and_visible_paths_are_clean(self):
        doc = table("Setup_Slack_Table1", "0.1") + table("Hold_Slack_Table1", "0.1")
        doc += ('<a name="Total_Negative_Slack_Report"></a><table>'
                '<tr><td>Clock</td><td>Type</td><td>TNS</td></tr>'
                '<tr><td>RX</td><td>Hold</td><td>0.000</td></tr></table>')
        output = io.StringIO()
        with patch.object(sys, "argv", [str(SCRIPT), "report.html", "--paths", "0"]), \
             patch.object(Path, "exists", return_value=True), \
             patch.object(Path, "read_text", return_value=sta_header(0, 309) + doc), \
             contextlib.redirect_stdout(output), contextlib.redirect_stderr(io.StringIO()):
            result = TIMING.main()
        self.assertEqual(result, 1)
        self.assertIn("hold: 309", output.getvalue())
        self.assertIn("UNMAPPED", output.getvalue())

    def test_nonzero_header_setup_count_fails_even_when_visible_path_is_positive(self):
        doc = table("Setup_Slack_Table1", "0.1") + table("Hold_Slack_Table1", "0.1")
        self.assertEqual(self.check_report(doc, setup_count=5), 1)

    def test_recovery_violation_fails_despite_positive_data_paths(self):
        doc = table("Setup_Slack_Table1", "0.100") + table("Hold_Slack_Table1", "0.100")
        doc += table("Recovery_Slack_Table1", "-0.010")
        self.assertEqual(self.check_report(doc), 1)

    def test_removal_violation_fails_despite_positive_data_paths(self):
        doc = table("Setup_Slack_Table1", "0.100") + table("Hold_Slack_Table1", "0.100")
        doc += table("Removal_Slack_Table1", "-0.010")
        self.assertEqual(self.check_report(doc), 1)

    def test_empirical_endpoint_families_union_and_deduplicate_overlapping_endpoints(self):
        doc = path_table("Setup_Slack_Table1", [(-0.1, "sink/a"), (-0.2, "sink/b")])
        doc += path_table("Recovery_Slack_Table1", [(-0.3, "sink/b"), (-0.4, "sink/c")])
        doc += path_table("Hold_Slack_Table1", [(-0.1, "sink/h1")])
        doc += path_table("Removal_Slack_Table1", [(-0.2, "sink/h1"), (-0.3, "sink/h2")])
        tables = TIMING._tables_by_anchor(doc)

        setup_family = TIMING.negative_endpoint_family(tables, ("Setup", "Recovery"))
        self.assertEqual(setup_family["negative_endpoints_by_class"], {"setup": 2, "recovery": 2})
        self.assertEqual(setup_family["unique_negative_endpoints_union"], 3)
        self.assertEqual(setup_family["duplicate_class_endpoint_observations"], 1)

        hold_family = TIMING.negative_endpoint_family(tables, ("Hold", "Removal"))
        self.assertEqual(hold_family["negative_endpoints_by_class"], {"hold": 1, "removal": 2})
        self.assertEqual(hold_family["unique_negative_endpoints_union"], 2)
        self.assertEqual(hold_family["duplicate_class_endpoint_observations"], 1)

    def test_family_mapping_is_explanatory_and_does_not_waive_negative_checks(self):
        doc = path_table("Setup_Slack_Table1", [(-0.1, "sink/shared")])
        doc += path_table("Hold_Slack_Table1", [(0.1, "sink/hold")])
        doc += path_table("Recovery_Slack_Table1", [(-0.2, "sink/shared")])
        doc += path_table("Removal_Slack_Table1", [(-0.3, "sink/reset")])
        output = io.StringIO()
        with patch.object(sys, "argv", [str(SCRIPT), "report.html", "--paths", "0"]), \
             patch.object(Path, "exists", return_value=True), \
             patch.object(Path, "read_text", return_value=sta_header(1, 0) + doc), \
             contextlib.redirect_stdout(output), contextlib.redirect_stderr(io.StringIO()):
            result = TIMING.main()
        self.assertEqual(result, 1)
        self.assertIn("not vendor-defined semantics", output.getvalue())
        self.assertIn("setup + recovery: 1 unique negative endpoints", output.getvalue())
        self.assertIn("hold + removal: 1 unique negative endpoints", output.getvalue())
        self.assertIn("TIMING VIOLATED", output.getvalue())

    def test_positive_setup_and_hold(self):
        doc = table("Setup_Slack_Table1", "0.008")
        doc += table("Hold_Slack_Table1", "0.185")
        self.assertEqual(self.check_report(doc), 0)


if __name__ == "__main__":
    unittest.main()
