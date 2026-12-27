"""Generate 44.1kHz DX7 modulation/EG tables from recorded MSFA references.

The upstream source files (pitchenv.cc/lfo.cc/env.cc) are Apache-2.0;
place them under reference/FM_MSFA (not included in this package).
"""
from pathlib import Path
import math
import re

ROOT = Path(__file__).resolve().parents[1]
REF = ROOT / 'reference/FM_MSFA'
RTL = ROOT / 'fpga/src/fm6'
FW = ROOT / 'mcu/project/apb_sd_host/fm6'


def array(file, name):
    text = (REF / file).read_text(encoding='utf-8')
    body = re.search(r'\b' + name + r'\[.*?\]\s*=\s*\{(.*?)\}', text, re.S)[1]
    body = re.sub(r'//[^\n]*', '', body)
    return [float(x) if '.' in x else int(x) for x in re.findall(r'-?\d+(?:\.\d+)?', body)]


def generate():
    # Same frequency table/interpolator as the existing firmware, in hardware.
    text = (FW / 'freqlut_table.c').read_text(encoding='utf-8')
    body = re.search(r'freqlut_tab\[1025\]\s*=\s*\{(.*?)\}', text, re.S)[1]
    freq = [int(x) for x in re.findall(r'-?\d+', body)]
    assert len(freq) == 1025
    (RTL / 'freqlut_44100.mem').write_text(''.join(f'{x & 0xffffffff:08x}\n' for x in freq))
    # One dual-read ROM: sine quarter at0..256, AMD gain-loss at512..768.
    rom = [0] * 1024
    for i in range(257):
        rom[i] = int(math.floor(math.sin(i * math.pi / 512) * (1 << 24) + .5))
        rom[512+i] = min(1 << 24, int(math.exp((i / 256) * 64 * .07 + 12.2)))
    (RTL / 'modulation.mem').write_text(''.join(f'{x:08x}\n' for x in rom))
    rate = array('pitchenv.cc', 'pitchenv_rate')
    level = array('pitchenv.cc', 'pitchenv_tab')
    lfo = array('lfo.cc', 'lfoSource')
    assert len(rate) == len(level) == len(lfo) == 100
    ratio = int(4437500000.0 * 64 / 44100)
    unit = int(64 * (1 << 24) / (21.3 * 44100) + .5)
    delay_unit = int(64 * 25190424 / 44100 + .5)
    header = ['/* Generated from Apache-2.0 MSFA pitchenv.cc/lfo.cc; see NOTICE.fm. */',
              '#ifndef FM_MOD_TABLES_H', '#define FM_MOD_TABLES_H',
              f'#define FM_PEG_UNIT {unit}U', f'#define FM_LFO_DELAY_UNIT {delay_unit}U']
    for ctype, name, values in [('uint8_t','fm_peg_rate',rate), ('int8_t','fm_peg_level',level),
                                ('uint32_t','fm_lfo_delta',[int(x*ratio) for x in lfo])]:
        header.append(f'static const {ctype} {name}[100] = {{')
        for n in range(0,100,10):header.append('    '+','.join(str(x) for x in values[n:n+10])+',')
        header.append('};')
    header += ['#endif','']
    (FW / 'mod_tables.h').write_text('\n'.join(header))
    # Correct real seconds at44.1kHz. Existing per-frame EGS needs /N.
    lines = ['// Generated from MSFA env.cc, sample rate44100; per-frame increments.',
             'module egs_inc_rom(input [5:0] qrate,output reg [35:0] inc_q16);',
             'always @* case(qrate)']
    for q in range(64):
        value = ((4+(q&3)) << (2+(q>>2))) << 16
        lines.append(f"6'd{q}:inc_q16=36'd{value};")
    lines += ["default:inc_q16=0;endcase",'endmodule','']
    (RTL / 'egs_inc_rom.v').write_text('\n'.join(lines))
    statics = array('env.cc','statics')
    lines=['// Generated MSFA ACCURATE_ENVELOPE holds in44100Hz audio frames.',
           'module egs_static_rom(input [6:0] srate,output reg [21:0] count_norm,count_atk);',
           'always @* case(srate)']
    for i in range(100):
        value = statics[i] if i<77 else 20*(99-i)
        attack = value//20 if i<77 else value
        lines.append(f"7'd{i}:begin count_norm=22'd{value};count_atk=22'd{attack};end")
    lines += ['default:begin count_norm=0;count_atk=0;end endcase','endmodule','']
    (RTL / 'egs_static_rom.v').write_text('\n'.join(lines))
    from gen_fm_packed_roms import generate as pack_roms
    pack_roms()
    from gen_egs_static_rom import generate as pack_static
    pack_static()
    print('Generated frequency/LFO/PEG/AMD/EG tables for44100Hz')


if __name__ == '__main__':generate()
