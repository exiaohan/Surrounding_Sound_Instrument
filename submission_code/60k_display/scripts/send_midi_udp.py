"""Render a Standard MIDI file to lightweight stereo PCM and send PCM1 UDP."""
import argparse
from collections import defaultdict
from dataclasses import dataclass
import json
import math
from pathlib import Path
import socket
import struct
import sys

try:
    import numpy as np
except ImportError:
    np = None

RATE = 44100
FRAMES_PER_PACKET = 128
HEADER = struct.Struct("<4sIIHH12sI")
PRECACHE_LIMIT_BYTES = 128 * 1024 * 1024
try:
    from realtime_pacer import RealtimePacer
except ImportError:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from realtime_pacer import RealtimePacer
try:
    from send_pcm_udp import make_packet as make_pcm1_packet
except ImportError:
    make_pcm1_packet = None


@dataclass
class Event:
    tick: int
    track: int
    order: int
    kind: str
    channel: int = 0
    a: int = 0
    b: int = 0


def _vlq(data, pos, end):
    value = 0
    for _ in range(4):
        if pos >= end:
            raise ValueError("truncated variable-length quantity")
        byte = data[pos]
        pos += 1
        value = (value << 7) | (byte & 0x7f)
        if not byte & 0x80:
            return value, pos
    raise ValueError("variable-length quantity exceeds four bytes")


def parse_midi(path):
    data = Path(path).read_bytes()
    if len(data) < 14 or data[:4] != b"MThd":
        raise ValueError("not a Standard MIDI file (missing MThd)")
    header_len = int.from_bytes(data[4:8], "big")
    if header_len < 6 or 8 + header_len > len(data):
        raise ValueError("invalid MIDI header length")
    fmt, track_count, division = struct.unpack_from(">HHH", data, 8)
    if fmt not in (0, 1) or not track_count or (fmt == 0 and track_count != 1):
        raise ValueError("only MIDI format 0/1 is supported")
    if division & 0x8000 or division == 0:
        raise ValueError("SMPTE or zero MIDI time division is unsupported")
    pos = 8 + header_len
    events = []
    track_names = []
    for track in range(track_count):
        if pos + 8 > len(data) or data[pos:pos + 4] != b"MTrk":
            raise ValueError(f"missing MIDI track chunk {track}")
        size = int.from_bytes(data[pos + 4:pos + 8], "big")
        pos += 8
        end = pos + size
        if end > len(data):
            raise ValueError(f"truncated MIDI track {track}")
        tick, running, order = 0, None, 0
        while pos < end:
            delta, pos = _vlq(data, pos, end)
            tick += delta
            if pos >= end:
                raise ValueError(f"truncated event in MIDI track {track}")
            status = data[pos]
            if status & 0x80:
                pos += 1
                if status < 0xf0:
                    running = status
            elif running is not None:
                status = running
            else:
                raise ValueError(f"running status without channel status in track {track}")
            if status == 0xff:
                if pos >= end:
                    raise ValueError("truncated meta event")
                meta_type = data[pos]
                pos += 1
                length, pos = _vlq(data, pos, end)
                if pos + length > end:
                    raise ValueError("truncated meta payload")
                payload = data[pos:pos + length]
                pos += length
                if meta_type == 0x51 and length == 3:
                    tempo = int.from_bytes(payload, "big")
                    if tempo:
                        events.append(Event(tick, track, order, "tempo", a=tempo))
                elif meta_type == 0x03:
                    track_names.append((track, payload.decode("ascii", "backslashreplace")))
                elif meta_type == 0x2f:
                    break
                order += 1
                continue
            if status in (0xf0, 0xf7):
                length, pos = _vlq(data, pos, end)
                if pos + length > end:
                    raise ValueError("truncated system-exclusive payload")
                pos += length
                running = None
                continue
            if status >= 0xf0:
                raise ValueError(f"unsupported system event 0x{status:02x}")
            command, channel = status & 0xf0, status & 0x0f
            count = 1 if command in (0xc0, 0xd0) else 2
            if pos + count > end:
                raise ValueError("truncated channel event")
            a = data[pos]
            b = data[pos + 1] if count == 2 else 0
            pos += count
            if a > 127 or b > 127:
                raise ValueError("MIDI data byte has status bit set")
            if command == 0x90 and b:
                kind = "on"
            elif command == 0x80 or (command == 0x90 and b == 0):
                kind = "off"
            elif command == 0xb0:
                kind = "cc"
            else:
                kind = "other"
            if kind != "other":
                events.append(Event(tick, track, order, kind, channel, a, b))
            order += 1
        pos = end
    if pos != len(data) and any(data[pos:]):
        raise ValueError("unexpected trailing data after MIDI tracks")
    events.sort(key=lambda e: (e.tick, e.track, e.order))
    return division, events, track_names


def _times(events, ppqn):
    tempo = 500000
    previous_tick = 0
    seconds = 0.0
    result = []
    for e in events:
        seconds += (e.tick - previous_tick) * tempo / (ppqn * 1_000_000)
        previous_tick = e.tick
        result.append((seconds, e))
        if e.kind == "tempo":
            tempo = e.a
    return result


def build_notes(events, ppqn):
    timeline = _times(events, ppqn)
    held = defaultdict(list)
    sustain = defaultdict(bool)
    deferred = defaultdict(list)
    sounding = []
    pressed = []

    def close_note(token, at):
        start, track, channel, note, velocity = token
        if at > start:
            sounding.append((start, at, track, channel, note, velocity))

    for sec, e in timeline:
        if e.kind == "on":
            token = (sec, e.track, e.channel, e.a, e.b)
            held[(e.channel, e.a)].append(token)
            pressed.append((sec, e, True))
        elif e.kind == "off":
            key = (e.channel, e.a)
            if held[key]:
                token = held[key].pop(0)
                if sustain[e.channel]:
                    deferred[e.channel].append(token)
                else:
                    close_note(token, sec)
            pressed.append((sec, e, False))
        elif e.kind == "cc" and e.a == 64:
            ck = e.channel
            down = e.b >= 64
            if sustain[ck] and not down:
                for token in deferred[ck]:
                    close_note(token, sec)
                deferred[ck].clear()
            sustain[ck] = down
        elif e.kind == "cc" and e.a == 123:
            ck = e.channel
            for key in [k for k in held if k[0] == ck]:
                while held[key]:
                    token = held[key].pop(0)
                    if sustain[ck]:
                        deferred[ck].append(token)
                    else:
                        close_note(token, sec)
            pressed.append((sec, e, False))
        elif e.kind == "cc" and e.a in (120, 121):
            ck = e.channel
            if e.a == 120:
                for key in [k for k in held if k[0] == ck]:
                    while held[key]:
                        close_note(held[key].pop(0), sec)
                for token in deferred.pop(ck, []):
                    close_note(token, sec)
                sustain[ck] = False
                pressed.append((sec, e, False))
            else:
                if sustain[ck]:
                    for token in deferred[ck]:
                        close_note(token, sec)
                    deferred[ck].clear()
                sustain[ck] = False
    end_time = max((sec for sec, _ in timeline), default=0.0)
    for key, queue in held.items():
        for token in queue:
            close_note(token, end_time)
    for queue in deferred.values():
        for token in queue:
            close_note(token, end_time)
    return sounding, pressed, end_time


def key_mask_at(pressed, seconds):
    down = defaultdict(int)
    for sec, e, is_on in pressed:
        if sec > seconds:
            break
        k = (e.channel, e.a)
        if is_on:
            down[k] += 1
        elif e.kind == "off":
            down[k] = max(0, down[k] - 1)
        elif e.kind == "cc" and e.a in (120, 123):
            down = defaultdict(int, {k: value for k, value in down.items()
                                     if k[0] != e.channel})
    mask = 0
    for (_, note), count in down.items():
        if count and 21 <= note <= 108:
            mask |= 1 << (note - 21)
    return mask


def packet(pcm, seq, mask):
    if make_pcm1_packet is not None:
        keys = [note for note in range(21, 109) if mask & (1 << (note - 21))]
        return make_pcm1_packet(pcm, seq, keys)
    return HEADER.pack(b"PCM1", seq & 0xffffffff, RATE, len(pcm) // 4,
                       1, mask.to_bytes(12, "little"), 0) + pcm


def render_chunk(notes, first, count, amplitude):
    if np is not None:
        times = (first + np.arange(count, dtype=np.float64)) / RATE
        left = np.zeros(count, dtype=np.float64)
        right = np.zeros(count, dtype=np.float64)
        for start, end, track, channel, note, velocity in notes:
            age = times - start
            active = (age >= 0.0) & (times < end)
            if not np.any(active):
                continue
            env = np.minimum(1.0, np.maximum(0.0, age / 0.008))
            env *= np.minimum(1.0, np.maximum(0.0, (end - times) / 0.035))
            freq = 440.0 * (2.0 ** ((note - 69) / 12.0))
            phase = 2 * math.pi * freq * times
            signal = (np.sin(phase) + 0.22 * np.sin(2 * phase) +
                      0.08 * np.sin(3 * phase)) * env * (velocity / 127.0)
            pan = ((track % 5) - 2) * 0.12
            left += signal * (1.0 - max(0.0, pan))
            right += signal * (1.0 + min(0.0, pan))
        scale = amplitude / 5.0
        stereo = np.column_stack((left * scale, right * scale))
        return np.clip(np.rint(stereo), -32768, 32767).astype("<i2").tobytes()
    out = bytearray(count * 4)
    for i in range(count):
        t = (first + i) / RATE
        left = right = 0.0
        for start, end, track, channel, note, velocity in notes:
            age = t - start
            if age < 0 or t >= end:
                continue
            # Small CPU-only additive tone with a quick attack/release and fixed pan.
            release = min(1.0, max(0.0, (end - t) / 0.035))
            env = min(1.0, age / 0.008) * release
            freq = 440.0 * (2.0 ** ((note - 69) / 12.0))
            phase = 2 * math.pi * freq * t
            value = (math.sin(phase) + 0.22 * math.sin(2 * phase) +
                     0.08 * math.sin(3 * phase)) * env * (velocity / 127.0)
            pan = ((track % 5) - 2) * 0.12
            left += value * (1.0 - max(0.0, pan))
            right += value * (1.0 + min(0.0, pan))
        scale = amplitude / 32767.0 / 5.0
        l = max(-32768, min(32767, round(left * scale * 32767)))
        r = max(-32768, min(32767, round(right * scale * 32767)))
        struct.pack_into("<hh", out, i * 4, l, r)
    return bytes(out)


def iter_pcm1_packets(scaled_notes, pressed, total, speed, frames, amplitude):
    """Yield PCM1 datagrams in playback order, with the original MIDI timing semantics."""
    note_starts = [item[0] for item in scaled_notes]
    note_cursor = key_cursor = sent = seq = 0
    active_notes = []
    down_keys = defaultdict(int)
    while sent < total:
        n = min(frames, total - sent)
        t0 = sent / RATE
        t1 = (sent + n) / RATE
        while note_cursor < len(scaled_notes) and note_starts[note_cursor] < t1:
            active_notes.append(scaled_notes[note_cursor])
            note_cursor += 1
        active_notes = [item for item in active_notes if item[1] > t0]
        original_t = t0 * speed
        while key_cursor < len(pressed) and pressed[key_cursor][0] <= original_t:
            _, event, is_on = pressed[key_cursor]
            key = (event.channel, event.a)
            if is_on:
                down_keys[key] += 1
            elif event.kind == "off":
                down_keys[key] = max(0, down_keys[key] - 1)
            elif event.kind == "cc" and event.a in (120, 123):
                down_keys = defaultdict(int, {item: value for item, value in down_keys.items()
                                              if item[0] != event.channel})
            key_cursor += 1
        mask = 0
        for (_, note), count in down_keys.items():
            if count and 21 <= note <= 108:
                mask |= 1 << (note - 21)
        yield packet(render_chunk(active_notes, sent, n, amplitude), seq, mask)
        sent += n
        seq += 1


def estimate_precache_bytes(packet_count, frames):
    # Include conservative bytes/list/object overhead, not only Ethernet payloads.
    return packet_count * (HEADER.size + frames * 4 + 112)


def precache_decision(mode, packet_count, frames, limit=PRECACHE_LIMIT_BYTES):
    estimate = estimate_precache_bytes(packet_count, frames)
    if mode not in ("auto", "on", "off"):
        raise ValueError("precache mode must be auto, on, or off")
    if mode == "on" and estimate > limit:
        raise ValueError(f"estimated precache size {estimate} exceeds limit {limit}")
    return mode == "on" or (mode == "auto" and estimate <= limit), estimate


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("midi", type=Path)
    p.add_argument("--ip", default="192.168.1.60")
    p.add_argument("--port", type=int, default=5004)
    p.add_argument("--bind-ip", help="optional source IP for normal UDP; Npcap mode uses --source-mac")
    p.add_argument("--npcap-adapter", help="send raw Ethernet frames through the uniquely matching Npcap adapter")
    p.add_argument("--source-mac", help="source Ethernet MAC required with --npcap-adapter")
    p.add_argument("--target-mac", default="02:00:00:00:00:60", help="board Ethernet MAC for Npcap mode")
    p.add_argument("--frames", type=int, default=FRAMES_PER_PACKET)
    p.add_argument("--speed", type=float, default=1.0, help="playback speed multiplier")
    p.add_argument("--duration", type=float, help="send only the first N seconds")
    p.add_argument("--amplitude", type=int, default=10000)
    p.add_argument("--dry-run", action="store_true", help="parse and summarize without sending")
    p.add_argument("--summary", action="store_true", help="print event and note statistics")
    p.add_argument("--precache", choices=("auto", "on", "off"), default="auto",
                   help="pre-render PCM1 packets before sending when within the 128 MiB estimate (default: auto)")
    a = p.parse_args()
    if not 1 <= a.frames <= 248 or not 1 <= a.port <= 65535:
        p.error("frames must be 1..248 and port 1..65535")
    if not 0.1 <= a.speed <= 4 or not 0 <= a.amplitude <= 32767:
        p.error("speed must be 0.1..4 and amplitude 0..32767")
    if bool(a.npcap_adapter) != bool(a.source_mac):
        p.error("--npcap-adapter and --source-mac must be provided together")
    try:
        ppqn, events, names = parse_midi(a.midi)
        notes, pressed, duration = build_notes(events, ppqn)
    except (OSError, ValueError) as exc:
        p.error(str(exc))
    duration /= a.speed
    if a.duration is not None:
        if a.duration <= 0:
            p.error("duration must be positive")
        duration = min(duration, a.duration)
    used = sorted({n[4] for n in notes})
    print(f"MIDI: {a.midi} | PPQN {ppqn} | tracks {len(set(e.track for e in events)) or len(names)}")
    print(f"Notes {len(notes)} | key range {min(used) if used else '-'}..{max(used) if used else '-'} | playback {duration:.2f}s | speed {a.speed:g}x")
    if a.summary:
        print("Track names: " + (", ".join(f"{i}:{n}" for i, n in names) or "(unnamed)"))
        print(f"Note-on events {sum(e.kind == 'on' for e in events)} | note-off events {sum(e.kind == 'off' for e in events)} | sustain events {sum(e.kind == 'cc' and e.a == 64 for e in events)}")
        print(f"Distinct notes {len(used)} | outside 88-key display {sum(not 21 <= n <= 108 for n in used)}")
    if a.dry_run:
        return
    total = math.ceil(duration * RATE)
    scaled_notes = sorted(
        [(s / a.speed, e / a.speed, tr, ch, no, ve) for s, e, tr, ch, no, ve in notes
         if s / a.speed < duration], key=lambda item: item[0])
    packet_count = (total + a.frames - 1) // a.frames
    try:
        use_precache, cache_estimate = precache_decision(a.precache, packet_count, a.frames)
    except ValueError as exc:
        p.error(str(exc))
    packet_source = iter_pcm1_packets(scaled_notes, pressed, total, a.speed,
                                      a.frames, a.amplitude)
    if use_precache:
        print(f"PCM precache: rendering {packet_count} packets before opening network "
              f"(estimated {cache_estimate / (1024 * 1024):.1f} MiB)")
        packet_source = list(packet_source)
        print(f"PCM precache ready: {len(packet_source)} packets")
    elif a.precache == "auto":
        print(f"PCM precache: skipped ({cache_estimate / (1024 * 1024):.1f} MiB estimate exceeds 128 MiB); streaming")
    else:
        print("PCM precache: disabled; streaming synthesis")
    try:
        if a.npcap_adapter:
            try:
                from npcap_udp import NpcapUDP
                transport = NpcapUDP(a.npcap_adapter, a.source_mac, a.bind_ip,
                                     a.ip, a.target_mac, a.port)
            except (ImportError, OSError, ValueError) as exc:
                p.error(f"Npcap setup failed: {exc}")
        else:
            transport = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            if a.bind_ip:
                transport.bind((a.bind_ip, 0))
            transport.connect((a.ip, a.port))
        with transport as sock, RealtimePacer(RATE, a.frames) as pacer:
            sent = seq = 0
            for payload in packet_source:
                n = min(a.frames, total - sent)
                pacer.wait(sent)
                sock.send(payload)
                pacer.record_sent()
                sent += n
                seq += 1
    except KeyboardInterrupt:
        pass
    except OSError as exc:
        p.error(f"UDP send failed: {exc}")
    route = f"Npcap {a.npcap_adapter} / {a.source_mac}" if a.npcap_adapter else (a.bind_ip or "system route")
    print(f"Sent {sent} stereo PCM frames in {seq} UDP packets to {a.ip}:{a.port} via {route}")
    if seq:
        print("Pacing " + json.dumps(pacer.summary(), separators=(",", ":")))


if __name__ == "__main__":
    main()
