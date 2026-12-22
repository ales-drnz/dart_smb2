"""The parts of the pool and its life: architecture, pool_lifecycle."""
from base import D, M, W


def architecture(t):
    d = D('architecture', 520, t, 'Architecture: your code calls Smb2Pool, which sends each call to the least busy '
          'of its worker isolates; each worker runs an Smb2Client with its own connection to the SMB server')
    d.lane(M, 20, W - 2 * M, 120, 'Your isolate', 'any, the UI one too')
    d.node(330, 80, 230, 60, 'Your code', 'widgets, services', role='app', mono=False)
    d.node(720, 80, 300, 60, 'Smb2Pool', 'least busy worker first')
    d.arrow('M449,72 L566,72')
    d.text(507, 60, 'calls')
    d.arrow('M566,92 L453,92', kind='sec')
    d.text(507, 115, 'results')
    d.lane(M, 172, W - 2 * M, 150, 'Worker isolates', 'Smb2Client, one connection')
    xs = (320, 510, 700)
    subs = (('worker 1', 'interactive: stat, listings'), ('worker 2', 'reads, writes, streams'),
            ('worker N', 'reads, writes, streams'))
    for x, (n, s) in zip(xs, subs):
        d.node(x, 262, 180, 60, n, s)
    d.node(865, 262, 126, 60, 'watch()', 'its own isolate', role='neutral')
    d.outline(865, 262, 126, 60)
    d.arrow('M720,110 L720,156 L320,156 L320,228')
    d.arrow('M510,156 L510,228')
    d.arrow('M700,156 L700,228')
    d.arrow('M720,156 L865,156 L865,228', kind='sec', dash=True)
    d.lane(M, 354, W - 2 * M, 112, 'Server', 'SMB2 or SMB3')
    d.node(570, 410, 680, 60, 'SMB server', 'Samba, Windows, a NAS', role='neutral', mono=False)
    for x in xs + (865,):
        d.arrow(f'M{x},296 L{x},376', kind='sec', both=True)
    d.caption('One worker is kept for the short calls, which use the others too while no transfer '
              'runs there. A lost connection gets a new worker.')
    return d


def pool_lifecycle(t):
    d = D('pool_lifecycle', 230, t, 'Pool lifecycle: connect starts the workers in parallel and throws when one fails; '
          'calls come from the isolate that connected it; disconnect lets sent requests finish, closes the files and logs off')
    y = 70
    d.node(160, y, 260, 60, 'Smb2Pool.connect()', 'workers connect in parallel')
    d.node(480, y, 260, 60, 'calls', 'from your isolate, many at once', role='app', mono=False)
    d.node(800, y, 260, 60, 'disconnect()', 'sent requests finish, files close')
    d.arrow(f'M292,{y} L346,{y}')
    d.arrow(f'M612,{y} L666,{y}')
    d.arrow(f'M160,{y + 30} L160,{y + 80}', kind='fail')
    d.node(160, 180, 260, 56, 'connect throws', 'a worker failed, the others closed', role='fail', mono=False)
    d.lines(800, 132, ['the watches end first, then the logoff;', 'a worker busy after 5 s is killed'])
    return d
