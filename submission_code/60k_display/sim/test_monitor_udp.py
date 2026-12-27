import struct
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from monitor_udp import InvalidFrame, parse_mon1
from npcap_udp import checksum


def make_frame(payload=None, *, src_mac=bytes.fromhex("020000000060"),
               src_ip=bytes([192, 168, 1, 60]), dst_mac=b"\xff" * 6,
               dst_ip=b"\xff" * 4, sport=5005, dport=5005,
               fragment=0, version_ihl=0x45, udp_checksum=0):
    if payload is None:
        payload = (b"MON1" + bytes([1, 0x1f]) + struct.pack("!H", 0x1234) +
                   struct.pack("!IIIH", 0x10203040, 7, 9, 768) + bytes(10))
    udp = struct.pack("!HHHH", sport, dport, 8 + len(payload), udp_checksum) + payload
    header_len = (version_ihl & 15) * 4
    ip = bytearray(struct.pack("!BBHHHBBH4s4s", version_ihl, 0,
                               header_len + len(udp), 0x1234, fragment,
                               64, 17, 0, src_ip, dst_ip))
    if header_len > 20:
        ip.extend(bytes(header_len - 20))
    struct.pack_into("!H", ip, 10, checksum(ip))
    frame = dst_mac + src_mac + b"\x08\x00" + bytes(ip) + udp
    return frame


def mon_payload(version=1, flags=0x1f, tail=bytes(10)):
    return (b"MON1" + bytes([version, flags]) + struct.pack("!H", 0x1234) +
            struct.pack("!IIIH", 0x10203040, 7, 9, 768) + tail)


class MonitorParserTests(unittest.TestCase):
    def test_decodes_all_fields_and_broadcast_packet(self):
        got = parse_mon1(make_frame())
        self.assertEqual(got["frame_seq"], 0x1234)
        self.assertEqual(got["rx_packet_count"], 0x10203040)
        self.assertEqual(got["seq_gap_count"], 7)
        self.assertEqual(got["playout_underrun_count"], 9)
        self.assertEqual(got["fifo_level"], 768)
        self.assertTrue(got["active"] and got["link"] and got["pll_locked"])
        self.assertTrue(got["pcm_overflow"] and got["fft_watchdog"])
        self.assertIsNone(got["rx_queue_drop_count"])

    def test_v2_decodes_diagnostics_and_drop_counter(self):
        got = parse_mon1(make_frame(mon_payload(2, 0xe7, bytes.fromhex("89abcdef") + bytes(6))))
        self.assertEqual(got["version"], 2)
        self.assertEqual(got["rx_queue_drop_count"], 0x89abcdef)
        self.assertTrue(got["ddr_ready"] and got["ddr_error"] and got["rx_queue_overflow"])

    def test_v3_decodes_fifo_level_window_minimum(self):
        got = parse_mon1(make_frame(mon_payload(3, 0x67, bytes.fromhex("000000050a5c") + bytes(4))))
        self.assertEqual(got["version"], 3)
        self.assertEqual(got["rx_queue_drop_count"], 5)
        self.assertEqual(got["fifo_level_min"], 0x0a5c)
        idle = parse_mon1(make_frame(mon_payload(3, 0x66, bytes(4) + bytes([0xff, 0xff]) + bytes(4))))
        self.assertIsNone(idle["fifo_level_min"])
        with self.assertRaises(InvalidFrame):
            parse_mon1(make_frame(mon_payload(3, 0, bytes(9) + bytes([1]))))

    def test_v2_reserved_bytes_must_remain_zero(self):
        with self.assertRaises(InvalidFrame):
            parse_mon1(make_frame(mon_payload(2, 0, bytes(9) + b"\1")))

    def test_rejects_wrong_sources_destination_and_ports(self):
        for frame in (make_frame(src_mac=bytes.fromhex("020000000061")),
                      make_frame(src_ip=bytes([192, 168, 1, 61])),
                      make_frame(dst_mac=bytes.fromhex("ffffffffffff"[:-2] + "fe")),
                      make_frame(dst_ip=bytes([192, 168, 1, 72])),
                      make_frame(dport=5004), make_frame(sport=5004)):
            with self.subTest(frame=frame[:34].hex()), self.assertRaises(InvalidFrame):
                parse_mon1(frame)

    def test_rejects_truncation_lengths_checksums_and_fragments(self):
        good = make_frame()
        corrupt_ip = bytearray(good); corrupt_ip[24] ^= 1
        corrupt_length = bytearray(good); corrupt_length[17] = 59
        corrupt_udp_len = bytearray(good); corrupt_udp_len[38] = 0; corrupt_udp_len[39] = 39
        for frame in (good[:13], good[:33], good[:-1], bytes(corrupt_ip),
                      bytes(corrupt_length), bytes(corrupt_udp_len),
                      make_frame(fragment=0x2000)):
            with self.subTest(size=len(frame)), self.assertRaises(InvalidFrame):
                parse_mon1(frame)

    def test_rejects_invalid_mon1_version_reserved_and_non_udp_checksum(self):
        wrong_magic = make_frame(b"BAD!" + bytes(28))
        wrong_version = make_frame(b"MON1" + bytes([4]) + bytes(27))
        reserved = make_frame(b"MON1" + bytes([1, 0]) + bytes(16) + bytes(9) + b"\1")
        bad_udp_sum = make_frame(udp_checksum=0x1234)
        for frame in (wrong_magic, wrong_version, reserved, bad_udp_sum):
            with self.subTest(payload=frame[42:46]), self.assertRaises(InvalidFrame):
                parse_mon1(frame)


if __name__ == "__main__":
    unittest.main()
