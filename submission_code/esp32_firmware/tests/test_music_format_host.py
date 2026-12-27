import ctypes
import os
import pathlib
import shutil
import struct
import subprocess


ROOT = pathlib.Path(__file__).resolve().parents[1]
STUBS = ROOT / "tests" / "stubs"


def resolve_gcc() -> pathlib.Path:
    """HOST_GCC/GCC may point at gcc.exe; otherwise use the first gcc on PATH."""
    for name in ("HOST_GCC", "GCC"):
        value = os.environ.get(name)
        if not value:
            continue
        candidate = pathlib.Path(value)
        if candidate.is_file():
            return candidate
        located = shutil.which(value)
        if located:
            return pathlib.Path(located)
        raise SystemExit(f"{name} points to '{value}', but no gcc executable was found there")
    located = shutil.which("gcc")
    if not located:
        raise SystemExit("gcc not found: set HOST_GCC to the MinGW gcc.exe or add gcc to PATH")
    return pathlib.Path(located)


GCC = resolve_gcc()
GCC_BIN = GCC.parent
OK = 0
INVALID_ARG = 0x102
INVALID_SIZE = 0x103
INVALID_RESPONSE = 0x104
MAX_SIZE = 2097152
MAX_DURATION_US = 6 * 60 * 60 * 1_000_000


class View(ctypes.Structure):
    _fields_ = [("container", ctypes.POINTER(ctypes.c_uint8)),
                ("size", ctypes.c_size_t),
                ("event_count", ctypes.c_uint32),
                ("duration_us", ctypes.c_uint64),
                ("extended_midi", ctypes.c_bool)]


class Event(ctypes.Structure):
    _fields_ = [("time_us", ctypes.c_uint64),
                ("length", ctypes.c_uint32),
                ("message", ctypes.POINTER(ctypes.c_uint8))]


def build_dll(output: pathlib.Path) -> None:
    common = [str(GCC), "-std=c11", "-ffreestanding", "-fno-builtin", "-c"]
    objects = []
    for source in (ROOT / "main" / "music_format.c",
                   ROOT / "tests" / "host_shims.c"):
        obj = output.with_name(source.stem + ".obj")
        subprocess.run(common + [str(source), "-I", str(STUBS), "-I",
                                 str(ROOT / "main"), "-o", str(obj)], check=True)
        objects.append(obj)
    subprocess.run([str(GCC), "-shared", "-Wl,--export-all-symbols",
                    "-o", str(output)] + [str(obj) for obj in objects],
                   check=True)


def container(events, duration, *, version=2, header_size=24, reserved=0):
    header = bytearray(struct.pack("<4sHHIQI", b"FPM2", version, header_size,
                                   len(events), duration, reserved))
    return bytes(header) + b"".join(events)


def event(time_us, status, data1=0, data2=0, length=None, padding=None):
    if length is None:
        length = 2 if status & 0xE0 == 0xC0 else 3
    if padding is None:
        padding = 0 if length == 2 else data2
    return struct.pack("<QBBBB", time_us, length, status, data1, padding)


def extended_container(events, duration):
    index_size = 16 * len(events)
    data_start = 24 + index_size
    index = bytearray()
    payload = bytearray()
    for timestamp, message in events:
        index += struct.pack("<QII", timestamp, data_start + len(payload), len(message))
        payload += message
    return struct.pack("<4sHHIQI", b"FPM3", 3, 24, len(events), duration, 0) + index + payload


def main() -> None:
    assert GCC.is_file(), f"GCC not found: {GCC}"
    os.add_dll_directory(str(GCC_BIN))
    build_dir = ROOT / "build" / "host-tests"
    build_dir.mkdir(parents=True, exist_ok=True)
    dll_path = build_dir / "music_format_test.dll"
    build_dll(dll_path)
    dll = ctypes.CDLL(str(dll_path))
    validate = dll.music_format_validate
    validate.argtypes = [ctypes.POINTER(ctypes.c_uint8), ctypes.c_size_t,
                         ctypes.POINTER(View)]
    validate.restype = ctypes.c_int
    get_event = dll.music_format_get_event
    get_event.argtypes = [ctypes.POINTER(View), ctypes.c_uint32,
                          ctypes.POINTER(Event)]
    get_event.restype = ctypes.c_int

    def check(blob, expected=OK, label="case"):
        data = (ctypes.c_uint8 * len(blob)).from_buffer_copy(blob)
        view = View()
        actual = validate(data, len(blob), ctypes.byref(view))
        assert actual == expected, f"{label}: expected {expected:#x}, got {actual:#x}"
        return data, view

    # Valid LE container with a timestamp above 32 bits; inspect the actual
    # event accessor rather than reconstructing parser behavior in Python.
    t_hi = 5_000_000_123
    events = [event(t_hi, 0xC2, 7), event(t_hi + 1, 0x90, 60, 100),
              event(t_hi + 2, 0x80, 60, 0)]
    blob = container(events, t_hi + 2)
    data, view = check(blob, label="valid high-64-bit LE timestamps")
    assert view.event_count == 3 and view.duration_us == t_hi + 2
    out = Event()
    assert get_event(ctypes.byref(view), 1, ctypes.byref(out)) == OK
    assert out.time_us == t_hi + 1 and ctypes.string_at(out.message, out.length) == bytes([0x90, 60, 100])
    assert out.length == 3
    assert get_event(ctypes.byref(view), 3, ctypes.byref(out)) == INVALID_ARG

    valid_empty = container([], MAX_DURATION_US)
    check(valid_empty, label="empty six-hour container")
    check(blob[:-1], INVALID_SIZE, "truncated event record")
    check(blob + b"\0", INVALID_SIZE, "trailing byte")
    check(container(events, MAX_DURATION_US + 1), INVALID_SIZE, "duration cap")
    check(container([event(4, 0x90, 60, 1)], 3), INVALID_RESPONSE,
          "event beyond duration")
    check(container([event(2, 0x90, 60, 1), event(1, 0x80, 60, 0)], 3),
          INVALID_RESPONSE, "descending timestamps")
    check(container(events, t_hi + 2, version=3), INVALID_RESPONSE, "version")
    check(container(events, t_hi + 2, header_size=23), INVALID_RESPONSE, "header size")
    check(container(events, t_hi + 2, reserved=1), INVALID_RESPONSE, "reserved field")
    malformed_count = bytearray(container(events, t_hi + 2))
    struct.pack_into("<I", malformed_count, 8, 2)
    check(malformed_count, INVALID_SIZE, "event count mismatch")
    check(b"FPM2" + b"\0" * (MAX_SIZE - 3), INVALID_ARG,
          "oversized container")
    check(container([event(0, 0xF0, 1, 2)], 1), INVALID_RESPONSE, "system status")
    check(container([event(0, 0x90, 0x80, 1)], 1), INVALID_RESPONSE,
          "high-bit data1")
    check(container([event(0, 0x90, 1, 0x80)], 1), INVALID_RESPONSE,
          "high-bit data2")
    check(container([event(0, 0x90, 1, 2, length=2)], 1), INVALID_RESPONSE,
          "wrong MIDI message length")
    check(container([event(0, 0xC0, 5, 0, padding=1)], 1), INVALID_RESPONSE,
          "nonzero 2-byte padding")

    # FPM3 carries arbitrary raw MIDI bytes through an indexed event table.
    sysex = bytes([0xF0]) + bytes(i & 0x7F for i in range(255)) + bytes([0xF7])
    raw_blob = extended_container([(100, sysex), (100, bytes([0xF8])),
                                   (200, bytes([0xF2, 1, 2]))], 200)
    raw_data, raw_view = check(raw_blob, label="FPM3 long SysEx/system messages")
    assert raw_view.event_count == 3 and raw_view.extended_midi
    raw_event = Event()
    assert get_event(ctypes.byref(raw_view), 0, ctypes.byref(raw_event)) == OK
    assert raw_event.time_us == 100 and raw_event.length == len(sysex)
    assert ctypes.string_at(raw_event.message, raw_event.length) == sysex
    assert get_event(ctypes.byref(raw_view), 1, ctypes.byref(raw_event)) == OK
    assert raw_event.length == 1 and ctypes.string_at(raw_event.message, 1) == bytes([0xF8])
    assert get_event(ctypes.byref(raw_view), 2, ctypes.byref(raw_event)) == OK
    assert raw_event.length == 3 and ctypes.string_at(raw_event.message, 3) == bytes([0xF2, 1, 2])
    corrupt = bytearray(raw_blob)
    struct.pack_into("<I", corrupt, 24 + 8, 24)  # overlapping index table
    check(corrupt, INVALID_RESPONSE, "FPM3 offset cannot point into index")
    corrupt = bytearray(raw_blob)
    struct.pack_into("<I", corrupt, 24 + 12, 0xFFFFFFFF)
    check(corrupt, INVALID_RESPONSE, "FPM3 message must stay in bounds")
    corrupt = bytearray(raw_blob + b"\0")
    check(corrupt, INVALID_SIZE, "FPM3 rejects trailing data")
    print("PASS: FPM2 regressions plus FPM3 indexed 257-byte SysEx, system messages and offset bounds; MinGW GCC DLL build succeeded")


if __name__ == "__main__":
    main()
