"""Generates the package icon (imgs/dart_smb2.png) and the diagrams in
imgs/diagrams, as PNG only, in the style of mpv_audio_kit's.

The branding is flat colors: the icon's blue plate with a white glyph, and
light blue for your code in the diagrams.
Library nodes take the navy and your code's nodes the light blue. The
PNGs are transparent, so they sit on the page's own ground: text inside a
node relies on the node's fill, and the free text, arrows and bands use mid
tones that read on white and on GitHub's dark ground alike. The SVGs are
drawn in a temporary directory and exported at 2x with rsvg-convert.

The drawing kit is in base.py: the palette, the canvas with its helpers,
the rules every diagram follows (one width, the type sizes, the arrow
weights, the radii, the closing caption) and the clearance check, which
fails the script and names any free label that comes closer than
CLEARANCE px to a line, a node or another label. The diagrams are grouped
by kind: system.py the parts and the life of the pool (architecture,
pool_lifecycle), flows.py the sequences and decisions (reconnect,
reconnect_changes), timelines.py what happens over time (streaming,
short_calls, idle_check).

Run from the repository root: python3 tool/diagrams/generate.py
"""
import os, subprocess, sys, tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from base import CLEARANCE, NAVY  # noqa: E402
from flows import reconnect, reconnect_changes  # noqa: E402
from system import architecture, pool_lifecycle  # noqa: E402
from timelines import idle_check, short_calls, streaming  # noqa: E402

OUT = os.path.join('imgs', 'diagrams')
ICON = os.path.join('imgs', 'dart_smb2.png')
# The icon's glyph: white on the blue disc. The diagrams keep the light
# blue, which also reads on a light page, where white would vanish.
GLYPH = '#FFFFFF'
DISC = '#01579B'  # the blue of the Dart logo


def icon_svg():
    """The package icon: an S drawn as two opposite arrows, white on a full
    navy disc.

    The glyph is 600 px tall, the height of mpv_audio_kit's tallest bar
    (0.86 x 700 = 602). It is symmetric under a half turn around its own
    origin, so it is centred by putting that point on the disc's centre:
    the point every rotation-symmetric shape balances on, which neither the
    bounding box nor the ink's weight can pull off-centre for this shape.
    The script checks it on the PNG (see check_icon)."""
    s = ('M-180,-250 L190,-250 L190,-300 L290,-200 L190,-100 L190,-150 L-130,-150 L-130,-50 '
         'L180,-50 A50,50 0 0 1 230,0 L230,200 A50,50 0 0 1 180,250 '
         'L-190,250 L-190,300 L-290,200 L-190,100 L-190,150 L130,150 L130,50 '
         'L-180,50 A50,50 0 0 1 -230,0 L-230,-200 A50,50 0 0 1 -180,-250 Z')
    return ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024" '
            'role="img" aria-label="dart_smb2">\n'
            f'<circle cx="512" cy="512" r="512" fill="{DISC}"/>\n'
            f'<path transform="translate(512 512)" d="{s}" fill="{GLYPH}"/>\n</svg>\n')


def check_icon(png):
    """The white glyph's box on the PNG: its centre on the disc's and its
    height, and the glyph unchanged by a half turn."""
    import zlib, struct
    data = open(png, 'rb').read()
    w, h = struct.unpack('>II', data[16:24])
    idat, pos = b'', 8
    while pos < len(data):
        ln, = struct.unpack('>I', data[pos:pos + 4]); kind = data[pos + 4:pos + 8]
        if kind == b'IDAT':
            idat += data[pos + 8:pos + 8 + ln]
        pos += 12 + ln
    raw, bpp = zlib.decompress(idat), 4
    rows, prev, stride = [], bytearray(w * bpp), w * bpp
    for y in range(h):
        f, line = raw[y * (stride + 1)], bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
        for i in range(stride):
            a = line[i - bpp] if i >= bpp else 0
            b, c = prev[i], prev[i - bpp] if i >= bpp else 0
            if f == 1: line[i] = (line[i] + a) & 255
            elif f == 2: line[i] = (line[i] + b) & 255
            elif f == 3: line[i] = (line[i] + (a + b) // 2) & 255
            elif f == 4:
                p = a + b - c; pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                line[i] = (line[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        rows.append(line); prev = line
    white = [[rows[y][x * 4] > 128 and rows[y][x * 4 + 2] > 128 and rows[y][x * 4 + 3] > 128 for x in range(w)] for y in range(h)]
    ys = [y for y in range(h) if any(white[y])]
    xs = [x for x in range(w) if any(white[y][x] for y in ys)]
    cx, cy = (xs[0] + xs[-1] + 1) / 2, (ys[0] + ys[-1] + 1) / 2
    area = sum(map(sum, white))
    asym = sum(white[y][x] != white[h - 1 - y][w - 1 - x] for y in range(h) for x in range(w))
    return cx, cy, ys[-1] - ys[0] + 1, asym, area


ALL = [architecture, pool_lifecycle, reconnect, reconnect_changes, streaming, short_calls, idle_check]

problems = []
os.makedirs(OUT, exist_ok=True)
with tempfile.TemporaryDirectory() as tmp:
    for f in ALL:
        d = f('light')
        problems += d.check()
        svg = os.path.join(tmp, f'{d.name}.svg')
        with open(svg, 'w') as fh:
            fh.write(d.svg())
        png = os.path.join(OUT, f'{d.name}.png')
        subprocess.run(['rsvg-convert', '-z', '2', svg, '-o', png], check=True)
    svg = os.path.join(tmp, 'icon.svg')
    with open(svg, 'w') as fh:
        fh.write(icon_svg())
    subprocess.run(['rsvg-convert', svg, '-o', ICON], check=True)
cx, cy, height, asym, area = check_icon(ICON)
print(f'Icon {ICON}: glyph box centre ({cx}, {cy}), {height} px tall, '
      f'{asym} of {area} glyph px differ under a half turn')
# Only edge pixels may differ: the antialiasing of the arcs is not exactly
# symmetric. 0.3% of the glyph's area allows that and nothing more.
if abs(cx - 512) > 1 or abs(cy - 512) > 1 or abs(height - 600) > 2 or asym > area * 0.003:
    problems.append('icon: the glyph is not centred, 600 px tall and half-turn symmetric')
if problems:
    print('\n'.join(problems), file=sys.stderr)
    sys.exit(1)
print('Icon written to', ICON, 'and', len(ALL), 'diagrams to', OUT,
      f'(every label at least {CLEARANCE} px clear)')
