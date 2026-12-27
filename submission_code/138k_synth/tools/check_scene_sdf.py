"""Audit routed Ethernet capture-clock bounds and first-stage Gray data cones.

This supplements STA: it does not replace setup/hold/recovery/removal checks.
The 6 ns CDC data budget is the independent physical limit documented in SDC.
"""
from pathlib import Path
import argparse
import functools
import json
import re

TRIPLE = re.compile(r'\((-?[\d.]+):(-?[\d.]+):(-?[\d.]+)\)')


def check(path, sdc):
    text = Path(path).read_text(errors='replace')
    assert '(TIMESCALE 1 ns)' in text, 'Unsupported SDF time unit'
    bounds = {}
    for value, clock in re.findall(r'set_clock_latency -source ([\d.]+) \[get_clocks \{(NET_TX_\w+)\}\]', Path(sdc).read_text()):
        bounds[clock] = float(value)
    assert set(bounds) == {'NET_TX_FAST', 'NET_TX_SLOW'}
    cells = {}
    previous = None
    for m in re.finditer(r'\(CELL\s+\(CELLTYPE "([^"]+)"\)\s+\(INSTANCE\s*([^)]*)\)', text):
        if previous:
            kind, name, start = previous
            cells[name] = (kind, start, m.start())
        previous = (m[1], m[2], m.end())
    if previous:
        kind, name, start = previous
        cells[name] = (kind, start, len(text))
    def cdc_group(pin):
        plain = pin.replace('\\', '')
        if not plain.endswith('/D'):
            return None
        for fifo, prefix in (('u_pcm_fifo', 'pcm'), ('u_arp_tx_fifo', 'arp')):
            if '/'+fifo+'/wr_gray_rsync1' in plain:
                return prefix + '_write'
            if '/'+fifo+'/rd_gray_wsync1' in plain:
                return prefix + '_read'
        if plain.startswith('u_net/drop_sync0'):
            return 'drop'
        return None

    routes = {}
    def read_routes(wanted):
        for m in re.finditer(r'\(INTERCONNECT (\S+) (\S+) ([^\n]+)', text):
            if not wanted(m[2]):
                continue
            values = [tuple(map(float, t)) for t in TRIPLE.findall(m[3])]
            assert values, 'Missing interconnect delay'
            assert m[2] not in routes, 'Multiple drivers: ' + m[2]
            routes[m[2]] = (m[1], min(t[0] for t in values), max(t[2] for t in values))
    # Store the inspected cones only, rather than millions of unrelated routes.
    read_routes(lambda pin: cdc_group(pin) or pin == 'rgmii_txc_obuf/I' or
                pin.replace('\\', '').endswith('/U_ODDR_clk/CLK'))

    @functools.lru_cache(None)
    def arcs(name):
        kind, start, end = cells[name]
        result = []
        for line in text[start:end].splitlines():
            m = re.search(r'\(IOPATH (\S+) (\S+) (.+)', line)
            if m:
                values = [tuple(map(float, t)) for t in TRIPLE.findall(m[3])]
                if values:
                    result.append((m[1], m[2], min(t[0] for t in values), max(t[2] for t in values)))
        return kind, result

    pending = {src for dest,(src,_,_) in routes.items() if cdc_group(dest)}
    expanded = set()
    for depth in range(64):
        more = set()
        for pin in pending-expanded:
            expanded.add(pin)
            name, _, port = pin.rpartition('/')
            kind, edges = arcs(name)
            if kind.startswith('DFF') or kind in ('GND', 'VCC', 'VSS'):
                continue
            assert kind.startswith(('LUT','INV','BUF')), 'Unexpected CDC cone: ' + kind
            more.update(name+'/'+a for a,b,_,_ in edges if b==port)
        missing = more-routes.keys()
        if missing:
            read_routes(lambda pin: pin in missing)
            assert not missing-routes.keys(), 'Missing combinational data routes'
        pending = {routes[ip][0] for ip in more}-expanded
        if not pending:
            break
    else:
        raise AssertionError('CDC cone depth/cycle exceeds audit bound')

    @functools.lru_cache(None)
    def signal(pin):
        name, _, port = pin.rpartition('/')
        kind, edges = arcs(name)
        if kind in ('GND', 'VCC', 'VSS'):
            return None
        candidates = [(a, lo, hi) for a, b, lo, hi in edges if b == port]
        assert candidates, 'No modeled source arc: ' + pin
        # Data cones stop at the launch FF; include its clock-to-Q delay.
        if kind.startswith('DFF'):
            candidates = [(a, lo, hi) for a, lo, hi in candidates if a in ('CLK', 'CK')]
            assert candidates, 'Missing FF clock-to-Q: ' + pin
            return min(x[1] for x in candidates), max(x[2] for x in candidates)
        assert kind.startswith(('LUT', 'INV', 'BUF')), 'Unexpected CDC cone cell: ' + kind
        totals = []
        for a, lo, hi in candidates:
            ip = name + '/' + a
            assert ip in routes, 'Missing data net: ' + ip
            src, rlo, rhi = routes[ip]
            value = signal(src)
            if value is None:
                continue
            slo, shi = value
            totals.append((slo + rlo + lo, shi + rhi + hi))
        return (min(x[0] for x in totals), max(x[1] for x in totals)) if totals else None

    groups = {name: [] for name in ('pcm_write', 'pcm_read', 'arp_write', 'arp_read', 'drop')}
    for dest, (src, lo, hi) in routes.items():
        plain = dest.replace('\\', '')
        group = cdc_group(dest)
        if group:
            value = signal(src)
            if value is None:
                continue
            slo, shi = value
            groups[group].append(dict(capture=plain, source=src.replace('\\', ''),
                                      min_ns=round(slo+lo, 6), max_ns=round(shi+hi, 6)))
    assert all(groups.values()), 'Missing CDC capture group: ' + str([g for g,v in groups.items() if not v])
    cdc_failures = [dict(group=g, **p) for g, paths in groups.items() for p in paths if p['max_ns'] > 6.000001]

    # Trace the actual transmitted clock from PLL through ODDR and OBUF.
    obuf = 'rgmii_txc_obuf'
    oddr_pin, out_lo, out_hi = routes[obuf+'/I']
    oddr, _, q = oddr_pin.rpartition('/')
    kind, q_arcs = arcs(oddr)
    assert kind == 'ODDR', 'Unexpected TXC serializer'
    src, clk_lo, clk_hi = routes[oddr+'/CLK']
    assert src.replace('\\', '') == 'u_net/u_clock/stage/PLL_inst/CLKOUT0'
    clock_arcs = [(lo, hi) for a,b,lo,hi in q_arcs if a == 'CLK' and b == q]
    _, obuf_arcs = arcs(obuf)
    output_arcs = [(lo,hi) for a,b,lo,hi in obuf_arcs if a == 'I' and b == 'O']
    assert len(clock_arcs)==1 and len(output_arcs)==1
    # Retain the two ODDR edges separately: hold uses the latest fast edge,
    # whereas setup uses the earliest slow edge, not the opposite extrema.
    _, arc_start, arc_end = cells[oddr]
    edge_values = []
    for line in text[arc_start:arc_end].splitlines():
        if re.search(r'\(IOPATH CLK '+re.escape(q)+r'\s', line):
            edge_values.extend(tuple(map(float,t)) for t in TRIPLE.findall(line))
    assert edge_values
    fast = clk_lo + max(t[0] for t in edge_values) + out_lo + output_arcs[0][0]
    slow = clk_hi + min(t[2] for t in edge_values) + out_hi + output_arcs[0][1]
    # An earlier slow capture is conservative for setup; a later fast capture
    # is conservative for hold. Keep the existing two PVT checks in STA.
    clock_ok = bounds['NET_TX_SLOW'] <= slow and bounds['NET_TX_FAST'] >= fast
    result = dict(cdc_budget_ns=6, cdc_groups=groups, cdc_failures=cdc_failures,
                  tx_clock=dict(fast_capture_latest_ns=round(fast,6), slow_capture_earliest_ns=round(slow,6),
                                sdc_fast_ns=bounds['NET_TX_FAST'], sdc_slow_ns=bounds['NET_TX_SLOW'],
                                conservative_bounds=clock_ok))
    print(json.dumps(result, indent=2))
    assert not cdc_failures, 'Physical Gray/drop data path exceeds 6 ns'
    assert clock_ok, 'TX clock latency assumptions require revision and STA rerun'
    return result


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('sdf'); p.add_argument('sdc')
    args = p.parse_args(); check(args.sdf, args.sdc)
