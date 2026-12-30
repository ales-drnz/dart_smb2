"""screen.py run <rigs at once> [resume|again]: 0.8.2 against the candidate, every row on two connections of their own, the order swapped; a row slower on average goes on six more, alone.
OUT: the folder of the results (out/screen, on a Mac out/screen-mac). LINKS and TESTS, comma separated: only those, for a trial. SHARD=<i>/<n>: one part of the rows, for several machines.
screen.py read [-a]: the mean over the connections of the medians, and how many of them are slower."""
import sys,glob,os,subprocess,json,statistics as st,collections
from concurrent.futures import ThreadPoolExecutor as E
H=os.path.dirname(os.path.abspath(__file__)); os.chdir(H); D=os.environ.get('OUT') or ('out/screen-mac' if sys.platform=='darwin' else 'out/screen'); os.makedirs(D,exist_ok=True)
LINK=dict(wifi=('5','300mbit','1000',''),far=('20','100mbit','1000',''),lan=('0.2','1000mbit','20000',''),slow=('10','20mbit','256',''),loss=('5','100mbit','1000','0.5'))
PAIRS=[('wifi','4:1'),('far','4:1'),('lan','4:1'),('slow','4:1'),('loss','4:1'),('wifi','1:1'),('far','1:1'),('lan','1:1'),('wifi','5:1'),('far','5:1'),('slow','1:1'),('slow','5:1')]
def tests():
    out=subprocess.run(['python3','groups.py',*'real err busy base seq write big tree use'.split()],capture_output=True,text=True).stdout
    return list(dict.fromkeys(out.replace(',',' ').split()))+['ls5','readFile_20m','range_9m','range_during_rf','stat_during_rf','open_during_rf','index_100','read_1m','photos12_1m','photos4_1m','files8_5m','read1m_x6','read5m_x4','range2m_x6','range1m_x12','handles4_read1m']
def read():
    P=collections.defaultdict(list)
    for f in glob.glob(D+'/*.json'):
        n,w,o,_=os.path.basename(f).split('-',3)
        for l in open(f):
            r=json.loads(l); a,b=(st.median(x) for x in (r['d'][::-1] if o=='1' else r['d'])); P[(n,w,r['t'])].append((a,b))
    return P
def slow(v): a,b=(st.mean(x[k] for x in v) for k in (0,1)); return b/a>1.08 and b-a>.3
def run(j):
    i,n,w,o,T,rounds=j; r,rate,q,lo=LINK[n]; v=[f'v82:{w}',f'new:{w}']; v=v[::-1] if o else v
    e={**os.environ,'QL':q,'LOSS':lo,'T':os.environ.get('T','300'),'RAW':f"{H}/{D}/{n}-{w.replace(':','')}-{o}-{i}.json"}
    subprocess.run(['./multi.sh',f's{i}',' '.join(v),'300',r,rate,','.join(T),str(rounds)],env=e,capture_output=True)
if sys.argv[1]=='run':
    if 'again' not in sys.argv and 'resume' not in sys.argv:
     for f in glob.glob(D+'/*'): os.remove(f)
    T=tests() if 'again' not in sys.argv else []; J=[]
    if os.environ.get('TESTS'): T=os.environ['TESTS'].split(',')
    if os.environ.get('LINKS'): PAIRS=[p for p in PAIRS if p[0]+'-'+p[1][0] in os.environ['LINKS'].split(',')]
    for n,w in PAIRS:
        for i in range(0,len(T),8):
            for o in (0,1): J.append((len(J),n,w,o,T[i:i+8],2))
    i,n=map(int,os.environ.get('SHARD','0/1').split('/')); J=[j for j in J if j[0]//2%n==i]; W=[(j[1],j[2].replace(':',''),t) for j in J for t in j[4]]
    if 'resume' in sys.argv: J=[j for j in J if not os.path.exists(f"{D}/{j[1]}-{j[2].replace(':','')}-{j[3]}-{j[0]}.json")]
    print(len(J),'jobs',flush=True)
    with E(int(sys.argv[2])) as e: list(e.map(run,J))
    open(D+'/first','w').close()
    S=[k for k,v in read().items() if slow(v)]; print('again',len(S),flush=True)
    J=[(1000+1000*i+10*x+y,k[0],k[1][0]+':'+k[1][1],y%2,[k[2]],3) for x,k in enumerate(S) for y in range(8)]
    with E(int(sys.argv[2])) as e: list(e.map(run,J))
    open(D+'/done','w').close(); P=read(); M=[f'{a} {b} {t}' for a,b,t in dict.fromkeys(W) if len(P.get((a,b,t),[]))<2]
    if M: sys.exit('missing or failed: '+', '.join(M))
else:
    P=read(); c=0
    for (n,w,t),v in sorted(P.items()):
        a,b=(st.mean(x[k] for x in v) for k in (0,1)); s=slow(v); c+=s
        if s or b/a<.8 or '-a' in sys.argv: print(f"{n:5}{w} {t:20}{a:8.1f}{b:8.1f} {b/a:5.2f}  {sum(y>x*1.05 for x,y in v)}/{len(v)} slower {'SLOW' if s else ''}")
    print(len(P),'rows',c,'slow')
