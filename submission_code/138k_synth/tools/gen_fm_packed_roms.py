"""Losslessly pack interpolation bases/deltas for single-port block ROMs."""
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
RTL=ROOT/'fpga/src/fm6'
def generate():
 freq=[int(x,16) for x in (RTL/'freqlut_44100.mem').read_text().split()]
 mod=[int(x,16) for x in (RTL/'modulation.mem').read_text().split()]
 words=[]
 for i in range(1024):
  base,delta=freq[i],freq[i+1]-freq[i]
  assert 0<=base<2**30 and 0<=delta<2**20
  words.append((base<<20)|delta)
 (RTL/'frequency_packed.mem').write_text(''.join(f'{x:013x}\n' for x in words),encoding='ascii')
 words=[]
 for offset in [0,512]:
  for i in range(256):
   base,delta=mod[offset+i],mod[offset+i+1]-mod[offset+i]
   assert 0<=base<2**25 and 0<=delta<2**19
   words.append((delta<<25)|base)
  assert mod[offset+256]==2**24
 (RTL/'modulation_packed.mem').write_text(''.join(f'{x:011x}\n' for x in words),encoding='ascii')
 print('Packed frequency:1024x50; modulation:512x44; all bases/deltas exact.')
if __name__=='__main__':generate()
