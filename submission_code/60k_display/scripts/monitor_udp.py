"""Capture and validate MON1 status telemetry from the 60k_show board."""
import argparse
import datetime
import ipaddress
import json
import struct
import time
from pathlib import Path

from npcap_udp import NpcapUDP, checksum, mac_bytes

BOARD_MAC = "02:00:00:00:00:60"
BOARD_IP = "192.168.1.60"
PC_MAC = "6c:1f:f7:5d:62:e9"
PC_IP = "169.254.109.72"
PORT = 5005


class InvalidFrame(ValueError):
    pass


def parse_mon1(frame, board_mac=BOARD_MAC, board_ip=BOARD_IP):
    """Validate a captured frame and return decoded fields, else raise InvalidFrame."""
    if len(frame) < 14:
        raise InvalidFrame("truncated Ethernet header")
    if frame[:6] != b"\xff" * 6 or frame[6:12] != mac_bytes(board_mac):
        raise InvalidFrame("unexpected Ethernet addresses")
    if frame[12:14] != b"\x08\x00":
        raise InvalidFrame("not IPv4")
    if len(frame) < 34:
        raise InvalidFrame("truncated IPv4 header")
    ip = frame[14:]
    version_ihl = ip[0]
    if version_ihl >> 4 != 4 or (version_ihl & 15) < 5:
        raise InvalidFrame("invalid IPv4 version/header length")
    ihl = (version_ihl & 15) * 4
    if len(ip) < ihl:
        raise InvalidFrame("truncated IPv4 options")
    total_length = struct.unpack_from("!H", ip, 2)[0]
    if total_length < ihl + 8 or len(ip) < total_length:
        raise InvalidFrame("invalid/truncated IPv4 total length")
    if checksum(ip[:ihl]) != 0:
        raise InvalidFrame("bad IPv4 header checksum")
    if ip[9] != 17:
        raise InvalidFrame("not UDP")
    frag = struct.unpack_from("!H", ip, 6)[0]
    if frag & 0x3fff:
        raise InvalidFrame("fragmented IPv4 packet")
    if ip[12:16] != ipaddress.IPv4Address(board_ip).packed:
        raise InvalidFrame("unexpected source IP")
    if ip[16:20] != b"\xff" * 4:
        raise InvalidFrame("unexpected destination IP")
    udp = ip[ihl:total_length]
    source_port, dest_port, udp_length, udp_sum = struct.unpack_from("!HHHH", udp)
    if source_port != PORT or dest_port != PORT:
        raise InvalidFrame("unexpected UDP ports")
    if udp_length < 8 or udp_length != len(udp):
        raise InvalidFrame("UDP length mismatch")
    payload = udp[8:]
    if udp_sum:
        pseudo = ip[12:20] + struct.pack("!BBH", 0, 17, udp_length)
        if checksum(pseudo + udp) != 0:
            raise InvalidFrame("bad UDP checksum")
    if len(payload) != 32 or payload[:4] != b"MON1":
        raise InvalidFrame("not a 32-byte MON1 payload")
    if payload[4] not in (1, 2, 3):
        raise InvalidFrame("unsupported MON1 version")
    reserved = {1: payload[22:32], 2: payload[26:32], 3: payload[28:32]}[payload[4]]
    if any(reserved):
        raise InvalidFrame("reserved MON1 bytes are nonzero")
    fields = {
        "version": payload[4], "flags": payload[5],
        "active": bool(payload[5] & 1), "link": bool(payload[5] & 2),
        "pll_locked": bool(payload[5] & 4), "pcm_overflow": bool(payload[5] & 8),
        "fft_watchdog": bool(payload[5] & 16),
        "ddr_ready": bool(payload[5] & 32),
        "ddr_error": bool(payload[5] & 64),
        "rx_queue_overflow": bool(payload[5] & 128),
        "frame_seq": struct.unpack_from("!H", payload, 6)[0],
        "rx_packet_count": struct.unpack_from("!I", payload, 8)[0],
        "seq_gap_count": struct.unpack_from("!I", payload, 12)[0],
        "playout_underrun_count": struct.unpack_from("!I", payload, 16)[0],
        "fifo_level": struct.unpack_from("!H", payload, 20)[0],
        "rx_queue_drop_count": (struct.unpack_from("!I", payload, 22)[0]
                                if payload[4] >= 2 else None),
        # v3: lowest FIFO level in the latest 200 ms streaming window;
        # None when the board reports 0xFFFF (not streaming in that window).
        "fifo_level_min": None,
    }
    if payload[4] >= 3:
        level_min = struct.unpack_from("!H", payload, 26)[0]
        fields["fifo_level_min"] = None if level_min == 0xFFFF else level_min
    return fields


def monitor(duration, report, adapter="ASIX", source_mac=PC_MAC, source_ip=PC_IP):
    """Capture only validated board status frames and persist decoded JSON lines."""
    if duration <= 0:
        raise ValueError("duration must be positive")
    report = Path(report)
    report.parent.mkdir(parents=True, exist_ok=True)
    received = rejected = 0
    end = time.perf_counter() + duration
    with NpcapUDP(adapter, source_mac, source_ip, target_ip=BOARD_IP,
                  target_mac=BOARD_MAC, port=PORT) as nic, report.open("a", encoding="utf-8") as out:
        while time.perf_counter() < end:
            frame = nic.receive(min(0.1, end - time.perf_counter()))
            if frame is None:
                continue
            try:
                fields = parse_mon1(frame)
            except InvalidFrame:
                rejected += 1
                continue
            record = {"time": datetime.datetime.now().astimezone().isoformat(),
                      "board_mac": BOARD_MAC, "board_ip": BOARD_IP, **fields}
            out.write(json.dumps(record, separators=(",", ":")) + "\n")
            out.flush()
            received += 1
    return {"valid_mon1_frames": received, "ignored_frames": rejected,
            "report": str(report), "duration_s": duration}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--adapter", default="ASIX", help="unique Npcap adapter name/description selector")
    parser.add_argument("--source-mac", default=PC_MAC)
    parser.add_argument("--source-ip", default=PC_IP)
    parser.add_argument("--duration", type=float, default=30.0)
    parser.add_argument("--report", default="build/monitor_udp.jsonl")
    args = parser.parse_args()
    print(json.dumps(monitor(args.duration, args.report, args.adapter,
                             args.source_mac, args.source_ip), ensure_ascii=False))


if __name__ == "__main__":
    main()
