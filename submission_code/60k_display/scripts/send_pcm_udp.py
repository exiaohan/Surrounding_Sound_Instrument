"""Send stereo S16LE PCM to the Ethernet HDMI analyzer at44100 Hz."""
import argparse
import json
import math
from pathlib import Path
import queue
import socket
import struct
import sys
import threading
import wave

RATE = 44100
HEADER = struct.Struct("<4sIIHH12sI")
# Bounded read-ahead between the source reader and the paced send loop:
# 256 datagrams of 128 frames is ~0.74 s of file/tone data. Live stdin only
# fills it as fast as data arrives, so it never adds playback latency.
PREFETCH_PACKETS = 256
_END = object()

try:
    from realtime_pacer import RealtimePacer
except ImportError:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from realtime_pacer import RealtimePacer


def make_packet(samples, sequence, keys=None):
    if len(samples) % 4 or not 4 <= len(samples) <= 248 * 4:
        raise ValueError("PCM payload must contain1..248 stereo S16LE frames")
    mask = 0
    if keys is not None:
        for note in keys:
            if not 21 <= note <= 108:
                raise ValueError("keyboard MIDI note must be21..108")
            mask |= 1 << (note - 21)
    return HEADER.pack(b"PCM1", sequence & 0xFFFFFFFF, RATE, len(samples) // 4,
                       int(keys is not None), mask.to_bytes(12, "little"), 0) + samples


def tone_frames(first, count, frequency, right_frequency, amplitude):
    data = bytearray()
    for i in range(first, first + count):
        left = round(amplitude * math.sin(2 * math.pi * frequency * i / RATE))
        right = round(amplitude * math.sin(2 * math.pi * right_frequency * i / RATE + math.pi / 4))
        data.extend(struct.pack("<hh", left, right))
    return bytes(data)


def read_chunks(wav, stdin, frames, duration, tone, right_tone, amplitude):
    """Yield raw stereo S16LE chunks of at most `frames` frames."""
    generated = 0
    total = round(duration * RATE)
    while True:
        if wav:
            raw = wav.readframes(frames)
            if wav.getnchannels() == 1:
                raw = b"".join(raw[n:n + 2] * 2 for n in range(0, len(raw), 2))
        elif stdin:
            raw = sys.stdin.buffer.read(frames * 4)
        else:
            count = min(frames, total - generated)
            raw = tone_frames(generated, max(0, count), tone, right_tone, amplitude)
        if not raw:
            return
        if len(raw) % 4:
            raise ValueError("input ends with an incomplete stereo frame")
        generated += len(raw) // 4
        yield raw


def start_prefetch(chunks, depth=PREFETCH_PACKETS):
    """Run the source reader on a daemon thread; return its bounded queue.

    File reads, mono-to-stereo conversion and tone synthesis then run off the
    1 ms pacing loop. Exceptions are forwarded and re-raised by the consumer.
    """
    buffer = queue.Queue(maxsize=depth)

    def worker():
        try:
            for raw in chunks:
                buffer.put(raw)
        except BaseException as exc:  # forwarded to the send loop
            buffer.put(exc)
        else:
            buffer.put(_END)

    threading.Thread(target=worker, name="pcm-prefetch", daemon=True).start()
    return buffer


def main():
    p = argparse.ArgumentParser(description=__doc__)
    source = p.add_mutually_exclusive_group(required=True)
    source.add_argument("--wav", type=Path, help="44100 Hz16-bit mono/stereo WAV")
    source.add_argument("--tone", type=float, help="test sine frequency in Hz")
    source.add_argument("--stdin", action="store_true", help="stream44100 Hz stereo S16LE from stdin")
    p.add_argument("--right-tone", type=float, help="right-channel test frequency; defaults to --tone")
    p.add_argument("--ip", default="192.168.1.60")
    p.add_argument("--port", type=int, default=5004)
    p.add_argument("--bind-ip")
    p.add_argument("--npcap-adapter", help="optional Npcap adapter selector for direct board testing")
    p.add_argument("--source-mac", help="actual PC adapter MAC, required with --npcap-adapter")
    p.add_argument("--frames", type=int, default=128, help="frames/datagram,1..248")
    p.add_argument("--duration", type=float, default=10, help="tone duration in seconds")
    p.add_argument("--amplitude", type=int, default=12000)
    p.add_argument("--keys", help="optional keyboard notes, e.g.60,64,67; empty clears keys")
    args = p.parse_args()
    if not 1 <= args.frames <= 248 or not 1 <= args.port <= 65535:
        p.error("frames must be1..248 and port1..65535")
    if not 0 <= args.amplitude <= 32767 or args.duration <= 0:
        p.error("amplitude must be0..32767 and duration positive")
    if args.tone is not None and not 0 < args.tone < RATE / 2:
        p.error("tone must be between0 and22050 Hz")
    if args.right_tone is not None and not 0 < args.right_tone < RATE / 2:
        p.error("right-tone must be between0 and22050 Hz")
    try:
        keys = None if args.keys is None else [int(x) for x in args.keys.split(",") if x]
        make_packet(b"\0" * 4, 0, keys)
    except ValueError as exc:
        p.error(str(exc))
    wav = wave.open(str(args.wav), "rb") if args.wav else None
    if wav and (wav.getframerate() != RATE or wav.getsampwidth() != 2 or
                wav.getnchannels() not in (1, 2) or wav.getcomptype() != "NONE"):
        wav.close()
        p.error("WAV must be uncompressed44100 Hz16-bit mono/stereo")
    if args.npcap_adapter and (not args.bind_ip or not args.source_mac):
        p.error("Npcap mode requires --bind-ip and --source-mac for the selected adapter")
    sent = 0
    packets = 0
    try:
        if args.npcap_adapter:
            from npcap_udp import NpcapUDP
            transport = NpcapUDP(args.npcap_adapter, args.source_mac, args.bind_ip,
                                  args.ip, port=args.port)
        else:
            transport = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            if args.bind_ip:
                transport.bind((args.bind_ip, 0))
            transport.connect((args.ip, args.port))
        source = start_prefetch(read_chunks(
            wav, args.stdin, args.frames, args.duration, args.tone,
            args.right_tone or args.tone, args.amplitude))
        with transport as sock, RealtimePacer(RATE, args.frames) as pacer:
            while True:
                raw = source.get()
                if raw is _END:
                    break
                if isinstance(raw, BaseException):
                    raise raw
                pacer.wait(sent)
                sock.send(make_packet(raw, packets, keys))
                pacer.record_sent()
                sent += len(raw) // 4
                packets += 1
    except KeyboardInterrupt:
        pass
    finally:
        if wav:
            wav.close()
    print(f"Sent{sent} stereo frames in{packets} UDP packets to{args.ip}:{args.port}")
    if packets:
        print("Pacing " + json.dumps(pacer.summary(), separators=(",", ":")))


if __name__ == "__main__":
    main()
