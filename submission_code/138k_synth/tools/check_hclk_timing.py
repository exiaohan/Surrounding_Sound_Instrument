"""Audit the requested HCLK scope without waiving other-clock failures."""
from pathlib import Path
import re,json,argparse

def analyze(path):
 s=Path(path).read_text(errors='replace')
 domain={}
 for kind,tns,count in re.findall(r'^\s*HCLK\s+(setup|hold)\s+(-?[\d.]+)\s+(\d+)\s*$',s,re.M):
  domain[kind]=dict(tns_ns=float(tns),violated_endpoints=int(count))
 if set(domain)!={'setup','hold'}:raise ValueError('Missing HCLK TNS summaries')
 failures=[];modules={};dedicated=False
 # Only timing tables; detailed path text is deliberately not parsed as rows.
 for m in re.finditer(r'\n(3\.1\.[1-4](?:\.\d+)? [^\n]*Table[^\n]*)\n(.*?)(?=\n3\.)',s,re.S):
  category='setup' if 'Setup' in m[1] else 'hold' if 'Hold' in m[1] else 'recovery' if 'Recovery' in m[1] else 'removal'
  if category=='setup' and '-from [get_clocks {HCLK}] -to [get_clocks {HCLK}]' in m[2]:dedicated=True
  for line in m[2].splitlines():
   if not re.match(r'^\s*\d+\s+-\d+\.\d+',line):continue
   cols=line.split()
   if len(cols)>=6 and cols[5].startswith('HCLK:'):
    row=dict(category=category,slack_ns=float(cols[1]),source=cols[2],target=cols[3],from_clock=cols[4],to_clock=cols[5])
    failures.append(row)
    module=cols[3].split('/')[0]
    if module not in modules or row['slack_ns']<modules[module]['slack_ns']:modules[module]=row
 pulse=[]
 m=re.search(r'\n3\.2 Minimum Pulse Width Table\n(.*?)(?=\n3\.)',s,re.S)
 if m:
  pulse=[l.strip() for l in m[1].splitlines() if re.match(r'^\s*\d+\s+-\d+\.\d+',l) and 'HCLK' in l.split()]
 result=dict(scope='HCLK capture domain; all original constraints retained',hclk=domain,
 dedicated_report_present=dedicated,reported_negative_paths=len(failures),worst_by_module=modules,
 worst_paths=sorted(failures,key=lambda x:x['slack_ns'])[:12],minimum_pulse_width_failures=pulse,
 passed=not any(v['violated_endpoints'] for v in domain.values()) and not failures and not pulse)
 return result

def check(path):
 result=analyze(path);print(json.dumps(result,indent=2));assert result['passed'],'HCLK timing failures remain';return result
if __name__=='__main__':
 p=argparse.ArgumentParser(description=__doc__);p.add_argument('report');p.add_argument('--output');a=p.parse_args()
 r=analyze(a.report)
 if a.output:Path(a.output).write_text(json.dumps(r,indent=2),encoding='utf-8')
 print(json.dumps(r,indent=2))
 raise SystemExit(0 if r['passed'] else 1)
