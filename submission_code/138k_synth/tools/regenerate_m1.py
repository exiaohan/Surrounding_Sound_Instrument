"""Regenerate the official M1 IP after updating ITCM lane files.

Build to a fresh staging directory, then replace the protected netlist only
after successful compilation. Record input/output hashes for build guards.
Final embedded memory must additionally pass verify_itcm_netlist.py after PNR.
"""
from pathlib import Path
from datetime import datetime
import argparse
import hashlib
import json
import shutil
import subprocess
import xml.etree.ElementTree as ET
from toolchain import ROOT, discover


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def inputs(root):
    ip = root / 'fpga/src/gowin_empu_m1'
    paths = [*sorted((root / 'fpga/src/itcm').glob('itcm[0-3]')),
             *[ip / name for name in ['cm1_option_defs.v', 'ahb_option_defs.v',
                'parameter.vh', 'triple_speed_mac_param.v',
                'triple_speed_mac_define.v', 'DDR3_define.v']]]
    return {p.relative_to(root).as_posix(): sha(p) for p in paths}


def check_receipt(root):
    root = Path(root).resolve()
    path = root / 'fpga/src/gowin_empu_m1/firmware_embed.json'
    receipt = json.loads(path.read_text(encoding='utf-8'))
    if inputs(root) != receipt['inputs']:
        raise ValueError('M1 IP inputs changed: run tools/embed_itcm.py to regenerate M1')
    if sha(root / 'fpga/src/gowin_empu_m1/gowin_empu_m1.v') != receipt['netlist_sha256']:
        raise ValueError('M1 protected netlist differs from regeneration receipt')
    return receipt


def regenerate(root=ROOT):
    root = Path(root).resolve()
    ide, _ = discover()
    ip = root / 'fpga/src/gowin_empu_m1'
    work = root / 'build/m1_regenerate' / datetime.now().strftime('%Y%m%d_%H%M%S_%f')
    work.mkdir(parents=True)
    before = inputs(root)
    project = ET.parse(ip / 'generate.prj')
    for item in project.findall('.//File'):
        value = item.get('path').replace('\\', '/')
        if '/GOWIN_EMPU_M1/data/' in value:
            tail = value.split('/GOWIN_EMPU_M1/data/', 1)[1]
            target = ide / 'ipcore/GOWIN_EMPU_M1/data' / tail
        else:
            target = ip / Path(value).name
        if not target.is_file():
            raise FileNotFoundError(target)
        item.set('path', target.as_posix())
    for item in project.findall('.//Option'):
        kind, value = item.get('type'), item.get('value', '').replace('\\', '/')
        if kind in ('output_file', 'output_template'):
            item.set('value', (work / Path(value).name).as_posix())
        elif kind == 'include_path':
            if '/IDE/ipcore/' in value:
                value = (ide / 'ipcore' / value.split('/IDE/ipcore/', 1)[1]).as_posix()
            else:
                value = ip.as_posix()
            if not Path(value).is_dir():
                raise FileNotFoundError(value)
            item.set('value', value)
    project.write(work / 'generate.prj', encoding='utf-8', xml_declaration=True)
    log = work / 'regenerate.log'
    with log.open('w', encoding='utf-8') as stream:
        proc = subprocess.run([str(ide / 'bin/GowinSynthesis.exe'), '-prj',
                               str(work / 'generate.prj')], cwd=ip,
                              stdout=stream, stderr=subprocess.STDOUT)
    content = log.read_text(encoding='utf-8', errors='replace')
    if proc.returncode or 'GowinSynthesis finish' not in content or 'ERROR ' in content:
        raise RuntimeError('M1 regeneration failed; inspect ' + str(log))
    if before != inputs(root):
        raise RuntimeError('M1 inputs changed during regeneration')
    generated = work / 'gowin_empu_m1.v'
    if not generated.is_file() or generated.stat().st_size < 100000:
        raise RuntimeError('Fresh M1 netlist missing')
    for name in ('gowin_empu_m1.v', 'gowin_empu_m1_tmp.v'):
        target = ip / name
        if target.exists():
            shutil.copy2(target, work / ('before_' + name))
        temporary = ip / (name + '.new')
        shutil.copy2(work / name, temporary)
        temporary.replace(target)
    receipt = dict(regenerated=True, inputs=before, netlist_sha256=sha(ip / 'gowin_empu_m1.v'))
    (ip / 'firmware_embed.json').write_text(json.dumps(receipt, indent=2) + '\n', encoding='utf-8')
    return receipt


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, default=ROOT)
    parser.add_argument('--check', action='store_true')
    args = parser.parse_args()
    print(json.dumps(check_receipt(args.root) if args.check else regenerate(args.root), indent=2))
