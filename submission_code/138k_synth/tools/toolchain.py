"""Local tool discovery shared by the build and verification scripts; never downloads tools."""
from pathlib import Path
import json,os
ROOT=Path(__file__).resolve().parents[1]
SETTINGS=ROOT/'build/settings.local.json'
def discover(gowin=None,keil=None):
    saved=json.loads(SETTINGS.read_text(encoding='utf-8')) if SETTINGS.exists() else {}
    candidates=[gowin,os.environ.get('GOWIN_IDE'),saved.get('gowin_ide'),
        r'D:/Gowin/Gowin_V1.9.12.04_x64/IDE',
        r'D:/Program Files/Gowin/Gowin_V1.9.12.04_x64/IDE',r'C:/Gowin/Gowin_V1.9.12.04_x64/IDE']
    ide=next((Path(x).resolve() for x in candidates if x and (Path(x)/'bin/gw_sh.exe').is_file()),None)
    candidates=[keil,os.environ.get('KEIL_ROOT'),saved.get('keil_root'),r'D:/Keilall/STM32',r'D:/Program Files/Keil5',r'C:/Keil_v5']
    uv=next((Path(x).resolve() for x in candidates if x and (Path(x)/'UV4/UV4.exe').is_file()),None)
    if gowin and (not ide or ide!=Path(gowin).resolve()):raise RuntimeError('Invalid --gowin-ide; expected IDE/bin/gw_sh.exe')
    if keil and (not uv or uv!=Path(keil).resolve()):raise RuntimeError('Invalid --keil-root; expected UV4/UV4.exe')
    if not ide or not uv:raise RuntimeError('Set --gowin-ide and --keil-root, or GOWIN_IDE / KEIL_ROOT. See README.md.')
    for p in [ide/'bin/GowinSynthesis.exe',uv/'ARM/ARMCC/bin/fromelf.exe']:
        if not p.is_file():raise FileNotFoundError(p)
    return ide,uv
