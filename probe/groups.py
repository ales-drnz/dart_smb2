import sys
s=open('run.py').read(); exec(s[s.index('G = {'):s.index("G = {k:")]); print(','.join(','.join(G[k].split()) for k in sys.argv[1:]))
