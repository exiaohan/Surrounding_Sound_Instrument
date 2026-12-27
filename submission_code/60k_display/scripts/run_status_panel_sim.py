"""Compare block-ROM panel against the preserved pre-ROM RTL, pixel for pixel."""
from pathlib import Path
import datetime
import shutil
import subprocess
import tempfile

ROOT=Path(__file__).resolve().parents[1]
TOOLS=Path(r'D:\modelsim\win64')

def main():
    lines=['Status panel RTL equivalence',datetime.datetime.now().astimezone().isoformat()]
    try:
        with tempfile.TemporaryDirectory(prefix='sim_60k_status_panel_') as temp:
            scratch=Path(temp)
            shutil.copy2(TOOLS.parent/'modelsim.ini',scratch/'modelsim.ini')
            old=ROOT/'sim/reference/status_panel_pre_rom.v'
            reference=scratch/'status_panel_reference.v'
            reference.write_text(old.read_text(encoding='utf-8').replace('module status_panel (','module status_panel_reference ('),encoding='utf-8')
            def run(tool,*args):
                result=subprocess.run([str(TOOLS/(tool+'.exe')),*args],cwd=scratch,
                                      stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True)
                lines.extend([tool+' '+' '.join(args),result.stdout])
                if result.returncode or '** Fatal:' in result.stdout:
                    raise RuntimeError(tool+' failed')
                return result.stdout
            run('vlib','work');run('vmap','work','work')
            run('vlog','-work','work','-sv',str(reference),
                str(ROOT/'src/hdmi_spectrum/spectrum/status_panel.v'),str(ROOT/'sim/tb_status_panel_equivalence.sv'))
            output=run('vsim','-c','-quiet','-lib','work','tb_status_panel_equivalence','-do','run -all; quit -f')
            if 'TB_STATUS_PANEL_EQUIVALENCE_PASS' not in output:
                raise RuntimeError('Missing equivalence PASS')
            if 'TB_STATUS_PANEL_NEW_ELEMENTS_PASS' not in output:
                raise RuntimeError('Missing BUFFER/DDR/UNDERRUN element PASS')
        lines.append('PASS; four-panel-frame parity outside the BUFFER row and DDR/UNDERRUN texts; '
                     'BUFFER meter, DDR and UNDERRUN states checked; unique temporary library removed.')
    except Exception as exc:
        lines.append('FAIL: '+str(exc));raise
    finally:
        log_path = ROOT/'build'/'validation_status_panel.log'
        log_path.parent.mkdir(parents=True, exist_ok=True)
        log_path.write_text('\n'.join(lines)+'\n',encoding='utf-8')
    print(lines[-1])

if __name__=='__main__':
    main()
