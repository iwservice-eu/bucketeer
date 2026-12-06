#!/usr/bin/env python3
"""Bucketeer app icon generator — concept A "Handle & Layers".

Single source of truth for the icon geometry. Regenerates everything in Resources/AppIcon:

    python3 Resources/AppIcon/tools/build_icon.py

Needs: python3, swiftc (Command Line Tools), iconutil. Optional: Icon Composer's `ictool`
(inside Xcode.app) to render the Liquid Glass previews from AppIcon.icon.

Coordinate systems
  * FULL  — Icon Composer canvas, 1024 x 1024, full bleed. The system applies the icon shape.
            Used by background.svg / vessel.svg / handle.svg and AppIcon.icon/Assets.
  * GRID  — classic macOS icon grid: 824 x 824 body centred in the 1024 canvas (100 px margin
            for the shadow). Used by AppIcon-1024*.svg and the .icns bitmaps.
  GRID = FULL scaled by 824/1024 about the canvas centre.
"""
import json, os, shutil, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.dirname(HERE)
C = 512.0
BODY = 824.0
K = BODY / 1024.0            # FULL -> GRID scale
RADIUS = 185.4               # body corner radius on the classic grid

LIGHT = ("#5AD4FF", "#0B5FE6")
DARK = ("#35383F", "#0D0E11")

# ---------------------------------------------------------------- geometry (FULL canvas units)
# Mark: tall thin bail handle over three tapering slabs. Proportions chosen so that it does not
# read as a basket: the handle is narrower than the rim and taller than a semicircle, its stroke
# is thin against the slabs, and every slab steps in by a constant amount with slanted sides
# that share one taper line.
MASTER = dict(
    cy_shift=0.0,
    handle=dict(a=264.0, b=290.0, leg=0.0, w=30.0, top=204.0),    # centre-line half width, rise, straight leg, stroke, top of centre line
    handle_gap=-53.0,                                              # handle cap -> rim top (negative: the ends sit inside the rim)
    slabs=[  # top width, bottom width, height, corner radius
        dict(wt=596.0, wb=580.0, h=76.0, r=34.0),
        dict(wt=476.0, wb=436.0, h=112.0, r=48.0),
        dict(wt=344.0, wb=304.0, h=112.0, r=48.0),
    ],
    gap=28.0,
)

def f(v):
    s = "%.2f" % v
    return s.rstrip("0").rstrip(".") if "." in s else s

class X:
    """Affine helper: uniform scale about the canvas centre plus pixel snapping."""
    def __init__(self, k=1.0): self.k = k
    def x(self, v): return C + (v - C) * self.k
    def y(self, v): return C + (v - C) * self.k
    def l(self, v): return v * self.k

def slab_path(t, cx, y0, wt, wb, h, r):
    import math
    pts = [(cx - wt / 2, y0), (cx + wt / 2, y0), (cx + wb / 2, y0 + h), (cx - wb / 2, y0 + h)]
    n = len(pts); d = []
    for i in range(n):
        p0, p1, p2 = pts[i - 1], pts[i], pts[(i + 1) % n]
        v1 = (p0[0] - p1[0], p0[1] - p1[1]); v2 = (p2[0] - p1[0], p2[1] - p1[1])
        l1 = math.hypot(*v1); l2 = math.hypot(*v2)
        ang = math.acos((v1[0] * v2[0] + v1[1] * v2[1]) / (l1 * l2))
        dist = r / math.tan(ang / 2)
        a = (p1[0] + v1[0] / l1 * dist, p1[1] + v1[1] / l1 * dist)
        b = (p1[0] + v2[0] / l2 * dist, p1[1] + v2[1] / l2 * dist)
        d.append("%s%s %s" % ("M" if i == 0 else "L", f(t.x(a[0])), f(t.y(a[1]))))
        d.append("A%s %s 0 0 1 %s %s" % (f(t.l(r)), f(t.l(r)), f(t.x(b[0])), f(t.y(b[1]))))
    return "".join(d) + "Z"

def handle_path(t, cx, top, a, b, leg, w):
    yc = top + b; yl = yc + leg; hw = w / 2
    P = lambda x, y: "%s %s" % (f(t.x(x)), f(t.y(y)))
    R = lambda rx, ry: "%s %s" % (f(t.l(rx)), f(t.l(ry)))
    return ("M" + P(cx - a - hw, yl) + "L" + P(cx - a - hw, yc)
            + "A" + R(a + hw, b + hw) + " 0 0 1 " + P(cx + a + hw, yc) + "L" + P(cx + a + hw, yl)
            + "A" + R(hw, hw) + " 0 0 1 " + P(cx + a - hw, yl) + "L" + P(cx + a - hw, yc)
            + "A" + R(a - hw, b - hw) + " 0 0 0 " + P(cx - a + hw, yc) + "L" + P(cx - a + hw, yl)
            + "A" + R(hw, hw) + " 0 0 1 " + P(cx - a - hw, yl) + "Z")

def mark(spec, t):
    """Returns {'handle','rim','middle','bottom'} path data for a spec, transformed by t."""
    h = spec["handle"]; sh = spec.get("cy_shift", 0.0)
    out = {"handle": handle_path(t, C, h["top"] + sh, h["a"], h["b"], h["leg"], h["w"])}
    y = h["top"] + sh + h["b"] + h["leg"] + h["w"] / 2 + spec["handle_gap"]
    for name, s in zip(("rim", "middle", "bottom"), spec["slabs"]):
        out[name] = slab_path(t, C, y, s["wt"], s["wb"], s["h"], s["r"])
        y += s["h"] + spec["gap"]
    return out

def extent(spec):
    h = spec["handle"]; top = h["top"] - h["w"] / 2
    bottom = h["top"] + h["b"] + h["leg"] + h["w"] / 2 + spec["handle_gap"] + sum(s["h"] for s in spec["slabs"]) + 2 * spec["gap"]
    return top, bottom

def squircle(x, y, w, r):
    """Continuous-corner rounded square (the macOS icon body)."""
    c = [1.528665, 1.08849296, 0.86840694, 0.66993427, 0.06549569, 0.63149379, 0.07491139, 0.37282383, 0.16905956]
    def corner(px, py, sx, sy, swap):
        # returns segment strings for one corner, expressed from the corner point (px,py)
        def q(u, v):
            if swap: u, v = v, u
            return "%s %s" % (f(px + sx * u * r), f(py + sy * v * r))
        return q
    d = []
    # top edge -> top-right corner
    tr = corner(x + w, y, -1, 1, False)
    d.append("M%s %s" % (f(x + c[0] * r), f(y)))
    d.append("L" + tr(c[0], 0))
    d.append("C" + tr(c[1], 0) + " " + tr(c[2], 0) + " " + tr(c[3], c[4]))
    d.append("L" + tr(c[5], c[6]))
    d.append("C" + tr(c[7], c[8]) + " " + tr(c[8], c[7]) + " " + tr(c[6], c[5]))
    d.append("C" + tr(0, c[2]) + " " + tr(0, c[1]) + " " + tr(0, c[0]))
    br = corner(x + w, y + w, -1, -1, False)
    d.append("L" + br(0, c[0]))
    d.append("C" + br(0, c[1]) + " " + br(0, c[2]) + " " + br(c[4], c[3]))
    d.append("L" + br(c[6], c[5]))
    d.append("C" + br(c[8], c[7]) + " " + br(c[7], c[8]) + " " + br(c[5], c[6]))
    d.append("C" + br(c[2], 0) + " " + br(c[1], 0) + " " + br(c[0], 0))
    bl = corner(x, y + w, 1, -1, False)
    d.append("L" + bl(c[0], 0))
    d.append("C" + bl(c[1], 0) + " " + bl(c[2], 0) + " " + bl(c[3], c[4]))
    d.append("L" + bl(c[5], c[6]))
    d.append("C" + bl(c[7], c[8]) + " " + bl(c[8], c[7]) + " " + bl(c[6], c[5]))
    d.append("C" + bl(0, c[2]) + " " + bl(0, c[1]) + " " + bl(0, c[0]))
    tl = corner(x, y, 1, 1, False)
    d.append("L" + tl(0, c[0]))
    d.append("C" + tl(0, c[1]) + " " + tl(0, c[2]) + " " + tl(c[4], c[3]))
    d.append("L" + tl(c[6], c[5]))
    d.append("C" + tl(c[8], c[7]) + " " + tl(c[7], c[8]) + " " + tl(c[5], c[6]))
    d.append("C" + tl(c[2], 0) + " " + tl(c[1], 0) + " " + tl(c[0], 0))
    return "".join(d) + "Z"

SVG_OPEN = '<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">\n'

def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as fh: fh.write(text)

def layer_svg(title, shapes):
    """shapes: [(id, d, fill, opacity)]"""
    body = "".join('  <path id="%s" d="%s" fill="%s"%s/>\n' % (i, d, fill, "" if op >= 1 else ' fill-opacity="%s"' % f(op)) for i, d, fill, op in shapes)
    return SVG_OPEN + "  <title>%s</title>\n" % title + body + "</svg>\n"

# ---------------------------------------------------------------- classic (pre-26) appearance
APPEARANCES = {
    #            bg stops, rim,       middle,    bottom,    handle,   gloss, mark-shadow colour/alpha
    "light":  dict(bg=LIGHT, rim="#FFFFFF", middle="#D9EEFF", bottom="#B4D8FC", handle="#FFFFFF", gloss=0.22, sh=("06307A", 0.30)),
    "dark":   dict(bg=DARK, rim="#5AD4FF", middle="#46A6CC", bottom="#33799A", handle="#5AD4FF", gloss=0.07, sh=("000000", 0.45)),
    "tinted": dict(bg=("#303035", "#111113"), rim="#F2F2F4", middle="#BDBDC2", bottom="#8C8C92", handle="#F2F2F4", gloss=0.06, sh=("000000", 0.45)),
    "clear":  dict(bg=("#FFFFFF", "#FFFFFF"), rim="#FFFFFF", middle="#FFFFFF", bottom="#FFFFFF", handle="#FFFFFF", gloss=0.0, sh=("000000", 0.18)),
}

def body_geometry(px):
    """Body square on the classic grid, snapped to whole pixels at small sizes. Returns x, size, radius (1024 units)."""
    if px and px <= 64:
        inset_px = {16: 1, 32: 3, 64: 6}[px]
        u = 1024.0 / px
        size = (px - 2 * inset_px) * u
        return inset_px * u, size, RADIUS * size / BODY
    return 100.0, BODY, RADIUS

def classic_parts(appearance, spec, px=None):
    """SVG fragments for the classic icon: (defs, background, [slabs], handle)."""
    ap = APPEARANCES[appearance]
    bx, bs, br = body_geometry(px)
    t = X(bs / 1024.0)
    m = mark(spec, t)
    body = squircle(bx, bx, bs, br)
    clear = appearance == "clear"
    defs = (
        '  <defs>\n'
        '    <linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="%s"%s/><stop offset="1" stop-color="%s"%s/></linearGradient>\n'
        '    <radialGradient id="gloss" gradientUnits="userSpaceOnUse" cx="512" cy="%s" r="%s"><stop offset="0" stop-color="#fff" stop-opacity="%s"/><stop offset="1" stop-color="#fff" stop-opacity="0"/></radialGradient>\n'
        '    <linearGradient id="edge" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#fff" stop-opacity="%s"/><stop offset="0.35" stop-color="#fff" stop-opacity="0"/><stop offset="0.7" stop-color="#000" stop-opacity="0"/><stop offset="1" stop-color="#000" stop-opacity="0.22"/></linearGradient>\n'
        '    <clipPath id="body"><path d="%s"/></clipPath>\n'
        % (ap["bg"][0], ' stop-opacity="0.46"' if clear else "", ap["bg"][1], ' stop-opacity="0.14"' if clear else "",
           f(bx - 0.1 * bs), f(0.75 * bs), f(ap["gloss"]), ("0.6" if clear else "0.45") if not px or px > 32 else ("0.22" if px == 32 else "0.10"), body))
    edge_w = 6 if not px or px >= 128 else 1024.0 / px * (1.2 if px > 32 else 2.0)
    bg = ('  <g id="background">\n    <path d="%s" fill="url(#bg)"/>\n'
          '    <g clip-path="url(#body)"><rect width="1024" height="1024" fill="url(#gloss)"/>'
          '<path d="%s" fill="none" stroke="url(#edge)" stroke-width="%s"/></g>\n  </g>\n' % (body, body, f(edge_w)))
    ops = (1, 0.8, 0.58) if clear else (1, 1, 1)
    slabs = [(n, m[n], ap[n], o) for n, o in zip(("bottom", "middle", "rim"), reversed(ops))]
    return defs, bg, slabs, ("handle", m["handle"], ap["handle"], 1)

def classic_svg(appearance, spec):
    """Flattened composite with SVG filters for the shadows (what a browser / vector editor shows)."""
    ap = APPEARANCES[appearance]
    defs, bg, slabs, handle = classic_parts(appearance, spec)
    col = "#" + ap["sh"][0]
    filt = (
        '    <filter id="drop" x="-20%%" y="-20%%" width="140%%" height="150%%" color-interpolation-filters="sRGB"><feDropShadow dx="0" dy="10" stdDeviation="10" flood-color="#000" flood-opacity="0.30"/></filter>\n'
        '    <filter id="lift" x="-20%%" y="-30%%" width="140%%" height="190%%" color-interpolation-filters="sRGB"><feDropShadow dx="0" dy="8" stdDeviation="9" flood-color="%s" flood-opacity="%s"/></filter>\n  </defs>\n' % (col, f(ap["sh"][1])))
    P = lambda s: '<path id="%s" d="%s" fill="%s"%s filter="url(#lift)"/>' % (s[0], s[1], s[2], "" if s[3] >= 1 else ' fill-opacity="%s"' % f(s[3]))
    return (SVG_OPEN + "  <title>Bucketeer app icon (%s) — classic macOS grid, 824 px body in 1024 canvas</title>\n" % appearance
            + defs + filt + '  <g filter="url(#drop)">\n' + bg.replace("\n  ", "\n    ").replace("  <g id", "    <g id", 1).rstrip(" ") + "  </g>\n"
            + '  <g id="vessel">\n    ' + "\n    ".join(P(s) for s in slabs) + "\n  </g>\n"
            + '  <g id="handle">\n    ' + P(handle) + "\n  </g>\n</svg>\n")

# Size-specific drawings ("hinting"). Values are in FULL units of the *body* (scaled into the body square).
def spec_for(px):
    if px >= 128:
        return MASTER
    if px == 64:
        s = json.loads(json.dumps(MASTER)); s["handle"]["w"] = 40.0; return s
    if px == 32:
        # body 26 px. Rim 2 px, slabs 3 px, gaps 1 px, handle stroke 1.5 px; slab edges on whole pixels.
        u = 1024.0 / 26
        return dict(handle=dict(a=7 * u, b=7 * u, leg=0.0, w=1.5 * u, top=5.25 * u), handle_gap=-2 * u,
                    slabs=[dict(wt=16 * u, wb=16 * u, h=2 * u, r=0.9 * u), dict(wt=12 * u, wb=11 * u, h=3 * u, r=1.3 * u), dict(wt=8 * u, wb=7 * u, h=3 * u, r=1.3 * u)],
                    gap=1 * u)
    if px == 16:
        # body 14 px. Slabs 2 / 2 / 1.5 px, gaps 1 px, handle stroke 1.2 px; no slanted sides.
        u = 1024.0 / 14
        return dict(handle=dict(a=4.3 * u, b=3.8 * u, leg=0.0, w=1.2 * u, top=2.2 * u), handle_gap=-1.6 * u,
                    slabs=[dict(wt=10 * u, wb=10 * u, h=2 * u, r=0.8 * u), dict(wt=8 * u, wb=8 * u, h=2 * u, r=0.8 * u), dict(wt=6 * u, wb=6 * u, h=1.5 * u, r=0.7 * u)],
                    gap=1 * u)
    raise ValueError(px)

def run(*cmd, **kw):
    return subprocess.run(list(cmd), check=True, **kw)

def render_classic(render, tmp, appearance, px, out):
    spec = spec_for(px)
    ap = APPEARANCES[appearance]
    defs, bg, slabs, handle = classic_parts(appearance, spec, px)
    defs += "  </defs>\n"
    files = []
    p = os.path.join(tmp, "%s-%d-bg.svg" % (appearance, px)); write(p, SVG_OPEN + defs + bg + "</svg>\n")
    small = px <= 32
    # body drop shadow: softer and tighter at small sizes so it does not turn into a grey smudge
    files.append(p + ("@%s,%s,%s" % ((1024.0 / px * 0.9, 1024.0 / px * 0.5, 0.28) if small else (20, 10, 0.30))))
    lift = "@%s,%s,%s,%s" % ((1024.0 / px * 0.8, 1024.0 / px * 0.4, ap["sh"][1] * 0.8, ap["sh"][0]) if small else (18, 8, ap["sh"][1], ap["sh"][0]))
    for s in slabs + [handle]:
        p = os.path.join(tmp, "%s-%d-%s.svg" % (appearance, px, s[0]))
        write(p, layer_svg(s[0], [s]))
        files.append(p + lift)
    run(render, "compose", out, str(px), *files)

def main():
    full = X(1.0)
    m = mark(MASTER, full)
    top, bottom = extent(MASTER)
    print("mark extent (FULL): y %.0f..%.0f, centre %.0f, width %.0f (%.0f%%)" % (top, bottom, (top + bottom) / 2, MASTER["slabs"][0]["wt"], MASTER["slabs"][0]["wt"] / 10.24))

    # ---- layered sources (FULL canvas, white artwork, no mask)
    write(os.path.join(OUT, "background.svg"), SVG_OPEN + '  <title>Background — vertical gradient, full bleed (the system applies the icon shape)</title>\n'
          '  <defs><linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="%s"/><stop offset="1" stop-color="%s"/></linearGradient></defs>\n'
          '  <rect width="1024" height="1024" fill="url(#bg)"/>\n</svg>\n' % LIGHT)
    write(os.path.join(OUT, "background-dark.svg"), SVG_OPEN + '  <title>Background, dark appearance</title>\n'
          '  <defs><linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="%s"/><stop offset="1" stop-color="%s"/></linearGradient></defs>\n'
          '  <rect width="1024" height="1024" fill="url(#bg)"/>\n</svg>\n' % DARK)
    write(os.path.join(OUT, "vessel.svg"), layer_svg("Vessel — three tapering slabs (rim 100%, middle 80%, bottom 60%)",
          [("slab-bottom", m["bottom"], "#FFFFFF", 0.6), ("slab-middle", m["middle"], "#FFFFFF", 0.8), ("slab-rim", m["rim"], "#FFFFFF", 1)]))
    write(os.path.join(OUT, "handle.svg"), layer_svg("Handle — outlined arc", [("handle", m["handle"], "#FFFFFF", 1)]))

    # ---- flattened composites, classic grid
    for ap, name in (("light", "AppIcon-1024.svg"), ("dark", "AppIcon-1024-dark.svg"), ("tinted", "AppIcon-1024-tinted.svg"), ("clear", "AppIcon-1024-clear.svg")):
        write(os.path.join(OUT, name), classic_svg(ap, MASTER))

    build_icon_document(m)
    if "--svg-only" in sys.argv: return

    tmp = tempfile.mkdtemp(prefix="bucketeer-icon-")
    render = os.path.join(tmp, "render")
    run("swiftc", "-O", os.path.join(HERE, "render.swift"), "-o", render)

    # ---- classic bitmaps -> .iconset -> .icns
    iconset = os.path.join(OUT, "AppIcon.iconset")
    shutil.rmtree(iconset, ignore_errors=True); os.makedirs(iconset)
    px_files = {}
    for px in (16, 32, 64, 128, 256, 512, 1024):
        px_files[px] = os.path.join(tmp, "classic-%d.png" % px)
        render_classic(render, tmp, "light", px, px_files[px])
    for pt in (16, 32, 128, 256, 512):
        shutil.copy(px_files[pt], os.path.join(iconset, "icon_%dx%d.png" % (pt, pt)))
        shutil.copy(px_files[pt * 2], os.path.join(iconset, "icon_%dx%d@2x.png" % (pt, pt)))
    run("iconutil", "-c", "icns", iconset, "-o", os.path.join(OUT, "AppIcon.icns"))

    # ---- Liquid Glass renditions of AppIcon.icon (only if Icon Composer's ictool is installed)
    glass = []
    if os.path.exists(ICTOOL):
        for r in ("Default", "Dark", "ClearLight", "ClearDark", "TintedLight", "TintedDark"):
            p = os.path.join(tmp, "glass-%s.png" % r)
            run(ICTOOL, os.path.join(OUT, "AppIcon.icon"), "--export-image", "--output-file", p, "--platform", "macOS",
                "--rendition", r, "--width", "200", "--height", "200", "--scale", "1", stdout=subprocess.DEVNULL)
            glass.append((r, p))
    else:
        print("ictool not found — preview.png will not contain the Liquid Glass row")

    # ---- preview sheet
    PW, H = 1400, 1500
    items = []
    for i, (bgc, fg, sub, name) in enumerate((("F2F2F4", "1D1D1F", "6E6E73", "light background"), ("1E1E22", "F5F5F7", "98989D", "dark background"))):
        x = i * PW
        items += ["rect:%d,0,%d,%d,%s" % (x, PW, H, bgc),
                  "text:%d,24,22,%s,AppIcon.icns (classic, macOS 15) on %s" % (x + 40, fg, name),
                  "img:%s,%d,70,1024" % (px_files[1024], x + 40),
                  "text:%d,70,15,%s,128 px" % (x + 1104, sub), "img:%s,%d,96,128" % (px_files[128], x + 1104),
                  "text:%d,250,15,%s,32 px" % (x + 1104, sub), "img:%s,%d,276,32" % (px_files[32], x + 1104),
                  "text:%d,334,15,%s,16 px" % (x + 1104, sub), "img:%s,%d,360,16" % (px_files[16], x + 1104),
                  "text:%d,410,15,%s,32 px drawing, 8x zoom" % (x + 1104, sub), "img:%s,%d,436,256" % (px_files[32], x + 1104),
                  "text:%d,718,15,%s,16 px drawing, 16x zoom" % (x + 1104, sub), "img:%s,%d,744,256" % (px_files[16], x + 1104),
                  "text:%d,1130,22,%s,AppIcon.icon rendered by ictool (macOS 26 Liquid Glass)" % (x + 40, fg)]
        for j, (r, p) in enumerate(glass):
            gx = x + 40 + j * 224
            items += ["img:%s,%d,1180,200" % (p, gx), "text:%d,1392,15,%s,%s" % (gx, sub, r)]
    run(render, "sheet", os.path.join(OUT, "preview.png"), str(2 * PW), str(H), *items)
    shutil.rmtree(tmp, ignore_errors=True)
    print("done:", OUT)

ICTOOL = "/Applications/Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables/ictool"

def srgb(hexcolor, alpha=1.0):
    h = hexcolor.lstrip("#")
    return "srgb:%.5f,%.5f,%.5f,%.5f" % (int(h[0:2], 16) / 255.0, int(h[2:4], 16) / 255.0, int(h[4:6], 16) / 255.0, alpha)

def build_icon_document(m):
    """AppIcon.icon — Icon Composer document (folder: icon.json + Assets/)."""
    doc = os.path.join(OUT, "AppIcon.icon")
    shutil.rmtree(doc, ignore_errors=True)
    for name, key in (("handle", "handle"), ("slab-rim", "rim"), ("slab-middle", "middle"), ("slab-bottom", "bottom")):
        write(os.path.join(doc, "Assets", name + ".svg"), layer_svg(name, [(name, m[key], "#FFFFFF", 1)]))
    vertical = {"start": {"x": 0.5, "y": 0}, "stop": {"x": 0.5, "y": 1}}
    mark_fill = [{"value": {"solid": srgb("#FFFFFF")}}, {"appearance": "dark", "value": {"solid": srgb(LIGHT[0])}}]
    def layer(name, opacity):
        d = {"image-name": name + ".svg", "name": name, "glass": True, "fill-specializations": mark_fill}
        if opacity < 1: d["opacity"] = opacity
        return d
    icon = {
        "fill-specializations": [
            {"value": {"linear-gradient": [srgb(LIGHT[0]), srgb(LIGHT[1])], "orientation": vertical}},
            {"appearance": "dark", "value": {"linear-gradient": [srgb(DARK[0]), srgb(DARK[1])], "orientation": vertical}},
        ],
        "groups": [  # first group is the front-most
            {"name": "Handle", "layers": [layer("handle", 1)],
             "shadow": {"kind": "neutral", "opacity": 0.5}, "specular": True, "translucency": {"enabled": False, "value": 0.5}},
            {"name": "Vessel", "layers": [layer("slab-rim", 1), layer("slab-middle", 0.8), layer("slab-bottom", 0.6)],
             "shadow": {"kind": "neutral", "opacity": 0.5}, "specular": True, "translucency": {"enabled": False, "value": 0.5}},
        ],
        "supported-platforms": {"squares": ["macOS"]},
    }
    write(os.path.join(doc, "icon.json"), json.dumps(icon, indent=2) + "\n")

if __name__ == "__main__":
    main()
