"""Validate pixel alignment and equal note-bar widths with the actual renderer."""
import argparse
import hashlib
from pathlib import Path
import shutil
import subprocess
import tempfile
import datetime
import os
import uuid

ROOT = Path(__file__).resolve().parents[1]
TOOLS = Path(r'D:\modelsim\win64')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--log', type=Path, default=Path('build/validation_display_quality.log'),
                        help='write an atomic validation log to this path (relative to project root)')
    args = parser.parse_args()
    lines = ['Display quality RTL validation', datetime.datetime.now().astimezone().isoformat()]
    sources = ['src/hdmi_spectrum/spectrum/piano_map_rom.v',
               'src/hdmi_spectrum/spectrum/piano_bar_rom.v',
               'src/hdmi_spectrum/spectrum/status_panel.v',
               'src/hdmi_spectrum/spectrum/spectrum_render.v',
               'src/hdmi_spectrum/spectrum/spectrum_peak_hold.v',
               'sim/tb_spectrum_peak_hold.sv',
               'sim/tb_lis_pixel_align.sv','sim/tb_lis_fullframe_align.sv',
               'sim/tb_piano_bar_width.sv','sim/tb_piano_bar_shader.sv']
    for name in sources + ['piano_map.mem', 'piano_bar_map.mem']:
        lines.append(name + ' SHA256=' + hashlib.sha256((ROOT/name).read_bytes()).hexdigest())
    try:
        with tempfile.TemporaryDirectory(prefix='sim_60k_display_quality_') as temp:
            scratch = Path(temp)
            shutil.copy2(TOOLS.parent/'modelsim.ini', scratch/'modelsim.ini')
            for name in ('piano_map.mem','piano_bar_map.mem'):
                shutil.copy2(ROOT/name, scratch/name)
            def run(tool, *args):
                out = subprocess.run([str(TOOLS/(tool+'.exe')), *args], cwd=scratch,
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
                lines.extend([tool+' '+' '.join(args),out.stdout])
                if out.returncode or '** Fatal:' in out.stdout:
                    raise RuntimeError(tool+' failed')
                return out.stdout
            run('vlib','work'); run('vmap','work','work')
            run('vlog','-work','work','-sv',*(str(ROOT/name) for name in sources))
            for top, marker in (('tb_lis_pixel_align','TB_LIS_PIXEL_ALIGN_PASS'),
                                ('tb_lis_fullframe_align','TB_LIS_FULLFRAME_ALIGN_PASS'),
                                ('tb_piano_bar_width','TB_PIANO_BAR_WIDTH_PASS'),
                                ('tb_piano_bar_shader','TB_PIANO_BAR_SHADER_PASS'),
                                ('tb_spectrum_peak_hold','TB_SPECTRUM_PEAK_HOLD_PASS')):
                if marker not in run('vsim','-c','-quiet','-lib','work',top,'-do','run -all; quit -f'):
                    raise RuntimeError('missing '+marker)
        lines.append('PASS; unique temporary simulation library removed.')
    except Exception as exc:
        lines.append('FAIL: '+str(exc))
        raise
    finally:
        log_path = args.log if args.log.is_absolute() else ROOT/args.log
        log_path = log_path.resolve()
        log_path.parent.mkdir(parents=True, exist_ok=True)
        temp_path = log_path.with_name(log_path.name + '.' + uuid.uuid4().hex + '.tmp')
        try:
            temp_path.write_text('\n'.join(lines)+'\n',encoding='utf-8')
            os.replace(temp_path, log_path)
        finally:
            if temp_path.exists():
                temp_path.unlink()
    print(lines[-1])


if __name__ == '__main__':
    main()
