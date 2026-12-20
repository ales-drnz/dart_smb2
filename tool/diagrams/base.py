"""Shared drawing kit for the diagrams: the palette, the D canvas with its
helpers, and the check that keeps every free label clear of the rest.

The rules every diagram follows, so the seven read as one set in the
README and the guides, where each one is shown at the column's full width
(the same as mpv_audio_kit's):
- the canvas is W wide and keeps M clear on the left and the right;
- node titles 14, semibold; text 12; headings and lane titles 13,
  semibold; 11 only for axis ticks and inline code;
- main arrows 2.2, secondary 1.7; a label sits 12 above its arrow;
- corners: bands and lanes 14, nodes and panels 10, small parts 6;
- the closing caption is one centered line, 20 above the bottom edge;
- red only for errors and failures;
- every free label keeps at least CLEARANCE px from the arrows, the lines,
  the nodes and the other labels (an estimate of the text's box from its
  font size): D.check names the label that comes closer. Text inside a
  node, a segment or a chip is not a free label.
"""
import math, re

W = 960   # every diagram has the same width, so the text has the same size on the page
M = 20    # outer margin, left and right
CLEARANCE = 9

NAVY = '#0D2A75'
LIGHT_BLUE = '#A8EDFA'
SANS = "Noto Sans, system-ui, -apple-system, Segoe UI, sans-serif"
MONO = "Noto Sans Mono, ui-monospace, SFMono-Regular, Menlo, monospace"

# Inks that sit on a fill, never on the page ground.
ON_NAVY = '#C9DBFF'     # secondary text on navy
ON_APP = '#1D3F7E'      # secondary text on the light blue
INK2 = '#59636E'        # secondary text on the neutral fill
FAIL_INK = '#B42318'    # text on the soft red fill

PAL = {
    # ink: text inside neutral nodes, on their own fill. label, muted, line,
    # main, fail and band sit on the page ground, light or dark.
    'light': dict(ink='#1F2328', label='#6B7689', muted='#6B7689', line='#7D8796', main='#2F6FD6',
                  fail='#D1392B', failSoft='#FDE3E0', neutral='#E6EBF3', band='#7D8796'),
}


def esc(t):
    return t.replace('&', '&amp;').replace('<', '&lt;').replace('>', '&gt;')


def text_w(t, size=12, mono=False, weight=400):
    """Rough advance width of a Noto Sans or Noto Sans Mono run, enough to
    size chips and keep labels apart."""
    em = 0.6 if mono else 0.54
    return len(t) * size * em * (1.05 if weight >= 600 else 1)


class D:
    def __init__(self, name, h, theme, label, w=W):
        self.name, self.w, self.h, self.t, self.c = name, w, h, theme, PAL[theme]
        self.label = label
        self.body = []
        # For the clearance check: free labels (x0, y0, x1, y1, text, paths
        # to ignore), boxes (x0, y0, x1, y1, name) and polylines.
        self.labels, self.boxes, self.paths = [], [], []

    def add(self, s):
        self.body.append(s)

    def svg(self):
        c = self.c
        marks = ''.join(
            f'<marker id="m{n}" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="10" markerHeight="10" '
            f'markerUnits="userSpaceOnUse" orient="auto-start-reverse"><path d="M0,0 L10,5 L0,10 z" fill="{col}"/></marker>'
            for n, col in (('main', c['main']), ('sec', c['line']), ('fail', c['fail'])))
        return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {self.w} {self.h}" width="{self.w}" height="{self.h}" '
                f'role="img" aria-label="{esc(self.label)}">\n<defs>\n{marks}\n</defs>\n'
                + '\n'.join(self.body) + '\n</svg>\n')

    # ------------------------------------------------------------ the clearance check
    def _box(self, x0, y0, x1, y1, name):
        self.boxes.append((x0, y0, x1, y1, name))

    def _path(self, pts):
        self.paths.append([(float(x), float(y)) for x, y in pts])
        return len(self.paths) - 1

    def _label(self, x, y, t, anchor, size, mono, weight, ignore=(), group=None):
        w = text_w(t, size, mono, weight)
        x0 = {'middle': x - w / 2, 'start': x, 'end': x - w}[anchor]
        self.labels.append((x0, y - size * 0.78, x0 + w, y + size * 0.22, t, set(ignore), group))

    def check(self):
        """The labels closer than CLEARANCE to a line, a node or another
        label, as messages."""
        problems = []

        def box_gap(a, b):
            dx = max(b[0] - a[2], a[0] - b[2], 0)
            dy = max(b[1] - a[3], a[1] - b[3], 0)
            return math.hypot(dx, dy)

        def seg_gap(b, p, q):
            n = max(2, int(math.dist(p, q) / 2))
            return min(box_gap(b, (p[0] + (q[0] - p[0]) * i / n, p[1] + (q[1] - p[1]) * i / n) * 2)
                       for i in range(n + 1))

        for i, l in enumerate(self.labels):
            for b in self.boxes:
                if box_gap(l, b) < CLEARANCE:
                    problems.append(f'{self.name}: "{l[4]}" is {box_gap(l, b):.1f} px from node "{b[4]}"')
            for k, path in enumerate(self.paths):
                if k in l[5]:
                    continue
                for p, q in zip(path, path[1:]):
                    g = seg_gap(l, p, q)
                    if g < CLEARANCE:
                        problems.append(f'{self.name}: "{l[4]}" is {g:.1f} px from the line {p}->{q}')
                        break
            for m in self.labels[i + 1:]:
                # The lines of one block (a heading and its subtitle) sit close by design.
                if l[6] is not None and l[6] == m[6]:
                    continue
                if box_gap(l, m) < CLEARANCE:
                    problems.append(f'{self.name}: "{l[4]}" is {box_gap(l, m):.1f} px from "{m[4]}"')
        return problems

    # ------------------------------------------------------------ nodes and text
    # role: lib (navy), app (light blue), neutral, fail, ghost (dimmed text)
    def node(self, x, y, w, h, title, sub=None, role='lib', mono=True, r=10, sub2=None, size=14):
        c = self.c
        fill, tc, sc = {'lib': (NAVY, '#FFFFFF', ON_NAVY), 'app': (LIGHT_BLUE, NAVY, ON_APP),
                        'fail': (c['failSoft'], FAIL_INK, INK2), 'ghost': (c['neutral'], INK2, INK2),
                        'neutral': (c['neutral'], c['ink'], INK2)}[role]
        self.add(f'<rect x="{x - w / 2}" y="{y - h / 2}" width="{w}" height="{h}" rx="{r}" fill="{fill}"/>')
        self._box(x - w / 2, y - h / 2, x + w / 2, y + h / 2, title)
        lines = [s for s in (sub, sub2) if s]
        ty = y + 5 - 9 * len(lines)
        self.add(f'<text x="{x}" y="{ty}" text-anchor="middle" font-family="{MONO if mono else SANS}" font-size="{size}" font-weight="600" fill="{tc}">{esc(title)}</text>')
        for i, s in enumerate(lines):
            self.add(f'<text x="{x}" y="{ty + 19 + 16 * i}" text-anchor="middle" font-family="{SANS}" font-size="12" fill="{sc}">{esc(s)}</text>')

    def outline(self, x, y, w, h, r=10):
        """A hairline around a centered node, so a neutral node keeps its edge on a tinted band."""
        self.add(f'<rect x="{x - w / 2}" y="{y - h / 2}" width="{w}" height="{h}" rx="{r}" fill="none" '
                 f'stroke="{self.c["line"]}" stroke-opacity="0.6" stroke-width="1"/>')

    def text(self, x, y, t, anchor='middle', color='muted', size=12, mono=False, weight=400, free=True, ignore=(),
             group=None):
        col = self.c.get(color, color)
        self.add(f'<text x="{x}" y="{y}" text-anchor="{anchor}" font-family="{MONO if mono else SANS}" font-size="{size}" font-weight="{weight}" fill="{col}">{esc(t)}</text>')
        if free:
            self._label(x, y, t, anchor, size, mono, weight, ignore, group)

    def lines(self, x, y, ts, anchor='middle', step=17):
        """A block of plain lines, step apart."""
        g = object()
        for i, t in enumerate(ts):
            self.text(x, y + step * i, t, anchor=anchor, group=g)

    def heading(self, x, y, t, sub=None, anchor='start', mono=False):
        """A section or row heading, with an optional plain line under it."""
        g = object()
        self.text(x, y, t, anchor=anchor, color='label', size=13, mono=mono, weight=600, group=g)
        if sub:
            self.text(x, y + 17, sub, anchor=anchor, group=g)

    def caption(self, t):
        """The closing line under a diagram, centered."""
        self.text(self.w / 2, self.h - 20, t)

    def legend(self, x, y, t, kind='area', fill=None):
        """A swatch and its meaning. kind: area (a small filled square, in
        fill or the band's tint), line (a faint trace)."""
        c = self.c
        sw = 24 if kind == 'line' else 14
        if kind == 'line':
            self.add(f'<line x1="{x}" y1="{y - 4}" x2="{x + sw}" y2="{y - 4}" stroke="{c["line"]}" stroke-opacity="0.5" stroke-width="1.6"/>')
        else:
            self.rect(x, y - 11, sw, 14, fill or c['band'], op=1 if fill else 0.4, r=3)
        self.text(x + sw + 8, y, t, anchor='start')

    # ------------------------------------------------------------ lines
    def arrow(self, d, kind='main', dash=False, head=True, width=None, both=False):
        """kind: main (blue), sec (grey), fail (red). both puts a head at each end."""
        c = self.c
        col = {'main': c['main'], 'sec': c['line'], 'fail': c['fail']}[kind]
        w = width or (2.2 if kind == 'main' else 1.7)
        dsh = ' stroke-dasharray="5 5"' if dash else ''
        mk = f' marker-end="url(#m{kind})"' if head else ''
        if both:
            mk += f' marker-start="url(#m{kind})"'
        self.add(f'<path d="{d}" fill="none" stroke="{col}" stroke-width="{w}"{dsh}{mk}/>')
        return self._path(re.findall(r'[ML]\s*(-?[\d.]+)\s*,\s*(-?[\d.]+)', d))

    def rule(self, y):
        """A faint divider between two parts of a diagram, margin to margin."""
        self.add(f'<line x1="{M}" y1="{y}" x2="{self.w - M}" y2="{y}" stroke="{self.c["line"]}" stroke-opacity="0.35" stroke-width="1"/>')
        self._path([(M, y), (self.w - M, y)])

    def guide(self, x, y0, y1):
        """A dotted vertical marking a moment on a timeline."""
        self.add(f'<line x1="{x}" y1="{y0}" x2="{x}" y2="{y1}" stroke="{self.c["line"]}" stroke-width="1" '
                 f'stroke-dasharray="3 4"/>')
        return self._path([(x, y0), (x, y1)])

    def lifeline(self, x, y0, y1):
        self.add(f'<line x1="{x}" y1="{y0}" x2="{x}" y2="{y1}" stroke="{self.c["line"]}" stroke-width="1.2" '
                 f'stroke-dasharray="4 5"/>')
        return self._path([(x, y0), (x, y1)])

    def bracket(self, x0, x1, y, label=None, up=False, tick=6, weight=400, size=12):
        """A thin bracket along a span. Ticks point down at what it groups,
        label above; with up, ticks point up at what it measures, label below."""
        k = -tick if up else tick
        self.add(f'<path d="M{x0},{y + k} L{x0},{y} L{x1},{y} L{x1},{y + k}" fill="none" '
                 f'stroke="{self.c["line"]}" stroke-width="1.3"/>')
        p = self._path([(x0, y + k), (x0, y), (x1, y), (x1, y + k)])
        if label:
            ly = y + 17 if up else y - 9
            self.text((x0 + x1) / 2, ly, label, size=size, weight=weight,
                      color='label' if weight >= 600 else 'muted', ignore=(p,))

    # ------------------------------------------------------------ areas
    def rect(self, x, y, w, h, fill, r=0, op=1, stroke=None, sw=1.5, sop=1):
        st = f' stroke="{stroke}" stroke-width="{sw}" stroke-opacity="{sop}"' if stroke else ''
        self.add(f'<rect x="{x:.1f}" y="{y:.1f}" width="{w:.1f}" height="{h:.1f}" rx="{r}" fill="{fill}" fill-opacity="{op}"{st}/>')

    def band(self, x, y, w, h, title):
        """A tinted container with its name in the top left corner."""
        self.add(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="14" fill="{self.c["band"]}" fill-opacity="0.12"/>')
        self.text(x + 16, y + 24, title, anchor='start', color='label', size=13, weight=600)

    def lane(self, x, y, w, h, title, sub=None):
        """A swimlane: the band's tint, its name and a short subtitle on the left."""
        self.add(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="14" fill="{self.c["band"]}" fill-opacity="0.12"/>')
        g = object()
        self.text(x + 18, y + h / 2 - (2 if sub else -4), title, anchor='start', color='label', size=13, weight=600,
                  group=g)
        if sub:
            self.text(x + 18, y + h / 2 + 15, sub, anchor='start', group=g)

    def chip(self, x, y, t, w=None, size=12, mono=False, style='outline', h=28):
        """A pill centered on x. outline: one item of a list of cases; neutral
        and fail: a literal value."""
        c = self.c
        w = w or text_w(t, size, mono) + 24
        if style == 'outline':
            fill, op, tc = c['band'], 0.12, c['muted']
            st = f' stroke="{c["line"]}" stroke-opacity="0.55" stroke-width="1"'
        else:
            fill, op, tc = {'neutral': (c['neutral'], 1, c['ink']), 'fail': (c['failSoft'], 1, FAIL_INK)}[style]
            st = ''
        self.add(f'<rect x="{x - w / 2:.1f}" y="{y - h / 2}" width="{w:.1f}" height="{h}" rx="{h / 2}" fill="{fill}" '
                 f'fill-opacity="{op}"{st}/>')
        self._box(x - w / 2, y - h / 2, x + w / 2, y + h / 2, t)
        self.text(x, y + size * 0.36, t, size=size, mono=mono, color=tc, free=False)
        return w

    def seg(self, x0, x1, y, h, label, role='lib', mono=False, size=12, r=6):
        """A segment of a strip on a timeline: lib (navy), ghost (neutral),
        fail (soft red), app (light blue)."""
        c = self.c
        fill, tc = {'lib': (NAVY, '#FFFFFF'), 'ghost': (c['neutral'], INK2), 'fail': (c['failSoft'], FAIL_INK),
                    'app': (LIGHT_BLUE, NAVY)}[role]
        self.add(f'<rect x="{x0}" y="{y - h / 2}" width="{x1 - x0}" height="{h}" rx="{r}" fill="{fill}"/>')
        self._box(x0, y - h / 2, x1, y + h / 2, label or 'segment')
        if label:
            self.add(f'<text x="{(x0 + x1) / 2}" y="{y + size * 0.36:.1f}" text-anchor="middle" '
                     f'font-family="{MONO if mono else SANS}" font-size="{size}" font-weight="600" fill="{tc}">{esc(label)}</text>')

    # ------------------------------------------------------------ marks
    def dot(self, x, y, kind='main', r=4.5):
        col = {'main': self.c['main'], 'sec': self.c['line'], 'fail': self.c['fail']}[kind]
        self.add(f'<circle cx="{x}" cy="{y}" r="{r}" fill="{col}"/>')

    def badge(self, x, y, n, kind='main'):
        """A numbered step marker, for sequences."""
        self.dot(x, y, kind, r=11)
        self._box(x - 11, y - 11, x + 11, y + 11, f'badge {n}')
        self.add(f'<text x="{x}" y="{y + 4.2}" text-anchor="middle" font-family="{SANS}" font-size="12" '
                 f'font-weight="700" fill="#FFFFFF">{n}</text>')

    def cross(self, x, y, s=6, kind='line'):
        col = self.c[kind] if kind in self.c else kind
        self.add(f'<path d="M{x - s},{y - s} L{x + s},{y + s} M{x + s},{y - s} L{x - s},{y + s}" '
                 f'stroke="{col}" stroke-width="2.4" stroke-linecap="round"/>')
