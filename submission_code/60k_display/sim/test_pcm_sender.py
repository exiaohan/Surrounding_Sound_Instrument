"""Check the actual command-line sender on loopback, without FPGA hardware."""
import socket
import struct
import subprocess
import sys
import unittest
from pathlib import Path


class SenderLoopback(unittest.TestCase):
    def test_stereo_tone_packets(self):
        sender = Path(__file__).resolve().parents[1] / "scripts/send_pcm_udp.py"
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as receiver:
            receiver.bind(("127.0.0.1", 0))
            receiver.settimeout(5)
            process = subprocess.Popen(
                [sys.executable, str(sender), "--ip", "127.0.0.1", "--port",
                 str(receiver.getsockname()[1]), "--tone", "440", "--right-tone",
                 "220", "--duration", "0.02", "--keys", "21,108"],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            try:
                samples = []
                counts = []
                for sequence in range(7):
                    packet, _ = receiver.recvfrom(2048)
                    magic, seq, rate, count, flags, keys, reserved = struct.unpack(
                        "<4sIIHH12sI", packet[:32])
                    self.assertEqual((magic, seq, rate, flags, reserved),
                                     (b"PCM1", sequence, 44100, 1, 0))
                    self.assertEqual(int.from_bytes(keys, "little"), 1 | (1 << 87))
                    self.assertEqual(len(packet), 32 + count * 4)
                    counts.append(count)
                    samples.extend(struct.iter_unpack("<hh", packet[32:]))
                stdout, stderr = process.communicate(timeout=5)
                self.assertEqual(process.returncode, 0, stderr)
                self.assertIn("Sent882 stereo frames in7 UDP packets", stdout)
                self.assertEqual(counts, [128] * 6 + [114])
                self.assertEqual(samples[0], (0, 8485))
                self.assertLess(min(left for left, _ in samples), 0)
                self.assertGreater(max(left for left, _ in samples), 0)
                self.assertLess(min(right for _, right in samples), 0)
                self.assertGreater(max(right for _, right in samples), 0)
                self.assertTrue(any(left != right for left, right in samples))
            finally:
                if process.poll() is None:
                    process.kill()
                    process.communicate()

    def test_mono_wav_prefetch_packets(self):
        import tempfile
        import wave
        sender = Path(__file__).resolve().parents[1] / "scripts/send_pcm_udp.py"
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "mono.wav"
            with wave.open(str(path), "wb") as wav:
                wav.setnchannels(1); wav.setsampwidth(2); wav.setframerate(44100)
                wav.writeframes(b"".join(struct.pack("<h", n * 7 - 1000) for n in range(300)))
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as receiver:
                receiver.bind(("127.0.0.1", 0))
                receiver.settimeout(5)
                process = subprocess.Popen(
                    [sys.executable, str(sender), "--ip", "127.0.0.1", "--port",
                     str(receiver.getsockname()[1]), "--wav", str(path)],
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                try:
                    samples, counts = [], []
                    for sequence in range(3):
                        packet, _ = receiver.recvfrom(2048)
                        _, seq, _, count, flags, _, _ = struct.unpack("<4sIIHH12sI", packet[:32])
                        self.assertEqual((seq, flags), (sequence, 0))
                        counts.append(count)
                        samples.extend(struct.iter_unpack("<hh", packet[32:]))
                    stdout, stderr = process.communicate(timeout=5)
                    self.assertEqual(process.returncode, 0, stderr)
                    self.assertEqual(counts, [128, 128, 44])
                    self.assertEqual(samples, [(n * 7 - 1000,) * 2 for n in range(300)])
                    self.assertIn("Sent300 stereo frames in3 UDP packets", stdout)
                finally:
                    if process.poll() is None:
                        process.kill()
                        process.communicate()


if __name__ == "__main__":
    unittest.main()
