import math
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from realtime_pacer import RealtimePacer


class FakeClock:
    def __init__(self, quantum=0.001):
        self.now = 0.0
        self.quantum = quantum

    def __call__(self):
        self.now += 0.00002
        return self.now

    def sleep(self, duration):
        self.now += math.ceil(duration / self.quantum) * self.quantum


class TimerAPI:
    def __init__(self):
        self.calls = []

    def begin(self, value):
        self.calls.append(("begin", value))
        return 0

    def end(self, value):
        self.calls.append(("end", value))


class PriorityAPI:
    def __init__(self):
        self.calls = []

    def raise_priority(self):
        self.calls.append("raise")
        return True

    def restore(self):
        self.calls.append("restore")


class RealtimePacerTests(unittest.TestCase):
    def test_late_wakeup_uses_bounded_catchup_without_dropping_indices(self):
        clock = FakeClock()
        timer = TimerAPI()
        priority = PriorityAPI()
        indices = []
        pacer = RealtimePacer(44100, 128, clock=clock, sleeper=clock.sleep,
                              timer_api=timer, priority_api=priority)
        with pacer:
            for packet_index in range(200):
                if packet_index == 40:
                    clock.now += 0.012  # model a scheduler pause, without any network I/O
                frame_index = packet_index * 128
                pacer.wait(frame_index)
                indices.append(frame_index)
                pacer.record_sent()
        stats = pacer.summary()
        nominal_ms = 128 / 44100 * 1000
        self.assertEqual(indices, [i * 128 for i in range(200)])
        self.assertEqual(stats["packets"], 200)
        self.assertTrue(stats["late_packets_over_25pct_interval"] > 0)
        self.assertTrue(stats["catchup_packets"] > 0)
        self.assertEqual(stats["sub_half_interval_bursts"], 0)
        self.assertGreaterEqual(stats["min_send_interval_ms"], nominal_ms * 0.5 - 0.05)
        self.assertIsNotNone(stats["send_interval_p99_ms"])
        self.assertEqual(timer.calls, [("begin", 1), ("end", 1)])
        self.assertEqual(priority.calls, ["raise", "restore"])
        self.assertGreater(stats["measured_stream_duration_s"], 0)

    def test_pacer_close_is_idempotent_and_wait_rejects_closed_instance(self):
        timer = TimerAPI()
        priority = PriorityAPI()
        pacer = RealtimePacer(44100, 128, clock=FakeClock(), sleeper=lambda _: None,
                              timer_api=timer, priority_api=priority)
        pacer.close()
        pacer.close()
        self.assertEqual(timer.calls, [("begin", 1), ("end", 1)])
        self.assertEqual(priority.calls, ["raise", "restore"])
        with self.assertRaises(RuntimeError):
            pacer.wait(0)

    def test_lag_percentiles_use_post_send_timing_sample(self):
        clock = FakeClock()
        pacer = RealtimePacer(44100, 128, clock=clock, sleeper=clock.sleep,
                              timer_api=TimerAPI(), priority_api=PriorityAPI())
        pacer.wait(0)
        clock.now += 0.010
        pacer.record_sent()
        stats = pacer.summary()
        self.assertGreater(stats["schedule_lag_p99_ms"], 9.0)
        self.assertEqual(stats["percentile_samples"]["schedule_lag"], 1)
        pacer.close()

    def test_long_input_timing_samples_are_bounded_but_counters_are_full_run(self):
        clock = FakeClock()
        pacer = RealtimePacer(44100, 128, clock=clock, sleeper=clock.sleep,
                              timer_api=TimerAPI(), priority_api=PriorityAPI())
        for index in range(pacer.SAMPLE_WINDOW + 20):
            pacer.wait(index * 128)
            pacer.record_sent()
        stats = pacer.summary()
        self.assertEqual(stats["packets"], pacer.SAMPLE_WINDOW + 20)
        self.assertEqual(stats["percentile_samples"]["schedule_lag"], pacer.SAMPLE_WINDOW)
        self.assertEqual(stats["percentile_samples"]["send_interval"], pacer.SAMPLE_WINDOW)


if __name__ == "__main__":
    unittest.main()
