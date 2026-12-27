"""Report STA categories explicitly; known SD limitations are not waived silently."""
from pathlib import Path
import argparse,json,re
from toolchain import ROOT
def check(path):
    s=Path(path).read_text(errors='replace')
    m=re.search(r'<Numbers of Setup Violated Endpoints>:(\d+)',s);assert m,'Setup summary missing'
    result={'setup_violated_endpoints':int(m[1])}
    def bad(title):
        m=re.search(r'^'+re.escape(title)+r'\s*\n(.*?)(?=\n3\.(?:1\.[1-4]|[2-9])\s)',s,re.M|re.S)
        assert m,'Missing timing table: '+title
        return [l.strip() for l in m[1].splitlines() if re.match(r'^\s*\d+\s+-\d+\.\d+',l)]
    result['hold_failures']=bad('3.1.2 Hold Paths Table');result['recovery_failures']=bad('3.1.3 Recovery Paths Table')
    result['removal_failures']=bad('3.1.4 Removal Paths Table');result['minimum_pulse_width_failures']=bad('3.2 Minimum Pulse Width Table')
    unexpected=[l for l in result['removal_failures'] if not ('software_reset_reg_cross/sync_clk_b[1]' in l and '/sd_fifo_filler0/generic_fifo_dc_gray0/rd_rst' in l)]
    unexpected += [l for l in result['minimum_pulse_width_failures'] if not ('SD_FAST' in l and ('u_ddr_bus/fast_sd.u_sd_bulk/memory_memory_' in l or 'u_APB_SD_Host_Top/u_apb_sd_host/sd_fifo_filler' in l))]
    result['known_sd_limitations_remain']=bool(result['removal_failures'] or result['minimum_pulse_width_failures'])
    result['unexpected_failures']=unexpected
    print(json.dumps(result,ensure_ascii=False,indent=2))
    assert result['setup_violated_endpoints']==0 and not result['hold_failures'] and not result['recovery_failures']
    assert len(result['removal_failures'])<=2 and not unexpected,'Unexpected STA failure; do not release'
    return result
if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('report',nargs='?',default=str(ROOT/'releases/current/timing.tr'))
    check(p.parse_args().report)
