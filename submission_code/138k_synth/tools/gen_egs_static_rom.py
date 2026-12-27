"""Pack the independently retained combinational EGS holds into one ROM port."""
from pathlib import Path
import re
ROOT=Path(__file__).resolve().parents[1]
def generate():
 rows=re.findall(r"7'd(\d+):begin count_norm=22'd(\d+);count_atk=22'd(\d+);end",
                 (ROOT/'fpga/src/fm6/egs_static_rom.v').read_text(encoding='utf-8'))
 assert len(rows)==100
 table=[0]*256
 for rate,norm,atk in rows:
  rate,norm,atk=map(int,(rate,norm,atk));table[rate]=norm;table[128+rate]=atk
 assert max(table)<2**22
 (ROOT/'fpga/src/fm6/egs_static_packed.mem').write_text(''.join('%06x\n'%v for v in table),encoding='ascii')
 print('EGS static ROM: exact256x22 bits, attack/normal selected in address')

if __name__=='__main__':generate()
