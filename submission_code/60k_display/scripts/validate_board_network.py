"""Run an end-to-end Ethernet PCM/telemetry check against a programmed board.

Requires a MON1-enabled FPGA image to be programmed first. Uses Npcap on the
selected physical adapter and does not alter Windows addresses or routes.
"""
import argparse
import datetime
import json
import math
from pathlib import Path
import re
import socket
import struct
import subprocess
import sys
import time

from monitor_udp import BOARD_IP, BOARD_MAC, PC_IP, PC_MAC, InvalidFrame, parse_mon1
from npcap_udp import NpcapUDP, checksum, mac_bytes

ROOT = Path(__file__).resolve().parents[1]


def adapter_link_up(source_mac, source_ip, expected_link_mbps=None):
    """Resolve the requested MAC in psutil's adapter table and require link-up."""
    try:
        import psutil
    except ImportError as exc:
        raise RuntimeError("psutil is required to confirm adapter link before sending") from exc
    wanted = source_mac.lower().replace("-", ":")
    found = []
    for name, addresses in psutil.net_if_addrs().items():
        macs = [a.address.lower().replace("-", ":") for a in addresses
                if a.family == getattr(psutil, "AF_LINK", object())]
        if wanted in macs:
            stats = psutil.net_if_stats().get(name)
            ips = [a.address.split("%", 1)[0] for a in addresses if a.family == socket.AF_INET]
            found.append({"name": name, "isup": bool(stats and stats.isup),
                          "speed_mbps": stats.speed if stats else None, "ipv4": ips})
    if len(found) != 1:
        raise RuntimeError("source MAC must identify exactly one Windows adapter; found %r" % found)
    if not found[0]["isup"]:
        raise RuntimeError("selected physical adapter link is down: %s" % found[0]["name"])
    if source_ip not in found[0]["ipv4"]:
        raise RuntimeError("source IP %s is not assigned to selected adapter %s" %
                           (source_ip, found[0]["name"]))
    if expected_link_mbps is not None and found[0]["speed_mbps"] != expected_link_mbps:
        raise RuntimeError("selected adapter negotiated %s Mbps, expected %s Mbps; sender was not started" %
                           (found[0]["speed_mbps"], expected_link_mbps))
    return found[0]


def new_report_dir(base, now=None):
    stamp = (now or datetime.datetime.now().astimezone()).strftime("%Y%m%d_%H%M%S")
    root = Path(base)
    root.mkdir(parents=True, exist_ok=True)
    target = root / ("hardware_" + stamp)
    suffix = 1
    while target.exists():
        target = root / ("hardware_%s_%02d" % (stamp, suffix))
        suffix += 1
    target.mkdir()
    return target


def parse_count(output):
    match = re.search(r"Sent\s*(\d+)\s+stereo (?:PCM )?frames in\s*(\d+)\s+UDP packets", output)
    if not match:
        return None, None
    return int(match.group(1)), int(match.group(2))


def counter_delta(before, after):
    return (after - before) & 0xffffffff


def parse_host_pcm_frame(frame, source_mac=PC_MAC, source_ip=PC_IP):
    """Retain only metadata from this PC's valid PCM1 frames to this board."""
    if (len(frame) < 78 or frame[:6] != mac_bytes(BOARD_MAC)
            or frame[6:12] != mac_bytes(source_mac) or frame[12:14] != b'\x08\x00'
            or frame[14] != 0x45 or frame[23] != 17):
        return None
    header = frame[14:34]
    if (checksum(header) != 0 or frame[26:30] != socket.inet_aton(source_ip)
            or frame[30:34] != socket.inet_aton(BOARD_IP)
            or (struct.unpack_from('!H', frame, 20)[0] & 0x3fff)):
        return None
    ip_len = struct.unpack_from('!H', frame, 16)[0]
    udp_len = struct.unpack_from('!H', frame, 38)[0]
    if (struct.unpack_from('!H', frame, 36)[0] != 5004
            or ip_len != udp_len + 20 or len(frame) < 14 + ip_len):
        return None
    udp = frame[34:34 + udp_len]
    if len(udp) < 44:
        return None
    if struct.unpack_from('!H', udp, 6)[0]:
        pseudo = frame[26:34] + struct.pack('!BBH', 0, 17, udp_len)
        if checksum(pseudo + udp) != 0:
            return None
    payload = udp[8:]
    if payload[:4] != b'PCM1':
        return None
    seq, rate, count, flags = struct.unpack_from('<IIHH', payload, 4)
    if rate != 44100 or not 1 <= count <= 248 or len(payload) != 32 + count * 4:
        return None
    return {'sequence': seq, 'frames': count}


def summarize_host_capture(records):
    intervals = [(b['capture_time'] - a['capture_time']) * 1000
                 for a, b in zip(records, records[1:])]
    positive = sorted(x for x in intervals if x >= 0)
    return {
        'captured_packets': len(records), 'timestamp_source': 'Npcap driver Unix timestamp',
        'max_interval_ms': max(positive) if positive else None,
        'median_interval_ms': positive[len(positive)//2] if positive else None,
        'intervals_below_0_5ms': sum(0 <= x < 0.5 for x in intervals),
        'intervals_above_17ms': sum(x > 17 for x in intervals),
        'negative_timestamp_intervals': sum(x < 0 for x in intervals),
        'consecutive_sequence_discontinuities': sum(
            ((b['sequence'] - a['sequence']) & 0xffffffff) != 1
            for a, b in zip(records, records[1:])),
        'scope': 'Host adapter capture does not prove PHY arrival or FPGA acceptance.'}


def derive_packet_window(host_capture, expected_packets, expected_frames=None):
    """Require a complete, ordered Npcap capture and derive first/last PCM times."""
    errors = []
    if expected_packets is None or expected_packets <= 0:
        errors.append('sender packet count is missing or invalid')
    if not host_capture:
        errors.append('host PCM capture is empty')
    if expected_packets is not None and len(host_capture) != expected_packets:
        errors.append('host PCM capture packet count does not match sender')
    total_frames = 0
    previous_time = None
    for index, record in enumerate(host_capture):
        if record.get('sequence') != (index & 0xffffffff):
            errors.append('host PCM capture sequence is incomplete or reordered at index %d' % index)
            break
        count = record.get('frames')
        if not isinstance(count, int) or not 1 <= count <= 248:
            errors.append('host PCM capture has an invalid frame count at index %d' % index)
        else:
            total_frames += count
        stamp = record.get('capture_time')
        if not isinstance(stamp, (int, float)) or not math.isfinite(stamp):
            errors.append('host PCM capture timestamp is missing/invalid at index %d' % index)
        elif previous_time is not None and stamp <= previous_time:
            errors.append('host PCM capture timestamps are not strictly increasing')
        else:
            previous_time = stamp
    if expected_frames is not None and total_frames != expected_frames:
        errors.append('host PCM capture frame total does not match sender')
    valid = not errors and len(host_capture) >= 2
    if len(host_capture) < 2:
        errors.append('host PCM capture does not establish a time window')
        valid = False
    return {
        'valid': valid,
        'errors': errors,
        'first_packet_time': host_capture[0].get('capture_time') if host_capture else None,
        'last_packet_time': host_capture[-1].get('capture_time') if host_capture else None,
        'captured_packets': len(host_capture),
        'expected_packets': expected_packets,
        'captured_frames': total_frames,
        'expected_frames': expected_frames,
        'window_duration_s': (host_capture[-1]['capture_time'] - host_capture[0]['capture_time']
                              if valid else None),
        'sequence_complete': valid and all(r.get('sequence') == (i & 0xffffffff)
                                           for i, r in enumerate(host_capture)),
    }


def monitor_window_records(records, packet_window, max_interval_s=0.25):
    """Validate driver timestamps around the packet window and retain that span.

    A missing preflight prefix can be discarded once a timestamped baseline
    before the first PCM packet exists. Any missing/invalid timestamp after
    that baseline makes the interval evidence incomplete.
    """
    if not packet_window.get('valid'):
        return {'complete': False, 'errors': ['packet window is incomplete'], 'records': [],
                'max_interval_s': None, 'ignored_untimestamped_prefix_records': 0}
    start = packet_window['first_packet_time']
    end = packet_window['last_packet_time']
    stamps = []
    for i, record in enumerate(records):
        value = record.get('capture_time')
        if isinstance(value, (int, float)) and math.isfinite(value):
            stamps.append((i, float(value), record))
    baselines = [(i, t, r) for i, t, r in stamps if t < start]
    errors = []
    if not baselines:
        return {'complete': False, 'errors': ['no timestamped MON1 baseline before first PCM packet'],
                'records': [], 'max_interval_s': None, 'ignored_untimestamped_prefix_records': 0}
    baseline_i, _, _ = baselines[-1]
    relevant = records[baseline_i:]
    selected = []
    missing_in_span = 0
    for offset, record in enumerate(relevant, start=baseline_i):
        stamp = record.get('capture_time')
        if not isinstance(stamp, (int, float)) or not math.isfinite(stamp):
            missing_in_span += 1
            errors.append('MON1 capture timestamp missing at/after pre-window baseline index %d' % offset)
        else:
            selected.append(record)
    selected.sort(key=lambda r: r['capture_time'])
    times = [float(r['capture_time']) for r in selected]
    if any(b <= a for a, b in zip(times, times[1:])):
        errors.append('MON1 driver timestamps are not strictly increasing')
    before = [t for t in times if t < start]
    after = [t for t in times if t > end]
    if not before:
        errors.append('no timestamped MON1 sample before packet window')
    if len(after) < 2:
        errors.append('fewer than two timestamped MON1 samples after final PCM packet')
    relevant_times = [t for t in times if (before and t >= before[-1])]
    intervals = [b - a for a, b in zip(relevant_times, relevant_times[1:])]
    max_interval = max(intervals) if intervals else None
    if max_interval is None or max_interval > max_interval_s:
        errors.append('MON1 timestamp coverage has a gap over %.0f ms' % (max_interval_s * 1000))
    return {
        'complete': not errors,
        'errors': errors,
        'records': selected,
        'max_interval_s': max_interval,
        'before_samples': len(before),
        'after_samples': len(after),
        'ignored_untimestamped_prefix_records': baseline_i,
        'missing_timestamps_in_span': missing_in_span,
    }


def analyze_underrun_window(records, start, end):
    """Classify counter increments only when both 100 ms samples bound them."""
    during = after = uncertain = observed_after_end = before = 0
    uncertain_events = []
    for a, b in zip(records, records[1:]):
        ta, tb = float(a['capture_time']), float(b['capture_time'])
        delta = counter_delta(a['playout_underrun_count'], b['playout_underrun_count'])
        if not delta:
            continue
        if tb > end:
            observed_after_end += delta
        if tb <= start:
            before += delta
        elif ta >= end:
            after += delta
        elif ta >= start and tb < end:
            during += delta
        else:
            # The 100 ms sample interval crosses a stream boundary. The event
            # may be a normal tail drain or a true in-stream underrun; fail closed.
            uncertain += delta
            uncertain_events.append({'from_capture_time': ta, 'to_capture_time': tb,
                                     'delta': delta,
                                     'reason': 'MON1 sampling interval overlaps PCM window boundary'})
    return {'during': during, 'after': after, 'boundary_uncertain': uncertain,
            'first_observed_after_last_packet': observed_after_end,
            'before': before, 'uncertain_events': uncertain_events}


def summarize(records, sender_start_mono, sender_end_mono, expected_packets, sender_exit,
              arp_ok, capture_start_mono, host_capture=None, expected_frames=None,
              sender_finished_wall=None):
    """Assess telemetry against actual first/last PCM frames seen by Npcap."""
    packet_window = derive_packet_window(host_capture or [], expected_packets, expected_frames)
    monitor = monitor_window_records(records, packet_window)
    ordered = monitor['records']
    start = packet_window['first_packet_time']
    end = packet_window['last_packet_time']
    if not monitor['complete']:
        start = end = None
    pre = [r for r in ordered if r['capture_time'] < start] if start is not None else []
    during = [r for r in ordered if start <= r['capture_time'] <= end] if start is not None else []
    active_during = [r for r in during if r["flags"] & 1]
    after = [r for r in ordered if r['capture_time'] > end] if end is not None else []
    first = pre[-1] if pre else None
    last = after[-1] if after else None
    rx_delta = (counter_delta(first["rx_packet_count"], last["rx_packet_count"])
                if first and last else None)
    gap_deltas = [counter_delta(a["seq_gap_count"], b["seq_gap_count"])
                  for a, b in zip(ordered, ordered[1:])]
    under = (analyze_underrun_window(ordered, start, end)
             if start is not None else {'during': None, 'after': None,
                                        'boundary_uncertain': None,
                                        'first_observed_after_last_packet': None,
                                        'before': None, 'uncertain_events': []})
    flags = [r["flags"] for r in ordered]
    levels = [r["fifo_level"] for r in active_during]
    overflow = any(f & 8 for f in flags)
    watchdog = any(f & 16 for f in flags)
    # v1 has no DDR/RX-queue diagnostic contract; never interpret its zero
    # values as a fault. Evaluate diagnostics only when a v2 sample exists.
    diag_records = [r for r in ordered if (r.get('version') or 0) >= 2]
    # v3 window minima cover the whole run between 100 ms MON1 samples.
    window_minima = [r["fifo_level_min"] for r in active_during
                     if r.get("fifo_level_min") is not None]
    diagnostic_errors = []
    if diag_records:
        if any(not r.get('ddr_ready', False) for r in diag_records):
            diagnostic_errors.append('MON1 v2 reports DDR not ready')
        if any(r.get('ddr_error', False) for r in diag_records):
            diagnostic_errors.append('MON1 v2 reports DDR error')
        if any(r.get('rx_queue_overflow', False) for r in diag_records):
            diagnostic_errors.append('MON1 v2 reports RX frame queue overflow')
    present = bool(ordered)
    rx_match = expected_packets is not None and rx_delta == expected_packets
    gaps_total = sum(gap_deltas)
    link_and_pll_seen = any((r["flags"] & 0x06) == 0x06 for r in during)
    passed = bool(arp_ok and present and sender_exit == 0 and rx_match and
                  packet_window['valid'] and monitor['complete'] and active_during and
                  under['during'] == 0 and under['boundary_uncertain'] == 0 and gaps_total <= 1 and
                  link_and_pll_seen and not overflow and not watchdog and not diagnostic_errors)
    exit_delay_ms = None
    if sender_finished_wall and packet_window['valid']:
        try:
            exit_time = datetime.datetime.fromisoformat(sender_finished_wall).timestamp()
            exit_delay_ms = (exit_time - end) * 1000
        except (TypeError, ValueError, OSError):
            pass
    return {
        "hardware_pass": passed,
        "arp_ok": bool(arp_ok), "mon1_present": present, "sender_exit_code": sender_exit,
        "sender_expected_packets": expected_packets, "rx_packet_count_delta": rx_delta,
        "rx_packet_count_matches": rx_match,
        "sequence_gap_count_delta_total": sum(gap_deltas),
        "sequence_gap_events": sum(1 for value in gap_deltas if value),
        "sequence_gap_within_tolerance": gaps_total <= 1,
        "underrun_delta_during_sender": under['during'],
        "underrun_delta_after_sender": under['after'],
        "underrun_delta_boundary_uncertain": under['boundary_uncertain'],
        "underrun_delta_first_observed_after_last_packet": under['first_observed_after_last_packet'],
        "underrun_delta_before_packet_window": under['before'],
        "underrun_boundary_events": under['uncertain_events'],
        "underrun_gate_clear": (under['during'] == 0 and under['boundary_uncertain'] == 0),
        "packet_window": packet_window,
        "monitor_window_complete": monitor['complete'],
        "monitor_window_errors": monitor['errors'],
        "monitor_window_ignored_untimestamped_prefix_records": monitor.get(
            'ignored_untimestamped_prefix_records', 0),
        "monitor_window_samples_before": monitor.get('before_samples', 0),
        "monitor_window_samples_after": monitor.get('after_samples', 0),
        "monitor_max_capture_interval_ms": (monitor['max_interval_s'] * 1000
                                             if monitor['max_interval_s'] is not None else None),
        "sender_process_exit_delay_after_last_pcm_ms": exit_delay_ms,
        "active_pcm_seen_during_sender": bool(active_during),
        "link_and_pll_seen": link_and_pll_seen,
        "fifo_level_min": min(levels) if levels else None,
        "fifo_level_max": max(levels) if levels else None,
        "fifo_level_window_min": min(window_minima) if window_minima else None,
        "sticky_pcm_overflow_seen": overflow, "fft_watchdog_seen": watchdog,
        "rx_queue_drop_count": (diag_records[-1].get('rx_queue_drop_count') if diag_records else None),
        "diagnostic_errors": diagnostic_errors,
        "mon1_records": len(ordered),
        "visual_quality_verified": False,
        "capture_started_monotonic": capture_start_mono,
    }


def make_sender_command(midi, duration, source_mac, source_ip, adapter):
    common = [sys.executable, str(Path(__file__).with_name("send_midi_udp.py" if midi else "send_pcm_udp.py")),
              "--npcap-adapter", adapter, "--source-mac", source_mac,
              "--bind-ip", source_ip, "--ip", BOARD_IP, "--port", "5004"]
    if midi:
        return common + [str(Path(midi).resolve()), "--duration", str(duration)]
    return common + ["--tone", "440", "--right-tone", "659.255", "--amplitude", "12000",
                     "--keys", "69,76", "--duration", str(duration)]


def run(duration=30.0, midi=None, adapter="ASIX", source_mac=PC_MAC, source_ip=PC_IP,
        report_root=None, preflight_timeout=2.0, post_capture=2.0,
        expected_link_mbps=None):
    if duration <= 0 or preflight_timeout <= 0 or post_capture < 0:
        raise ValueError("duration/preflight must be positive and post-capture non-negative")
    report_dir = new_report_dir(report_root or ROOT / "build" / "board_network")
    jsonl_path = report_dir / "monitor_udp.jsonl"
    report = {"created": datetime.datetime.now().astimezone().isoformat(),
              "adapter": adapter, "source_mac": source_mac, "source_ip": source_ip,
              "board_mac": BOARD_MAC, "board_ip": BOARD_IP, "report_dir": str(report_dir),
              "status": "started", "expected_link_mbps": expected_link_mbps}
    report_path = report_dir / "result.json"
    start_capture = time.perf_counter()
    records = []
    host_capture = []
    proc = None
    sender_start = sender_end = start_capture
    sender_output = ""
    try:
        link = adapter_link_up(source_mac, source_ip, expected_link_mbps)
        report["adapter_link"] = link
        with NpcapUDP(adapter, source_mac, source_ip, target_ip=BOARD_IP,
                      target_mac=BOARD_MAC, port=5005) as nic:
            arp = nic.arp_probe(timeout=2.0)
        report["arp"] = arp
        if not arp["arp_reply_hex"]:
            raise RuntimeError("board ARP probe failed; sender was not started")

        # Capture must already see this image's telemetry before any PCM is sent.
        with NpcapUDP(adapter, source_mac, source_ip, target_ip=BOARD_IP,
                      target_mac=BOARD_MAC, port=5005) as nic:
            deadline = time.perf_counter() + preflight_timeout
            while time.perf_counter() < deadline:
                captured = nic.receive_with_timestamp(min(0.1, deadline - time.perf_counter()))
                if captured is None:
                    continue
                frame, capture_time = captured
                try:
                    fields = parse_mon1(frame)
                except InvalidFrame:
                    continue
                record = {"time": datetime.datetime.now().astimezone().isoformat(),
                          "capture_time": capture_time, "_mono": time.perf_counter(), "board_mac": BOARD_MAC,
                          "board_ip": BOARD_IP, **fields}
                records.append(record)
                break
            if not records:
                raise RuntimeError("no valid MON1 received during preflight; PCM sender was not started (current FCB7 has no MON1)")

            command = make_sender_command(midi, duration, source_mac, source_ip, adapter)
            report["sender_command"] = command
            sender_start = time.perf_counter()
            proc = subprocess.Popen(command, cwd=str(ROOT), stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, text=True,
                                    creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
            sender_returned = False
            while True:
                now = time.perf_counter()
                captured = nic.receive_with_timestamp(0.01)
                if captured is not None:
                    frame, capture_time = captured
                    pcm_meta = parse_host_pcm_frame(frame, source_mac, source_ip)
                    if pcm_meta is not None:
                        host_capture.append({'capture_time': capture_time, **pcm_meta})
                    try:
                        fields = parse_mon1(frame)
                    except InvalidFrame:
                        fields = None
                    if fields:
                        records.append({"time": datetime.datetime.now().astimezone().isoformat(),
                                        "capture_time": capture_time,
                                        "_mono": time.perf_counter(), "board_mac": BOARD_MAC,
                                        "board_ip": BOARD_IP, **fields})
                if not sender_returned and proc.poll() is not None:
                    sender_returned = True
                    sender_end = time.perf_counter()
                    sender_output = proc.communicate()[0]
                    report["sender_exit_code"] = proc.returncode
                    report["sender_output"] = sender_output
                    report["sender_finished"] = datetime.datetime.now().astimezone().isoformat()
                    post_deadline = sender_end + post_capture
                if sender_returned and time.perf_counter() >= post_deadline:
                    break
            report["sender_exit_code"] = proc.returncode
            report["sender_output"] = sender_output
        frames, packets = parse_count(sender_output)
        summary = summarize(records, sender_start, sender_end, packets, proc.returncode,
                            bool(report["arp"].get("arp_reply_hex")), start_capture,
                            host_capture=host_capture, expected_frames=frames,
                            sender_finished_wall=report.get("sender_finished"))
        report["sender_frames"] = frames
        report["summary"] = summary
        report["status"] = "complete" if summary["hardware_pass"] else "failed_validation"
    except Exception as exc:
        if proc is not None and proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
        report["status"] = "preflight_or_runtime_error"
        report["error"] = str(exc)
        if proc is not None:
            report["sender_exit_code"] = proc.poll()
            report["sender_output"] = sender_output
    finally:
        host_path = report_dir / 'pcm_host_capture.jsonl'
        with host_path.open('w', encoding='utf-8') as out:
            for record in host_capture:
                out.write(json.dumps(record, separators=(',', ':')) + '\n')
        report['host_adapter_capture'] = summarize_host_capture(host_capture)
        report['host_adapter_capture_jsonl'] = str(host_path)
        with jsonl_path.open("w", encoding="utf-8") as out:
            for record in records:
                record = {key: value for key, value in record.items() if not key.startswith("_")}
                out.write(json.dumps(record, separators=(",", ":")) + "\n")
        report["monitor_jsonl"] = str(jsonl_path)
        report_path.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    return report


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--duration", type=float, default=30.0)
    p.add_argument("--midi", help="optional MIDI file; otherwise send the 440/659.255 Hz test tone")
    p.add_argument("--adapter", default="ASIX")
    p.add_argument("--source-mac", default=PC_MAC)
    p.add_argument("--source-ip", default=PC_IP)
    p.add_argument("--report-root", default=str(ROOT / "build" / "board_network"))
    p.add_argument("--preflight-timeout", type=float, default=2.0)
    p.add_argument("--post-capture", type=float, default=2.0)
    p.add_argument("--expected-link-mbps", type=int, choices=(10, 100, 1000),
                   help="require the actual adapter's negotiated speed before sending")
    args = p.parse_args()
    report = run(args.duration, args.midi, args.adapter, args.source_mac,
                 args.source_ip, args.report_root, args.preflight_timeout, args.post_capture,
                 args.expected_link_mbps)
    print(json.dumps(report, indent=2, ensure_ascii=False))
    return 0 if report["status"] == "complete" else 1


if __name__ == "__main__":
    raise SystemExit(main())
