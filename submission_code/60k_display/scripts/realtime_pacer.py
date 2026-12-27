"""Low-jitter PCM packet pacing for Windows and other desktop hosts.

Uses a process-local 1 ms Windows timer request plus a short final spin. If
deadlines fall behind, it permits measured catch-up at no more than 2x
the nominal packet rate. This keeps a late sender from emitting an immediate
run of packets while preserving every PCM frame and its order.
"""
import ctypes
from collections import deque
import math
import sys
import time


class _WinTimer:
    def __init__(self):
        self._dll = None
        if sys.platform == "win32":
            self._dll = ctypes.WinDLL("winmm")
            self._dll.timeBeginPeriod.argtypes = [ctypes.c_uint]
            self._dll.timeBeginPeriod.restype = ctypes.c_uint
            self._dll.timeEndPeriod.argtypes = [ctypes.c_uint]
            self._dll.timeEndPeriod.restype = ctypes.c_uint

    def begin(self, milliseconds):
        return 1 if self._dll is None else self._dll.timeBeginPeriod(milliseconds)

    def end(self, milliseconds):
        if self._dll is not None:
            self._dll.timeEndPeriod(milliseconds)


class _WinPriority:
    """Temporarily raise only this sender process to ABOVE_NORMAL, then restore."""
    ABOVE_NORMAL = 0x00008000
    HIGH = 0x00000080
    REALTIME = 0x00000100

    def __init__(self):
        self._kernel = None
        self._handle = None
        self._original = 0
        self._changed = False
        if sys.platform == "win32":
            self._kernel = ctypes.WinDLL("kernel32", use_last_error=True)
            self._kernel.GetCurrentProcess.restype = ctypes.c_void_p
            self._kernel.GetPriorityClass.argtypes = [ctypes.c_void_p]
            self._kernel.GetPriorityClass.restype = ctypes.c_uint
            self._kernel.SetPriorityClass.argtypes = [ctypes.c_void_p, ctypes.c_uint]
            self._kernel.SetPriorityClass.restype = ctypes.c_int

    def raise_priority(self):
        if self._kernel is None:
            return False
        self._handle = self._kernel.GetCurrentProcess()
        self._original = self._kernel.GetPriorityClass(self._handle)
        if self._original in (self.ABOVE_NORMAL, self.HIGH, self.REALTIME):
            return True
        self._changed = bool(self._original and
                             self._kernel.SetPriorityClass(self._handle, self.ABOVE_NORMAL))
        return self._changed

    def restore(self):
        if self._kernel is not None and self._handle is not None and self._original and self._changed:
            self._kernel.SetPriorityClass(self._handle, self._original)
        self._handle = None
        self._changed = False


class RealtimePacer:
    """Wait for sample-index deadlines and report observed send timing.

    `wait(frame_index)` is called immediately before each datagram send and
    `record_sent()` immediately after it. The schedule epoch never moves;
    lateness, bounded catch-up, and wall-clock duration remain visible in stats.
    """

    def __init__(self, rate, packet_frames, spin_window=0.001,
                 clock=None, sleeper=None, timer_api=None, priority_api=None):
        if rate <= 0 or packet_frames <= 0 or spin_window < 0:
            raise ValueError("rate/packet_frames must be positive and spin_window non-negative")
        self.rate = float(rate)
        self.packet_frames = int(packet_frames)
        self.interval = self.packet_frames / self.rate
        self.spin_window = float(spin_window)
        self.min_catchup_gap = self.interval * 0.5
        self.clock = clock or time.perf_counter
        self.sleeper = sleeper or time.sleep
        self.timer_api = timer_api or _WinTimer()
        self.priority_api = priority_api or _WinPriority()
        self.priority_active = self.priority_api.raise_priority()
        self.timer_active = False
        try:
            self.timer_active = self.timer_api.begin(1) == 0
        except Exception:
            self.priority_api.restore()
            raise
        self.origin = self.clock()
        self.deadline = self.origin
        self.late_packets = 0
        self.catchup_packets = 0
        self.max_lag = 0.0
        self.sent = 0
        self.bursts = 0
        self.min_interval = None
        self.max_interval = 0.0
        self._last_sent = None
        self._first_sent = None
        self._nominal_deadline = self.origin
        self._lags = deque(maxlen=self.SAMPLE_WINDOW)
        self._intervals = deque(maxlen=self.SAMPLE_WINDOW)
        self._closed = False

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()

    def close(self):
        if not self._closed:
            try:
                if self.timer_active:
                    self.timer_api.end(1)
            finally:
                self.priority_api.restore()
                self._closed = True

    def wait(self, frame_index):
        if self._closed:
            raise RuntimeError("pacer is closed")
        nominal = self.origin + frame_index / self.rate
        self._nominal_deadline = nominal
        target = nominal
        if self._last_sent is not None:
            target = max(target, self._last_sent + self.min_catchup_gap)
        if target > nominal:
            self.catchup_packets += 1
        now = self.clock()
        lag = max(0.0, now - nominal)
        self.max_lag = max(self.max_lag, lag)
        self.deadline = target
        while True:
            remaining = target - self.clock()
            if remaining <= 0:
                return
            if remaining > self.spin_window:
                self.sleeper(remaining - self.spin_window)
            # Final sub-millisecond wait avoids Windows sleep quantization.

    def record_sent(self):
        now = self.clock()
        lag = max(0.0, now - self._nominal_deadline)
        self.max_lag = max(self.max_lag, lag)
        self._lags.append(lag)
        if lag > self.interval * 0.25:
            self.late_packets += 1
        if self._last_sent is not None:
            interval = now - self._last_sent
            self._intervals.append(interval)
            self.min_interval = interval if self.min_interval is None else min(self.min_interval, interval)
            self.max_interval = max(self.max_interval, interval)
            if interval < self.interval * 0.5:
                self.bursts += 1
        self._last_sent = now
        if self._first_sent is None:
            self._first_sent = now
        self.sent += 1

    def summary(self):
        def percentile(values, q):
            if not values:
                return None
            ordered = sorted(values)
            index = min(len(ordered) - 1, math.ceil(q * len(ordered)) - 1)
            return round(ordered[index] * 1000, 3)

        return {
            "packets": self.sent,
            "timer_1ms_active": self.timer_active,
            "above_normal_priority_active": self.priority_active,
            "late_packets_over_25pct_interval": self.late_packets,
            "catchup_packets": self.catchup_packets,
            "max_schedule_lag_ms": round(self.max_lag * 1000, 3),
            "schedule_lag_p95_ms": percentile(self._lags, 0.95),
            "schedule_lag_p99_ms": percentile(self._lags, 0.99),
            "sub_half_interval_bursts": self.bursts,
            "min_send_interval_ms": None if self.min_interval is None else round(self.min_interval * 1000, 3),
            "send_interval_p50_ms": percentile(self._intervals, 0.50),
            "send_interval_p95_ms": percentile(self._intervals, 0.95),
            "send_interval_p99_ms": percentile(self._intervals, 0.99),
            "percentile_sample_window": self.SAMPLE_WINDOW,
            "percentile_samples": {"schedule_lag": len(self._lags),
                                   "send_interval": len(self._intervals)},
            "max_send_interval_ms": round(self.max_interval * 1000, 3),
            "measured_stream_duration_s": (None if self._first_sent is None else
                                            round(self._last_sent - self._first_sent, 3)),
        }
    SAMPLE_WINDOW = 65536

