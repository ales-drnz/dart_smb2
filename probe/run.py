#!/usr/bin/env python3
"""run.py <wifi|far|wan|direct> [group|test,test|all] [--configs 1s,5s,1p,5p] [--sec 3] [--min 2]

One profile, in sequence. The old and the new program are both up, each with
its own pool; only one works at a time: a discarded warm-up each, then
old/new/new/old rounds, at least --min, until --sec seconds per test and
configuration (at most 6 rounds, or --min). JSON lines in out/, then the table.
SLOWER/faster: p < 0.05 (permutation on the medians) and medians over 5%
apart; over many rows 1 in 20 is chance, so run a marked one again with
--min 6. mem: median peak RSS of a call, and after + its growth in the call.
"""
import argparse, json, os, random, statistics as st, subprocess, sys, time
if not hasattr(os, "getloadavg"): os.getloadavg = lambda: (0, 0, 0)
H = os.path.dirname(os.path.abspath(__file__)); R = os.path.dirname(H)
G = {
 'base': 'sw_openread_8m sf_16k sf_1m copy_20k mkdir_1new',
 'write': 'sw_1m_pieces_8m sw_100b_x60 sw_4k_x64 sw_one_100b sw_one_20k sw_one_1m sw_one_5m sw_paced_16k_2ms',
 'seq': 'sf16k_then_stat sf16k_then_sf16k sf16k_then_delete sf16k_then_rewrite sf1m_then_stat sf16k_x20_serial sf16k_x20_together',
 'big': 'upload_20m download_20m',
 'tree': 'copy_1m copy_5m copy_20k_over copytree_50 mkdir_3new mkdir_there',
 'real': 'connect_ls ls_12 ls_1000 ls_covers12 tags_x12 video_start seek_256k seq_256k_x20 readFile_5m range_64k stat stat_x100 rename delete write_20k reconnect_stat',
 'err': 'err_stat err_open err_read err_ls err_ls_file err_write_nodir err_rename_there err_rmdir_full',
 'use': 'open_big_folder covers_serial4 video_open ls_covers12 range_64k seek_256k write_20k',
 'busy': 'stat_during_sf ls_during_sf seek_during_sf stat_during_up',
 'rest': 'paused_sf1m paused_sf16k_x10 paused_sw_4m resumed_sf5m idle_sf1m',
}
G = {k: v.split() for k, v in G.items()}; G['all'] = sum(G.values(), [])
ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
ap.add_argument('profile', choices=['lan', 'wifi', 'far', 'wan', 'slow', 'phone', 'direct']); ap.add_argument('what', nargs='?', default='base')
ap.add_argument('--configs', default='1s,5s,1p,5p'); ap.add_argument('--sec', type=float, default=3); ap.add_argument('--min', type=int, default=2)
o = ap.parse_args()
BU = os.environ.get('BUILDS', 'old new').split()
names = sum([G.get(w, [w]) for w in o.what.split(',')], [])
DIRECT = '127.0.0.1:445'; host = os.environ['PERF_HOST']; settle = int(os.environ.get('SETTLE', 50)); RIG = os.environ.get('RIG'); EXE = '.exe' if os.name == 'nt' else ''
os.makedirs(f'{H}/out', exist_ok=True); os.makedirs(f'{H}/tmp', exist_ok=True)
log = f"{H}/out/{o.profile}-{o.what.replace(',', '+')[:40]}-{o.configs}-{BU[1]}-{time.strftime('%H%M%S')}.jsonl"

class Prog:
    def __init__(s, build, w, pip):
        s.err = open(f'{H}/out/{build}.stderr', 'a')
        cmd = [f'{H}/{build}/bundle/bin/perf{EXE}', host, DIRECT, w, pip, str(settle), f'{H}/tmp']
        if RIG: cmd = [f'{H}/rig.sh', 'run', f'/w/{build}/bundle/bin/perf', host, host, w, pip, str(settle), '/tmp']
        s.p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=s.err, text=True)
    def line(s):
        l = s.p.stdout.readline()
        if not l: raise SystemExit(f'program died, see {s.err.name}')
        return json.loads(l)
    def run(s, t, warm=0):
        s.p.stdin.write(f'{t} {warm}\n'); s.p.stdin.flush(); return s.line()
    def quit(s):
        s.p.stdin.write('quit\n'); s.p.stdin.flush()
        try: s.p.wait(30)
        except subprocess.TimeoutExpired: s.p.kill(); print('  !! program did not end in 30 s')

p95 = lambda v: sorted(v)[min(len(v) - 1, int(len(v) * .95))]
mem = lambda r: f"{st.median(r['peak_kb'])/1024:4.0f}+{st.median(r['grew_kb'])/1024:<4.1f}"
def pval(a, b, n=2000):
    rnd = random.Random(1); d = abs(st.median(a) - st.median(b)); z = a + b; k = 0
    for _ in range(n):
        rnd.shuffle(z); k += abs(st.median(z[:len(a)]) - st.median(z[len(a):])) >= d
    return (k + 1) / (n + 1)

out = open(log.replace('.jsonl', '.txt'), 'w')
def say(x): print(x, flush=True); out.write(x + '\n'); out.flush()
t0 = time.time(); say(f"{o.profile} {o.what}  load {os.getloadavg()[0]:.1f}")
say(f"{'conf':4} {'test':20} {'n':>3} | {'old med':>8} {'min':>8} {'p95':>8} | {'new med':>8} {'min':>8} {'p95':>8} | {'n/o':>5} {'cpu o':>6} {'cpu n':>6} {'n/o':>5} | {'mem o':>9} {'mem n':>9} MB")
with open(log, 'w') as f:
    for c in o.configs.split(','):
        pr = {b: Prog(b, c[:-1], '1' if c[-1] == 'p' else '0') for b in BU}
        for x in pr.values(): x.line()
        for t in names:
            bad = [f"{b}: {r['error']}" for b in pr for r in [pr[b].run(t, 1)] if 'error' in r]
            got = {b: {'ms': [], 'cpu': [], 'peak_kb': [], 'grew_kb': []} for b in pr}
            s = time.time(); rounds = 0
            while not bad and rounds < max(6, o.min) and (rounds < o.min or time.time() - s < o.sec):
                rounds += 1
                for b in ((BU[0], BU[1], BU[1], BU[0]) if rounds % 2 else (BU[1], BU[0], BU[0], BU[1])):
                    r = pr[b].run(t)
                    if 'error' in r: bad.append(f"{b}: {r['error']}"); break
                    for k in got[b]: got[b][k] += r[k] if isinstance(r[k], list) else [r[k]]
            f.write(json.dumps(dict(profile=o.profile, config=c, test=t, load=os.getloadavg()[0], errors=bad, **got)) + '\n'); f.flush()
            if bad: say(f'{c:4} {t:20} ERROR {bad}'); continue
            A, B = got[BU[0]], got[BU[1]]; a, b = A['ms'], B['ms']; q = st.median(b) / st.median(a); m = ''
            P = pval(a[:], b[:])
            if abs(q - 1) > .05 and P < .05: m = f"{'SLOWER' if q > 1 else 'faster'} p={P:.3f}"
            ca, cb = st.median(A['cpu']), st.median(B['cpu'])
            say(f"{c:4} {t:20} {len(a):3} | {st.median(a):8.1f} {min(a):8.1f} {p95(a):8.1f} | {st.median(b):8.1f} {min(b):8.1f} {p95(b):8.1f} | {q:5.2f} {ca:6.1f} {cb:6.1f} {cb/ca:5.2f} | {mem(A)} {mem(B)} {m}")
        for x in pr.values(): x.quit()
say(f'{time.time()-t0:.0f} s, load {os.getloadavg()[0]:.1f}, {log}')
