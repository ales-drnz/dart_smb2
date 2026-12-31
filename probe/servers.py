"""servers.py <link> <workers:piped> <tests|all> <orders> <rounds>: 0.8.2 (old) against the candidate (new) on the server
of this machine, eight tests on each connection, once for every order (a string of 0 and 1). Raw medians in out/."""
import sys,os,subprocess
H=os.path.dirname(os.path.abspath(__file__)); os.chdir(H); os.makedirs('out',exist_ok=True)
link,c,T,orders,rounds=sys.argv[1:]
if T=='all':
    sys.argv=['screen.py','none']; src=open('screen.py').read(); ns={'__file__':H+'/screen.py'}
    exec(src[:src.index('def read()')].replace("'python3'",'sys.executable'),ns); T=ns['tests']()
else: T=T.split(',')
for i in range(0,len(T),8):
    for k,o in enumerate(orders):
        v=[f'old:{c}',f'new:{c}']; v=v[::-1] if o=='1' else v
        e={**os.environ,'RAW':f"{H}/out/{link}-{c.replace(':','')}-{o}-{i+k}.json"}
        try: subprocess.run([sys.executable,'multi.py',' '.join(v),','.join(T[i:i+8]),rounds,'300'],env=e,timeout=900)
        except subprocess.TimeoutExpired: print('ERROR timeout',v,T[i:i+8],flush=True)
