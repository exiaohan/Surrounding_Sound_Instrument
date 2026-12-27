"""Package a completed FPGA build run with its matching M1 firmware.

This creates a new local candidate directory; it never flashes hardware or overwrites an existing candidate.
"""
from pathlib import Path
from datetime import datetime
import argparse
import gzip
import hashlib
import json
import re
import shutil

from toolchain import ROOT


def sha(path):
    digest = hashlib.sha256()
    with Path(path).open('rb') as source:
        for block in iter(lambda: source.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def package(run, name):
    if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]*', name):
        raise ValueError('Candidate name must be a plain directory name')
    run = Path(run).resolve()
    status = json.loads((run / 'status.json').read_text(encoding='utf-8'))
    if status['phase'] not in ('checks_pass', 'hclk_timing_failed', 'hclk_pass_other_timing_fail'):
        raise ValueError('Run is not complete: ' + status['phase'])
    if not status.get('embedded_firmware_verified'):
        raise ValueError('Run has no successful actual-ITCM verification')
    inputs = json.loads((run / 'input_sha256.json').read_text(encoding='utf-8'))
    for rel, expected in inputs.items():
        if sha(ROOT / rel) != expected:
            raise ValueError('Source changed after build: ' + rel)
    result = run / 'result'
    firmware = ROOT / 'mcu/project/apb_sd_host/mdk_v5/Objects'
    embedded = json.loads((result / 'embedded_itcm_check.json').read_text(encoding='utf-8'))
    if not embedded['match'] or embedded['firmware_sha256'] != sha(firmware / 'tang_sd_fat32.bin'):
        raise ValueError('Current M1 binary does not match the verified PNR image')
    hclk = json.loads((result / 'hclk_timing_check.json').read_text(encoding='utf-8'))
    pins = (result / 'tang_sd_fat32.pin.html').read_text(encoding='utf-8')
    expected_pins = dict(PMOD1_BCLK='AB21', PMOD1_DATA='AA19', PMOD1_LRCK='AA20',
                         PMOD1_MIDI_RX='AA21', PMOD1_MIDI_TX='AB20')
    for port, pin in expected_pins.items():
        match = re.search(r'<td class="label">' + re.escape(port) +
                          r'</td>\s*<td>.*?</td>\s*<td>([^/<]+)', pins, re.S)
        if not match or match[1] != pin:
            raise ValueError('Unexpected actual pin for ' + port)
    out = ROOT / 'release' / name
    if out.exists():
        raise FileExistsError('Refusing to replace candidate: ' + str(out))
    out.mkdir()
    for filename in ['tang_sd_fat32.fs', 'embedded_itcm_check.json', 'hclk_timing_check.json',
                     'check_timing.py.log', 'check_scene_sdf.py.log']:
        shutil.copy2(result / filename, out / filename)
    for filename in ['tang_sd_fat32.bin', 'tang_sd_fat32.axf']:
        shutil.copy2(firmware / filename, out / filename)
    for source, target in [('tang_sd_fat32.pin.html', 'pins.html'),
                           ('tang_sd_fat32.rpt.txt', 'resource_and_pins.rpt.txt')]:
        shutil.copy2(result / source, out / target)
    for source, target in [('tang_sd_fat32.vo', 'routed_netlist.vo.gz'),
                           ('tang_sd_fat32.sdf', 'timing.sdf.gz'),
                           ('tang_sd_fat32.tr', 'timing.tr.gz')]:
        with (result / source).open('rb') as reader, gzip.open(out / target, 'wb', compresslevel=6) as writer:
            shutil.copyfileobj(reader, writer)
    for source in [run / 'input_sha256.json', run / 'gowin.log', run / 'status.json',
                   ROOT / 'fpga/src/gowin_empu_m1/firmware_embed.json']:
        shutil.copy2(source, out / source.name)
    timing = '通过' if status['all_domains_checks_passed'] else '未通过'
    readme = f'''# FPGA 测试候选包

本候选来自 `{run.name}`，完整时序检查：**{timing}**。
实际 PNR 网表中的 ITCM 已与配套 M1 BIN 逐字节核对，PMOD 实际管脚已核对。

`tang_sd_fat32.fs` 已包含配套 M1 程序，可按板卡流程配置 FPGA。
BIN/AXF 用于调试和身份核对；不要搭配其他版本位流。
本脚本只生成本地文件，不执行烧录。

音色准备功能需搭配支持该协议的 App 和 ESP 固件：开机常驻 FM 参数及 CH16 鼓组，
其余 PCM 按曲目在播放前从 SD 装入 DDR，播放中不调度。
音色目录 2 支持 21 类 PCM 音色，保留目录 1 的兼容路由。
SD 卡使用 `PIANO3`、`ORCH`、`DRUM` 目录，`ORCH/I13`–`ORCH/I20` 为新增采样目录。
资源包已裁除不可达或严格全零的尾部，请配套使用经过哈希校验的 SD 文件。

产物清单与核对结果见 `release_manifest.json`、`embedded_itcm_check.json` 和 `hclk_timing_check.json`。
压缩的网表、时序报告、SDF 和构建输入哈希保留用于复核。
资源准备流程见配套 App 工程的协议说明。
'''
    (out / 'README.md').write_text(readme, encoding='utf-8')
    manifest = dict(status=status['phase'], origin=run.name,
                    created=datetime.now().astimezone().isoformat(),
                    timing_accepted=status['all_domains_checks_passed'], board_tested=False,
                    embedded_firmware_verified=True, firmware_bytes=embedded['firmware_bytes'],
                    firmware_sha256=embedded['firmware_sha256'], actual_pmod_pins=expected_pins,
                    hclk_timing_passed=hclk['passed'],
                    files_sha256={p.name: sha(p) for p in sorted(out.iterdir()) if p.is_file()})
    (out / 'release_manifest.json').write_text(json.dumps(manifest, indent=2) + '\n', encoding='utf-8')
    (out / 'SHA256SUMS.txt').write_text(''.join(
        f'{sha(p)}  {p.name}\n' for p in sorted(out.iterdir()) if p.is_file() and p.name != 'SHA256SUMS.txt'),
        encoding='ascii')
    print(json.dumps(dict(candidate=str(out), timing_accepted=manifest['timing_accepted'],
                          embedded_firmware_verified=True, board_tested=False), indent=2))
    return out


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--run', type=Path)
    parser.add_argument('--name', required=True)
    args = parser.parse_args()
    run = args.run or Path(json.loads((ROOT / 'build/latest_status.json').read_text())['run'])
    package(run, args.name)
