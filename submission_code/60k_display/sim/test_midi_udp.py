import importlib.util
import math
from pathlib import Path
import struct
import tempfile
import unittest

MODULE_PATH = Path(__file__).resolve().parents[1] / "scripts" / "send_midi_udp.py"
SPEC = importlib.util.spec_from_file_location("send_midi_udp", MODULE_PATH)
midi = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(midi)


def vlq(value):
    parts = [value & 0x7f]
    value >>= 7
    while value:
        parts.insert(0, (value & 0x7f) | 0x80)
        value >>= 7
    return bytes(parts)


def track(events):
    body = b"".join(vlq(delta) + message for delta, message in events)
    body += b"\x00\xff\x2f\x00"
    return b"MTrk" + len(body).to_bytes(4, "big") + body


def smf(tracks, ppqn=480):
    header = b"MThd\x00\x00\x00\x06" + struct.pack(">HHH", 1 if len(tracks) > 1 else 0, len(tracks), ppqn)
    return header + b"".join(tracks)


class MidiUdpTests(unittest.TestCase):
    def load(self, payload):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "case.mid"
            path.write_bytes(payload)
            return midi.parse_midi(path)

    def test_tempo_change_multitrack_and_sustain(self):
        tempo = track([(0, b"\xff\x51\x03\x07\xa1\x20")])  # 500000 us/qn
        notes = track([
            (0, b"\xb0\x40\x7f"),
            (0, b"\x90\x3c\x64"),
            (240, b"\x80\x3c\x00"),
            (240, b"\xff\x51\x03\x03\xd0\x90"),  # 250000 us/qn
            (240, b"\x90\x40\x50"),
            (240, b"\x80\x40\x00"),
            (240, b"\xb0\x40\x00"),
        ])
        ppqn, events, _ = self.load(smf([tempo, notes]))
        intervals, pressed, _ = midi.build_notes(events, ppqn)
        c4 = next(item for item in intervals if item[4] == 60)
        e4 = next(item for item in intervals if item[4] == 64)
        self.assertAlmostEqual(c4[0], 0)
        self.assertAlmostEqual(c4[1], 0.875)  # note-off at .25s, sustain releases at .75s
        self.assertAlmostEqual(e4[0], 0.625)  # second tempo applies after tick 480
        self.assertAlmostEqual(e4[1], 0.875)
        self.assertEqual(midi.key_mask_at(pressed, 0.1), 1 << (60 - 21))
        self.assertEqual(midi.key_mask_at(pressed, 0.3), 0)  # sustain affects sound, not key bitmap

    def test_velocity_zero_and_pcm1_packet(self):
        data = smf([track([(0, b"\x90\x45\x40"), (120, b"\x90\x45\x00")])])
        ppqn, events, _ = self.load(data)
        intervals, _, _ = midi.build_notes(events, ppqn)
        self.assertEqual(len(intervals), 1)
        self.assertEqual(intervals[0][4], 69)
        packet = midi.packet(b"\x00\x00\x00\x00", 7, 1 << (69 - 21))
        self.assertEqual(packet[:4], b"PCM1")
        self.assertEqual(struct.unpack_from("<I", packet, 4)[0], 7)
        self.assertEqual(int.from_bytes(packet[16:28], "little"), 1 << (69 - 21))

    def test_same_key_across_tracks_channels_has_one_bitmap_bit(self):
        first = track([
            (0, b"\x90\x6c\x50"),
            (120, b"\x80\x6c\x00"),
            (120, b"\xb0\x7b\x00"),  # CC123 clears channel 0 only
        ])
        second = track([
            (0, b"\x91\x6c\x50"),
            (360, b"\x81\x6c\x00"),
        ])
        ppqn, events, _ = self.load(smf([first, second]))
        _, pressed, _ = midi.build_notes(events, ppqn)
        key108 = 1 << (108 - 21)
        self.assertEqual(midi.key_mask_at(pressed, 0.2), key108)
        still_held = midi.packet(b"\0\0\0\0", 8, midi.key_mask_at(pressed, 0.2))
        self.assertEqual(int.from_bytes(still_held[16:28], "little"), key108)
        self.assertEqual(int.from_bytes(still_held[16:28], "little") >> 88, 0)
        self.assertEqual(midi.key_mask_at(pressed, 0.4), 0)

    def test_all_sound_off_and_reset_controllers_key_semantics(self):
        data = smf([track([
            (0, b"\x90\x3c\x40"),
            (120, b"\xb0\x78\x00"),  # CC120 releases current notes
            (0, b"\x90\x3d\x40"),
            (120, b"\xb0\x79\x00"),  # CC121 resets sustain, not held notes
            (120, b"\xb0\x7b\x00"),  # CC123 releases channel notes
        ])])
        ppqn, events, _ = self.load(data)
        _, pressed, _ = midi.build_notes(events, ppqn)
        self.assertEqual(midi.key_mask_at(pressed, 0.2), 1 << (61 - 21))
        self.assertEqual(midi.key_mask_at(pressed, 0.2) & (1 << (60 - 21)), 0)
        self.assertEqual(midi.key_mask_at(pressed, 0.3), 1 << (61 - 21))
        self.assertEqual(midi.key_mask_at(pressed, 0.4), 0)

    def test_rejects_malformed_variable_length(self):
        malformed = b"MThd\0\0\0\6\0\0\0\1\1\xe0MTrk\0\0\0\5\x80\x80\x80\x80\x80"
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "bad.mid"
            path.write_bytes(malformed)
            with self.assertRaisesRegex(ValueError, "four bytes"):
                midi.parse_midi(path)

    def test_precached_packets_match_stream_and_preserve_frames_keys_and_sequence(self):
        data = smf([track([
            (0, b"\xb0\x40\x7f"),
            (0, b"\x90\x45\x60"),
            (120, b"\x80\x45\x00"),
            (0, b"\x90\x4c\x50"),
            (120, b"\xb0\x40\x00"),
            (120, b"\x80\x4c\x00"),
        ])])
        ppqn, events, _ = self.load(data)
        notes, pressed, duration = midi.build_notes(events, ppqn)
        total = math.ceil(duration * midi.RATE)
        scaled = [(s, e, tr, ch, no, ve) for s, e, tr, ch, no, ve in notes]
        streamed = list(midi.iter_pcm1_packets(scaled, pressed, total, 1.0, 128, 9000))
        cached, _ = midi.precache_decision("on", len(streamed), 128)
        self.assertTrue(cached)
        precached = list(midi.iter_pcm1_packets(scaled, pressed, total, 1.0, 128, 9000))
        self.assertEqual(precached, streamed)
        frame_sum = 0
        masks = []
        for seq, payload in enumerate(precached):
            self.assertEqual(payload[:4], b"PCM1")
            self.assertEqual(struct.unpack_from("<I", payload, 4)[0], seq)
            frames = struct.unpack_from("<H", payload, 12)[0]
            self.assertEqual(len(payload), midi.HEADER.size + frames * 4)
            frame_sum += frames
            masks.append(int.from_bytes(payload[16:28], "little"))
        self.assertEqual(frame_sum, total)
        self.assertIn(1 << (69 - 21), masks)
        self.assertIn(1 << (76 - 21), masks)

    def test_precache_auto_falls_back_and_explicit_over_limit_fails(self):
        use_cache, estimate = midi.precache_decision("auto", 1000, 128, limit=1024)
        self.assertFalse(use_cache)
        self.assertGreater(estimate, 1024)
        with self.assertRaisesRegex(ValueError, "exceeds limit"):
            midi.precache_decision("on", 1000, 128, limit=1024)
        self.assertEqual(
            midi.precache_decision("off", 1, 128, limit=0),
            (False, midi.estimate_precache_bytes(1, 128)),
        )


if __name__ == "__main__":
    unittest.main()


