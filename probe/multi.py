#!/usr/bin/env python3
"""multi.py "<build>:<workers>:<piped> ..." <tests> <rounds> <settle ms>: several variants in turn on one link (RIG, PERF_HOST); the first is the reference."""
import sys, json, os, subprocess, statistics as st
H=os.path.dirname(os.path.abspath(__file__)); V=sys.argv[1].split(); T=sys.argv[2].split(','); N=int(sys.argv[3]); S=sys.argv[4]; host=os.environ['PERF_HOST']
P={}; os.makedirs(f'{H}/tmp',exist_ok=True)
for v in V:
    b,w,p=v.split(':'); P[v]=subprocess.Popen(([f'{H}/rig.sh','run',f'/w/{b}/bundle/bin/perf',host,host,w,p,S,'/tmp'] if os.environ.get('RIG') else [f'{H}/{b}/bundle/bin/perf'+('.exe' if os.name=='nt' else ''),host,'127.0.0.1:445',w,p,S,f'{H}/tmp']),stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=None if os.name=='nt' else subprocess.DEVNULL,text=True)
    if not P[v].stdout.readline(): sys.exit(f'{v} did not start') # one after the other: the first makes the folder both read
def run(v,t,w):
    P[v].stdin.write(f'{t} {w}\n'); P[v].stdin.flush(); return json.loads(P[v].stdout.readline())
print(f"{'':20}"+''.join(f'{v:>16}' for v in V),flush=True)
import random
last=None
def order(i): # at random, never the same one twice in a row: that one would find its connections still warm
    global last
    while True:
        o=random.sample(V,len(V))
        if len(V)<3 or o[0]!=last: break
    if len(V)==2: o=V
    last=o[-1]; return o
for t in T:
    d={v:[] for v in V}; c={v:[] for v in V}; e=''
    for v in V:
        r=run(v,t,1); e+=f" {v}: {r['error']}" if 'error' in r else ''
    for i in range(N):
        if e: break
        for v in order(i): r=run(v,t,0); d[v]+=r.get('ms',[]); c[v]+=r.get('cpu',[])
    if e: print(t,'ERROR',e[:200]); continue
    if os.environ.get('CPU'): print(f'{t:20}'+''.join(f'{st.median(d[v]):9.1f} ms cpu {st.median(c[v]):6.1f} ' for v in V),flush=True); continue
    if os.environ.get('RAW'): open(os.environ['RAW'],'a').write(json.dumps({'t':t,'d':[d[v] for v in V]})+'\n')
    m=[st.median(d[v]) for v in V]; print(f'{t:20}'+''.join(f'{x:9.1f} {x/m[0]:5.2f} ' for x in m),flush=True)
for v in V: P[v].stdin.write('quit\n'); P[v].stdin.flush()
