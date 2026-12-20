"""The sequences and decisions: reconnect, reconnect_changes."""
from base import D, LIGHT_BLUE

BAR = (220, 340)  # the reconnect, on the pool's lifeline: from the loss to ready


def reconnect(t):
    d = D('reconnect', 590, t, 'A reconnect: the worker loses its connection, the pool spawns and connects a new '
          'worker in its place, sends the call again, and the result reaches your code')
    cols = {'you': 140, 'pool': 400, 'old': 640, 'new': 840}
    for k, name, role in (('you', 'Your code', 'app'), ('pool', 'Smb2Pool', 'lib'), ('old', 'worker 2', 'lib'),
                          ('new', 'new worker 2', 'lib')):
        d.node(cols[k], 50, 180, 48, name, role=role, mono=k != 'you')
    d.lifeline(cols['you'], 78, 540)
    d.lifeline(cols['pool'], 78, 540)
    d.lifeline(cols['old'], 78, 226)
    d.cross(cols['old'], 240, kind='line')
    d.lifeline(cols['new'], 78, 540)
    # The pool holds the reconnect for every call that fails meanwhile.
    d.rect(cols['pool'] - 6, BAR[0] - 4, 12, BAR[1] - BAR[0] + 8, LIGHT_BLUE, r=4, stroke=d.c['main'], sw=1.4)
    steps = [('you', 'pool', 120, 'stat(path)', 'main', True),
             ('pool', 'old', 170, 'request', 'main', False),
             ('old', 'pool', 220, 'connection lost', 'fail', False),
             ('pool', 'new', 290, 'spawn and connect', 'main', False),
             ('new', 'pool', 340, 'ready', 'sec', False),
             ('pool', 'new', 400, 'stat(path), again', 'main', True),
             ('new', 'pool', 450, 'Smb2Stat', 'sec', True),
             ('pool', 'you', 500, 'Smb2Stat', 'sec', True)]
    for n, (a, b, y, label, kind, mono) in enumerate(steps, 1):
        xa, xb = cols[a], cols[b]
        right = xb > xa
        # Arrows leave a lifeline at the line, or the bar's edge while the bar
        # is drawn, and stop short of the target for the head.
        def edge(k):
            return 6 if k == 'pool' and BAR[0] <= y <= BAR[1] else 0
        x0 = xa + (edge(a) if right else -edge(a))
        x1 = xb - (edge(b) + 8 if right else -(edge(b) + 8))
        d.arrow(f'M{x0},{y} L{x1},{y}', kind=kind)
        bx = min(xa, xb) + 44
        d.badge(bx, y - 20, n, kind=kind)
        d.text(bx + 22, y - 16, label, anchor='start', mono=mono, color='label')
    d.lines(380, 272, ['calls that fail meanwhile', 'share this reconnect'], anchor='end')
    d.caption('Reads, listings, metadata and writes at an offset are repeated; '
              'open handles are reopened before their next call.')
    return d


def reconnect_changes(t):
    d = D('reconnect_changes', 330, t, 'A change of the tree after a reconnect: the pool looks at the share; done, '
          'the call succeeds; not done, it is sent again once; otherwise, the error reaches you')
    y = 76
    d.node(170, y, 260, 60, 'rename(a, b)', 'the connection drops', role='fail')
    d.node(480, y, 220, 60, 'reconnect', 'a new worker')
    d.node(790, y, 260, 60, 'look at the share', 'is the change there?', role='neutral', mono=False)
    d.arrow(f'M300,{y} L366,{y}', kind='fail')
    d.arrow(f'M590,{y} L656,{y}')
    yb, yo = 150, 236
    d.arrow(f'M790,106 L790,{yb} L170,{yb} L170,{yo - 31}', kind='sec')
    d.arrow(f'M480,{yb} L480,{yo - 31}', kind='sec')
    d.arrow(f'M790,{yb} L790,{yo - 31}', kind='sec')
    for x, lab in ((170, 'b there, a gone'), (480, 'a there, b not'), (790, 'anything else')):
        d.text(x + 12, 186, lab, anchor='start')
    d.node(170, yo, 260, 60, 'succeeds', 'done before the drop', mono=False)
    d.node(480, yo, 220, 60, 'sent again', 'once, on the new worker', mono=False)
    d.node(790, yo, 260, 60, 'the error reaches you', 'or a change of case', role='fail', mono=False)
    d.caption('The same for mkdir, rmdir and deleteFile. link and symlink are not repeated.')
    return d
