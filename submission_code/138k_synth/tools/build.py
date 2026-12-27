"""Manual build entry: --mcu, --fpga, or --all. Never runs on import."""
from pathlib import Path
from datetime import datetime,timezone,timedelta
import argparse,gzip,hashlib,json,shutil,subprocess,sys,time,traceback
from toolchain import ROOT,discover
from regenerate_m1 import check_receipt
from verify_itcm_netlist import verify as verify_itcm
from check_hclk_timing import analyze as analyze_hclk

def build_mcu(uv):
 project=ROOT/'mcu/project/apb_sd_host/mdk_v5/tang_sd_fat32.uvprojx';work=ROOT/'build';work.mkdir(exist_ok=True)
 log=work/'keil_build.log'
 if log.exists():log.rename(work/('keil_'+datetime.now().strftime('%Y%m%d_%H%M%S')+'.log'))
 p=subprocess.Popen([str(uv/'UV4/UV4.exe'),'-r',str(project),'-t','Tang_M1_SD32_FAT32','-j0','-o',str(log)])
 started=time.time()
 while time.time()-started<300:
  text=log.read_text(encoding='utf-8',errors='replace') if log.exists() else ''
  if 'Error(s)' in text and ('Build Time Elapsed' in text or 'Target not created' in text):break
  time.sleep(1)
 else:raise RuntimeError('Keil completion timeout; inspect build/keil_build.log')
 assert '0 Error(s)' in text,text[-2000:]
 obj=project.parent/'Objects'
 subprocess.run([str(uv/'ARM/ARMCC/bin/fromelf.exe'),'--bin','--output',str(obj/'tang_sd_fat32.bin'),str(obj/'tang_sd_fat32.axf')],check=True)
 subprocess.run([sys.executable,str(ROOT/'tools/embed_itcm.py')],cwd=ROOT,check=True)
 print(text[-800:],flush=True)

def build_fpga(ide):
 check_receipt(ROOT)
 tag=datetime.now().strftime('%Y%m%d_%H%M%S');w=ROOT/'build'/('run_'+tag);w.mkdir(parents=True)
 def state(phase,**kw):
  value=dict(phase=phase,time=datetime.now(timezone(timedelta(hours=8))).isoformat(),run=str(w),**kw)
  (w/'status.json').write_text(json.dumps(value,indent=2),encoding='utf-8')
  (ROOT/'build/latest_status.json').write_text(json.dumps(value,indent=2),encoding='utf-8')
 try:
  inputs={p.relative_to(ROOT).as_posix():hashlib.sha256(p.read_bytes()).hexdigest() for p in (ROOT/'fpga').rglob('*') if p.is_file() and 'impl' not in p.relative_to(ROOT/'fpga').parts and not p.name.endswith('.gprj.user')}
  (w/'input_sha256.json').write_text(json.dumps(inputs,indent=2),encoding='utf-8')
  tcl=w/'build.tcl'
  tcl.write_text('open_project {'+(ROOT/'fpga/tang_sd_fat32.gprj').as_posix()+'}\nset_option -top_module tang_sd_fat32_top\nset_option -include_path {'+(ROOT/'fpga/src').as_posix()+'}\n'+
   'set_option -ram_style block_ram\nset_option -convert_sdp32_36_to_sdp16_18 0\nset_option -enable_dsrm 1\nset_option -correct_hold_violation 1\nset_option -gen_sdf 1\nset_option -gen_verilog_sim_netlist 1\nset_option -place_option 2\nset_option -route_option 2\nset_option -inc_pnr 0\nset_option -inc_place 0\nrun syn\nrun pnr\n',encoding='utf-8')
  state('synthesis');started=time.time()
  with (w/'gowin.log').open('w',encoding='utf-8') as log:
   p=subprocess.Popen([str(ide/'bin/gw_sh.exe'),str(tcl)],cwd=ROOT,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,encoding='utf-8',errors='replace')
   for line in p.stdout:
    log.write(line);log.flush()
    if 'Running placement' in line:state('placement',child_pid=p.pid)
    if 'Running routing' in line:state('routing',child_pid=p.pid)
   assert p.wait()==0,'Gowin failed; inspect gowin.log'
  log=(w/'gowin.log').read_text(encoding='utf-8')
  assert 'EX3988' not in log and 'Cannot open file' not in log,'ROM load failed'
  for n,h in inputs.items():assert hashlib.sha256((ROOT/n).read_bytes()).hexdigest()==h,'Source changed during build: '+n
  pnr=ROOT/'fpga/impl/pnr';out=w/'result';out.mkdir()
  for name in ['tang_sd_fat32.fs','tang_sd_fat32.tr','tang_sd_fat32.sdf','tang_sd_fat32.vo','tang_sd_fat32.rpt.txt','tang_sd_fat32.pin.html']:
   assert (pnr/name).stat().st_mtime>=started-1,name
   shutil.copy2(pnr/name,out/name)
  fw=ROOT/'mcu/project/apb_sd_host/mdk_v5/Objects/tang_sd_fat32.bin'
  embedded=verify_itcm(pnr/'tang_sd_fat32.vo',fw,out/'embedded_itcm_check.json')
  hclk=analyze_hclk(pnr/'tang_sd_fat32.tr');(out/'hclk_timing_check.json').write_text(json.dumps(hclk,indent=2))
  assert hclk['dedicated_report_present'],'HCLK diagnostic reports missing'
  errors=[]
  for script,args in [('check_timing.py',[pnr/'tang_sd_fat32.tr']),('check_scene_sdf.py',[pnr/'tang_sd_fat32.sdf',ROOT/'fpga/src/tang_sd_fat32.sdc'])]:
   p=subprocess.run([sys.executable,str(ROOT/'tools'/script),*[str(x) for x in args]],cwd=ROOT,capture_output=True,text=True,encoding='utf-8',errors='replace')
   (out/(script+'.log')).write_text(p.stdout+p.stderr,encoding='utf-8')
   if p.returncode:errors.append(script)
   elif script=='check_timing.py' and json.loads(p.stdout)['known_sd_limitations_remain']:
    errors.append('SD timing limitations remain')
  result='hclk_timing_failed' if not hclk['passed'] else 'hclk_pass_other_timing_fail' if errors else 'checks_pass'
  state(result,hclk_timing_passed=hclk['passed'],all_domains_checks_passed=not errors and hclk['passed'],embedded_firmware_verified=embedded['match'],board_tested=False,errors=errors,bitstream=str(out/'tang_sd_fat32.fs'))
 except BaseException as exc:
  (w/'failure.log').write_text(traceback.format_exc(),encoding='utf-8');state('failed',error=str(exc));raise

if __name__=='__main__':
 p=argparse.ArgumentParser(description=__doc__);p.add_argument('--mcu',action='store_true');p.add_argument('--fpga',action='store_true');p.add_argument('--all',action='store_true');a=p.parse_args()
 assert a.mcu or a.fpga or a.all,'Choose --mcu, --fpga or --all'
 ide,uv=discover()
 if a.mcu or a.all:build_mcu(uv)
 if a.fpga or a.all:build_fpga(ide)
