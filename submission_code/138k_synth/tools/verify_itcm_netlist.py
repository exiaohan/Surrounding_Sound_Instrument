"""Verify actual M1 ITCM DPB initialization in a flat Gowin simulation netlist.

The supported mapping is the current 64 KiB, four-byte-lane, 32 x 16Kx1 DPB
implementation. Unknown mappings fail closed instead of trusting external files.
"""
from pathlib import Path
import argparse
import hashlib
import json
import re


def extract(netlist):
    text = Path(netlist).read_text(encoding='utf-8')
    blocks = list(re.finditer(
        r'^DPB\s+(\S*/u_itcm/mem([0-3])_mem\2_0_([0-7])_s)\s*\((.*?)^\);',
        text, re.M | re.S))
    if len(blocks) != 32:
        raise ValueError(f'Expected 32 ITCM DPB bit planes; found {len(blocks)}. '
                         'Use the flat PNR .vo, or review a changed RAM mapping.')
    params = {}
    for name, key, value in re.findall(r'^defparam\s+(\S+)\s*\.(\w+)=([^;]+);', text, re.M):
        if '/u_itcm/' in name:
            params.setdefault(name, {})[key] = value
    image = bytearray(65536)
    seen = set()
    for block in blocks:
        name, lane, bit, ports = block.groups()
        lane, bit = int(lane), int(bit)
        if (lane, bit) in seen:
            raise ValueError('Duplicate ITCM bit plane')
        seen.add((lane, bit))
        cfg = params[name]
        if cfg.get('BIT_WIDTH_0') != '1' or cfg.get('BIT_WIDTH_1') != '1':
            raise ValueError('Unsupported DPB port width: ' + name)
        # Check the lane/bit identity using the actual core data output.
        output = re.search(r'\.DOB\((.*?)\)\s*\n', ports, re.S)
        if not output or not re.search(r'/ITCMRDATA\s*\[' + str(lane * 8 + bit) + r'\]', output[1]):
            raise ValueError('Unexpected ITCM core data wiring: ' + name)
        for key, value in cfg.items():
            if not key.startswith('INIT_RAM_'):
                continue
            offset = int(key[9:], 16) * 256
            match = re.fullmatch(r"256'h([0-9a-fA-F]+)", value)
            if not match or offset >= 16384:
                raise ValueError('Unsupported initializer: ' + key)
            bits = int(match[1], 16)
            for index in range(256):
                image[4 * (offset + index) + lane] |= ((bits >> index) & 1) << bit
    return bytes(image)


def verify(netlist, firmware, report=None):
    data = Path(firmware).read_bytes()
    if not 0 < len(data) <= 65536:
        raise ValueError('Firmware must fit 64 KiB ITCM')
    actual, expected = extract(netlist), data.ljust(65536, b'\0')
    mismatch = next((i for i, (a, b) in enumerate(zip(actual, expected)) if a != b), None)
    result = dict(netlist=str(Path(netlist).resolve()), firmware=str(Path(firmware).resolve()),
                  firmware_bytes=len(data), match=mismatch is None,
                  firmware_sha256=hashlib.sha256(data).hexdigest(),
                  actual_itcm_sha256=hashlib.sha256(actual).hexdigest(),
                  expected_itcm_sha256=hashlib.sha256(expected).hexdigest(),
                  first_mismatch=mismatch,
                  has_pmod_stat=b'PMOD STAT' in actual,
                  has_three_midi_inputs=b'PMOD1=115200' in actual,
                  has_reverb_preset2_message=b'REVERB: boot preset=2' in actual,
                  has_pmod_raw_echo_prefix=b'[PMOD1]' in actual)
    if report:
        Path(report).write_text(json.dumps(result, indent=2) + '\n', encoding='utf-8')
    if mismatch is not None:
        raise ValueError(f'Embedded ITCM differs from firmware at byte 0x{mismatch:04x}')
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('netlist', type=Path)
    parser.add_argument('firmware', type=Path)
    parser.add_argument('--report', type=Path)
    args = parser.parse_args()
    print(json.dumps(verify(args.netlist, args.firmware, args.report), indent=2))
