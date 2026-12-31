"""Variants of how the pool chooses a connection."""
import sys
f = 'lib/src/pool/dispatcher.dart'
s = open(f).read()
a = '    if (best == null || !_hasReadiest(best, request)) return best;\n'
assert s.count(a) == 1
b = '    final ready = equals[readiest([for (final s in equals) s.worker.lastWork])];\n'
assert s.count(b) == 1
v = sys.argv[1]
if v == 'pick-alone':      # the choice only for a call with nothing else on its way
    s = s.replace(a, a + '    if (_slots.any((s) => s.load > 0)) return best;\n')
elif v == 'pick-last':     # the one used last, also after a burst
    s = s.replace(b, """    var li = 0;
    for (var i = 1; i < equals.length; i++) {
      if (equals[i].worker.lastWork.to.isAfter(equals[li].worker.lastWork.to)) li = i;
    }
    final ready = equals[li];
""")
elif v == 'pick-list':     # the choice for listings and ranges, not for whole files
    s = s.replace('      request is! OpenWrite;\n', '      request is! OpenWrite &&\n      request is! ReadFile;\n')
else:
    raise SystemExit(v)
open(f, 'w').write(s)
