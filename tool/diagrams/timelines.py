"""The diagrams over time: streaming, short_calls, idle_check."""
from base import D, M, NAVY


def streaming(t):
    d = D('streaming', 420, t, 'Reading a file in chunks: a loop of readFromHandle leaves the worker idle while you '
          'handle each chunk; streamFile opens with the first chunk and keeps the next reads queued')
    X0, u, N = 250, 42, 5

    def seg(a, b, y, lab, role='lib'):
        d.seg(X0 + a * u, X0 + b * u - 3, y, 28, lab, role=role)

    def section(hy, name, sub):
        d.heading(M, hy, name, sub=sub, mono=True)
        d.text(X0 - 16, hy + 48, 'worker', anchor='end', color='label', weight=600)
        d.text(X0 - 16, hy + 86, 'your isolate', anchor='end', color='label', weight=600)
        return hy + 44, hy + 82

    # A loop of readFromHandle: the worker waits while the chunk is handled.
    wy, iy = section(40, 'readFromHandle', 'in a loop, after openFile')
    seg(0, 1, wy, 'open')
    x = 1
    for i in range(1, N + 1):
        seg(x, x + 2, wy, str(i))
        seg(x + 2, x + 3, iy, str(i), 'ghost')
        x += 3
    end_loop, loop_iy = x, iy
    d.rule(160)
    # streamFile: the open brings chunk 1, the next reads wait queued.
    wy, iy = section(192, 'streamFile', 'one handle, reads kept ahead')
    seg(0, 2, wy, 'open + 1')
    for i in range(2, N + 1):
        seg(2 * i - 2, 2 * i, wy, str(i))
    for i in range(1, N + 1):
        seg(2 * i, 2 * i + 1, iy, str(i), 'ghost')
    end_s = 2 * N + 1
    by = iy + 34
    d.guide(X0 + end_s * u, iy + 18, by)
    d.guide(X0 + end_loop * u, loop_iy + 18, by)
    d.bracket(X0 + end_s * u, X0 + end_loop * u - 3, by, 'the time the reads ahead save', up=True)
    d.legend(X0, 366, 'a request on the worker', fill=NAVY)
    d.legend(X0 + 240, 366, 'you handle the chunk', fill=d.c['neutral'])
    d.caption('downloadToFile reads the same way, writes to a temporary file and renames it into place at the end.')
    return d


def short_calls(t):
    d = D('short_calls', 390, t, 'A stat during a stream: behind the queued reads when it lands on the streaming '
          'worker, at once on an interactive worker, between the sub-reads on a pipelined one')
    X0, u = 250, 48
    gx = X0 + u
    g = d.guide(gx, 52, 340)
    d.text(gx, 42, 'stat()', mono=True, ignore=(g,))
    # workers: 1, or every worker busy: the stat waits for the queued reads.
    d.heading(M, 86, 'workers: 1', sub='or every worker busy', mono=True)
    y = 92
    for i, a in enumerate((0, 4, 8)):
        d.seg(X0 + a * u, X0 + (a + 4) * u - 3, y, 30, f'chunk {i + 2}')
    d.seg(X0 + 12 * u, X0 + 13 * u - 3, y, 30, 'stat', role='ghost')
    d.bracket(gx, X0 + 13 * u - 3, y + 27, 'the stat waits for the reads queued before it', up=True)
    # interactiveWorkers: 1: the stat goes to a worker of its own.
    d.heading(M, 190, 'interactiveWorkers: 1', sub='a worker of its own, the default', mono=True)
    y = 186
    for i, a in enumerate((0, 4, 8)):
        d.seg(X0 + a * u, X0 + (a + 4) * u - 3, y, 24, f'chunk {i + 2}')
    d.seg(gx, gx + u - 3, y + 32, 24, 'stat', role='ghost')
    d.text(gx + u + 12, y + 36, 'on the interactive worker, answered at once', anchor='start')
    # pipelined: sub-reads in flight together, the stat sent between them.
    d.heading(M, 284, 'pipelined: true', sub='experimental', mono=True)
    for k, y in enumerate((268, 282, 296)):
        a = k * 0.6
        while a < 12:
            d.seg(X0 + a * u, X0 + min(a + 1.5, 12) * u - 3, y, 9, '', r=4.5)
            a += 1.8
    d.seg(gx, gx + 1.5 * u - 3, 322, 24, 'stat', role='ghost')
    d.text(gx + 1.5 * u + 12, 326, 'sent between the sub-reads, waits only for the replies in the window',
           anchor='start')
    d.caption('A sync worker serves one request at a time; a pipelined one keeps reads, writes, listings '
              'and stats in flight together.')
    return d


def idle_check(t):
    d = D('idle_check', 290, t, 'The first call after a pause on a line that died: without idleCheck it waits its '
          'timeout before the reconnect; with idleCheck an echo gives up after 5 seconds at most')
    X0, u = 250, 40
    gx = X0 + 5 * u
    g = d.guide(gx, 50, 222)
    d.text(gx, 40, 'stat()', mono=True, ignore=(g,))

    def row(y, segs, span, label):
        for a, b, lab, role in segs:
            d.seg(X0 + a * u, X0 + b * u - 3, y, 30, lab, role=role)
        d.bracket(gx, X0 + span * u - 3, y + 27, label, up=True)

    d.heading(M, 70, 'idleCheck', sub='off', mono=True)
    row(76, [(0, 5, 'idle, the device sleeps', 'ghost'), (5, 12, 'the stat waits its timeout', 'fail'),
             (12, 14, 'reconnect', 'lib'), (14, 16, 'stat again', 'lib')], 16, 'timeout + reconnect')
    d.rule(142)
    d.heading(M, 178, 'idleCheck', sub='1 minute, the default', mono=True)
    row(184, [(0, 5, 'idle, the device sleeps', 'ghost'), (5, 8.5, 'echo, 5 s at most', 'fail'),
              (8.5, 10.5, 'reconnect', 'lib'), (10.5, 12.5, 'stat', 'lib')], 12.5, '5 s + reconnect')
    d.caption('The worst case, a line that died silently. Idle workers are also checked on a timer, '
              'often before the call.')
    return d
