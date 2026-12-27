"""Update ITCM lanes AND regenerate the protected M1 netlist.

External lane files alone do not change an already synthesized M1 IP.
"""
from pathlib import Path
import hashlib

ROOT = Path(__file__).resolve().parents[1]


def embed():
    binary = ROOT / 'mcu/project/apb_sd_host/mdk_v5/Objects/tang_sd_fat32.bin'
    data = binary.read_bytes()
    if not 0 < len(data) <= 65536:
        raise ValueError('Firmware must fit in the 64KiB ITCM')
    image = data.ljust(65536, b'\0')
    folder = ROOT / 'fpga/src/itcm'
    for lane in range(4):
        (folder / f'itcm{lane}').write_text(
            ''.join(f'{byte:02x}\n' for byte in image[lane::4]), encoding='ascii')
    lanes = [bytes.fromhex((folder / f'itcm{i}').read_text()) for i in range(4)]
    assert image == bytes(lanes[i % 4][i // 4] for i in range(65536))
    print(f'ITCM lanes prepared: {len(data)} bytes, SHA256 {hashlib.sha256(data).hexdigest()}')
    from regenerate_m1 import regenerate
    receipt = regenerate(ROOT)
    print('M1 IP regenerated: ' + receipt['netlist_sha256'])
    print('Final PNR .vo must pass tools/verify_itcm_netlist.py before delivery.')


if __name__ == '__main__':
    embed()
