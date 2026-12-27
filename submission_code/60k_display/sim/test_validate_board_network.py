import sys
import unittest
from unittest.mock import patch
from types import SimpleNamespace
import socket
import psutil
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from validate_board_network import (counter_delta, parse_count, summarize,
                                    parse_host_pcm_frame, summarize_host_capture,
                                    adapter_link_up)
from npcap_udp import udp_frame, mac_bytes
from monitor_udp import PC_MAC, BOARD_MAC, PC_IP, BOARD_IP
from send_pcm_udp import make_packet


def sample(t, rx, gaps=0, underruns=0, fifo=700, flags=7):
    return {"_mono": t, "rx_packet_count": rx, "seq_gap_count": gaps,
            "playout_underrun_count": underruns, "fifo_level": fifo, "flags": flags,
            "capture_time": t}


def v2_sample(t, rx, flags=0x27, drops=0):
    record = sample(t, rx, flags=flags)
    record.update(version=2, ddr_ready=bool(flags & 0x20),
                  ddr_error=bool(flags & 0x40), rx_queue_overflow=bool(flags & 0x80),
                  rx_queue_drop_count=drops)
    return record


def host_packets(count, start=0.05, end=0.15, frames=128):
    return [{'sequence': i, 'frames': frames,
             'capture_time': start + (end - start) * i / max(count - 1, 1)}
            for i in range(count)]


def assess(records, start=0.05, end=0.15, packets=10, arp=True, exit_code=0,
           host=None, exit_mono=None):
    host = host if host is not None else host_packets(packets, start, end)
    frames = sum(r['frames'] for r in host)
    return summarize(records, start, exit_mono if exit_mono is not None else end + 0.5,
                     packets, exit_code, arp, 0, host_capture=host,
                     expected_frames=frames)


class NetworkHarnessTests(unittest.TestCase):
    def test_100m_gate_checks_actual_negotiated_adapter_speed(self):
        addresses = {'board': [SimpleNamespace(family=psutil.AF_LINK, address=PC_MAC),
                               SimpleNamespace(family=socket.AF_INET, address=PC_IP)]}
        with patch.object(psutil, 'net_if_addrs', return_value=addresses), \
             patch.object(psutil, 'net_if_stats', return_value={
                 'board': SimpleNamespace(isup=True, speed=100)}):
            result = adapter_link_up(PC_MAC, PC_IP, 100)
            self.assertEqual(result['speed_mbps'], 100)
        with patch.object(psutil, 'net_if_addrs', return_value=addresses), \
             patch.object(psutil, 'net_if_stats', return_value={
                 'board': SimpleNamespace(isup=True, speed=1000)}):
            with self.assertRaisesRegex(RuntimeError, 'negotiated 1000 Mbps, expected 100 Mbps'):
                adapter_link_up(PC_MAC, PC_IP, 100)

    def test_host_capture_filters_and_validates_only_board_pcm(self):
        frame = udp_frame(make_packet(b'\0' * 512, 7, [69]), mac_bytes(PC_MAC),
                          mac_bytes(BOARD_MAC), PC_IP, BOARD_IP, 5004)
        self.assertEqual(parse_host_pcm_frame(frame), {'sequence': 7, 'frames': 128})
        self.assertIsNone(parse_host_pcm_frame(frame[:-1]))
        bad = bytearray(frame); bad[24] ^= 1
        self.assertIsNone(parse_host_pcm_frame(bytes(bad)))
        bad = bytearray(frame); bad[-1] ^= 1
        self.assertIsNone(parse_host_pcm_frame(bytes(bad)))
        self.assertIsNone(parse_host_pcm_frame(b'\xff' * 6 + frame[6:]))
        other = udp_frame(b'MON1' + b'\0' * 28, mac_bytes(PC_MAC),
                          mac_bytes(BOARD_MAC), PC_IP, BOARD_IP, 5005)
        self.assertIsNone(parse_host_pcm_frame(other))

    def test_capture_timing_reports_bursts_and_sequence_wrap(self):
        records = [{'capture_time': t, 'sequence': seq, 'frames': 128}
                   for t, seq in [(1, 0xfffffffe), (1.003, 0xffffffff),
                                  (1.030, 0), (1.0301, 1), (1.033, 3)]]
        result = summarize_host_capture(records)
        self.assertEqual(result['captured_packets'], 5)
        self.assertEqual(result['intervals_above_17ms'], 1)
        self.assertEqual(result['intervals_below_0_5ms'], 1)
        self.assertEqual(result['consecutive_sequence_discontinuities'], 1)
        self.assertAlmostEqual(result['max_interval_ms'], 27)
        self.assertIsNone(summarize_host_capture([])['max_interval_ms'])

    def test_sender_output_and_counter_wrap(self):
        self.assertEqual(parse_count("Sent3969000 stereo frames in31008 UDP packets to192.168.1.60:5004"),
                         (3969000, 31008))
        self.assertEqual(parse_count("failed"), (None, None))
        self.assertEqual(parse_count("Sent 44100 stereo PCM frames in 345 UDP packets"),
                         (44100, 345))
        self.assertEqual(counter_delta(0xfffffffe, 2), 4)

    def test_hardware_pass_requires_matching_rx_and_checks_quality_flags(self):
        records = [sample(0, 100), sample(.1, 101), sample(.2, 110),
                   sample(.3, 110), sample(.4, 110, underruns=1)]
        summary = assess(records, .15, .25, 9)
        self.assertTrue(summary["hardware_pass"])
        self.assertEqual(summary["rx_packet_count_delta"], 9)
        self.assertEqual(summary["sequence_gap_events"], 0)
        self.assertEqual(summary["underrun_delta_during_sender"], 0)
        self.assertEqual(summary["underrun_delta_after_sender"], 1)
        self.assertEqual(summary["underrun_delta_boundary_uncertain"], 0)
        self.assertTrue(summary["active_pcm_seen_during_sender"])
        self.assertTrue(summary["link_and_pll_seen"])
        self.assertEqual(summary["fifo_level_min"], 700)
        self.assertFalse(summary["visual_quality_verified"])
        self.assertFalse(assess(records, .15, .25, 8)["hardware_pass"])
        self.assertFalse(assess(records, .15, .25, 9, arp=False)["hardware_pass"])
        # One sequence gap may be the expected telemetry/counter epoch boundary.
        one_gap = [sample(0, 100), sample(.1, 110, gaps=1),
                   sample(.2, 110, gaps=1), sample(.3, 110, gaps=1)]
        self.assertTrue(assess(one_gap, .05, .15, 10)["hardware_pass"])
        two_gaps = [sample(0, 100), sample(.1, 110, gaps=1),
                    sample(.2, 120, gaps=2), sample(.3, 120, gaps=2)]
        self.assertFalse(assess(two_gaps, .05, .15, 20)["hardware_pass"])

    def test_requires_active_link_pll_and_no_sender_period_underrun(self):
        no_active = [sample(0, 10, flags=6), sample(.1, 11, flags=6),
                     sample(.2, 12, flags=6), sample(.3, 12, flags=6)]
        self.assertFalse(assess(no_active, .05, .15, 2)["hardware_pass"])
        no_pll = [sample(0, 10, flags=3), sample(.1, 11, flags=3),
                  sample(.2, 12, flags=3), sample(.3, 12, flags=3)]
        self.assertFalse(assess(no_pll, .05, .15, 2)["hardware_pass"])
        underrun = [sample(0, 100), sample(.1, 101), sample(.2, 102, underruns=1),
                    sample(.3, 102, underruns=1), sample(.4, 102, underruns=1)]
        summary = assess(underrun, .05, .25, 2)
        self.assertEqual(summary["underrun_delta_during_sender"], 1)
        self.assertFalse(summary["hardware_pass"])

    def test_sticky_fault_prevents_hardware_pass(self):
        records = [sample(0, 10), sample(.1, 11, flags=15),
                   sample(.2, 12, flags=15), sample(.3, 12, flags=15)]
        summary = assess(records, .05, .15, 2)
        self.assertTrue(summary["sticky_pcm_overflow_seen"])
        self.assertFalse(summary["hardware_pass"])
        summary = assess([sample(0, 10)], .05, .15, 2)
        self.assertFalse(summary["hardware_pass"])

    def test_v2_diagnostics_fail_with_reasons_but_v1_zero_bits_are_ignored(self):
        legacy = assess([sample(0, 10), sample(.1, 11), sample(.2, 12), sample(.3, 12)],
                        .05, .15, 2)
        self.assertTrue(legacy['hardware_pass'])
        self.assertEqual(legacy['diagnostic_errors'], [])
        good_v2 = assess([v2_sample(0, 10), v2_sample(.1, 11), v2_sample(.2, 12),
                          v2_sample(.3, 12)], .05, .15, 2)
        self.assertTrue(good_v2['hardware_pass'])
        self.assertEqual(good_v2['rx_queue_drop_count'], 0)
        for flag, reason in ((0x67, 'DDR error'), (0xa7, 'RX frame queue overflow'),
                             (0x07, 'DDR not ready')):
            records = [v2_sample(t, rx, flags=flag) for t, rx in
                       ((0, 10), (.1, 11), (.2, 12), (.3, 12))]
            result = assess(records, .05, .15, 2)
            self.assertFalse(result['hardware_pass'])
            self.assertTrue(any(reason in message for message in result['diagnostic_errors']))

    def test_process_exit_delay_does_not_make_normal_tail_underrun_in_stream(self):
        records = [sample(.9, 100, underruns=0), sample(1.05, 101, underruns=0),
                   sample(1.15, 102, underruns=0), sample(1.25, 102, underruns=1),
                   sample(1.35, 102, underruns=1)]
        summary = assess(records, 1.0, 1.1, 2, exit_mono=1.5,
                         host=host_packets(2, 1.0, 1.1))
        self.assertEqual(summary['underrun_delta_during_sender'], 0)
        self.assertEqual(summary['underrun_delta_after_sender'], 1)
        self.assertEqual(summary['underrun_delta_boundary_uncertain'], 0)
        self.assertEqual(summary['underrun_delta_first_observed_after_last_packet'], 1)
        self.assertTrue(summary['hardware_pass'])

    def test_100ms_boundary_crossing_is_uncertain_and_fails_underflow_gate(self):
        records = [sample(.9, 100, underruns=0), sample(1.05, 101, underruns=0),
                   sample(1.15, 102, underruns=1), sample(1.25, 102, underruns=1),
                   sample(1.35, 102, underruns=1)]
        summary = assess(records, 1.0, 1.1, 2, host=host_packets(2, 1.0, 1.1))
        self.assertEqual(summary['underrun_delta_during_sender'], 0)
        self.assertEqual(summary['underrun_delta_after_sender'], 0)
        self.assertEqual(summary['underrun_delta_first_observed_after_last_packet'], 1)
        self.assertEqual(summary['underrun_delta_boundary_uncertain'], 1)
        self.assertFalse(summary['underrun_gate_clear'])
        self.assertFalse(summary['hardware_pass'])

    def test_incomplete_packet_or_mon_capture_timestamps_fail_closed(self):
        records = [sample(0, 10), sample(.1, 11), sample(.2, 12), sample(.3, 12)]
        short_host = host_packets(2, .05, .15)[:1]
        self.assertFalse(assess(records, .05, .15, 2, host=short_host)['hardware_pass'])
        missing_host_time = host_packets(2, .05, .15)
        del missing_host_time[0]['capture_time']
        self.assertFalse(assess(records, .05, .15, 2, host=missing_host_time)['hardware_pass'])
        missing_monitor_time = [dict(r) for r in records]
        missing_monitor_time[1].pop('capture_time')
        result = assess(missing_monitor_time, .05, .15, 2)
        self.assertFalse(result['monitor_window_complete'])
        self.assertFalse(result['hardware_pass'])


if __name__ == "__main__":
    unittest.main()
