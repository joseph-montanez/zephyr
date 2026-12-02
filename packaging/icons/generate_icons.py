#!/usr/bin/env python3
"""Generate every Zephyr app-icon asset from one geometry definition.

The logo is a bold block "Z" (drafting-amber on blueprint navy) with a CAD
crosshair/snap mark knocked out of the diagonal. All shapes are defined once
in a 256-unit space below; this script renders them with Pillow (supersampled
4x for clean edges) and also emits the matching SVG, so the vector and raster
assets can never drift apart.

Outputs (committed to the repo; CI bundles them, see .github/workflows/):
  packaging/icons/zephyr.svg            scalable master (Linux icon themes, docs)
  packaging/icons/zephyr.ico            Windows exe/installer icon (16-256 px)
  packaging/icons/png/zephyr-<n>.png    16, 24, 32, 48, 64, 128, 256, 512, 1024
  packaging/icons/AppIcon.iconset/      macOS iconset (CI runs iconutil -> .icns)
  snap/gui/zephyr.png, snap/gui/zephyr.svg   snap assets, kept in sync
  docs/assets/zephyr-logo.svg, docs/assets/zephyr-logo-512.png,
  docs/assets/apple-touch-icon.png, docs/favicon.ico
                                             website assets (GitHub Pages
                                             only serves docs/, so the site
                                             cannot reference packaging/),
                                             kept in sync

Usage:  python packaging/icons/generate_icons.py [--out DIR]
Requires: Pillow (pip install Pillow). Re-run after editing the geometry and
commit the regenerated files.
"""

import argparse
import sys
from pathlib import Path

try:
    from PIL import Image, ImageChops, ImageDraw
except ImportError:
    sys.exit("Pillow is required: pip install Pillow")

# --------------------------------------------------------------------------
# Logo geometry (256-unit space) -- the single source of truth.
# --------------------------------------------------------------------------
CANVAS = 256
BADGE = (8, 8, 248, 248)          # rounded-rect badge bounds
BADGE_RADIUS = 54
BADGE_OUTLINE = "#081a2c"
BG_TOP = (23, 63, 97)             # #173f61 blueprint navy, top
BG_BOTTOM = (10, 30, 51)          # #0a1e33 blueprint navy, bottom
GRID_STEP = 24                    # blueprint dot-grid spacing
GRID_RADIUS = 2
GRID_ALPHA = 26                   # dot opacity (of 255)
Z_TOP = (255, 207, 92)            # #ffcf5c drafting amber, top
Z_BOTTOM = (240, 148, 35)         # #f09423 drafting amber, bottom
CROSSHAIR = "#0c2438"             # snap-mark knockout color (badge mid-tone)
CROSSHAIR_ARM = 13                # half-length of the + arms
CROSSHAIR_THICK = 6               # + arm thickness

# Block "Z": top bar, diagonal, bottom bar (filled polygon, clockwise).
Z_POLYGON = [
    (66, 64), (190, 64), (190, 94), (114, 162),
    (190, 162), (190, 192), (66, 192), (66, 162),
    (142, 94), (66, 94),
]

PNG_SIZES = [16, 24, 32, 48, 64, 128, 256, 512, 1024]
ICO_SIZES = [16, 20, 24, 32, 40, 48, 64, 128, 256]
# macOS iconset name -> pixel size (iconutil requires exactly these names).
ICONSET = {
    "icon_16x16.png": 16, "icon_16x16@2x.png": 32,
    "icon_32x32.png": 32, "icon_32x32@2x.png": 64,
    "icon_128x128.png": 128, "icon_128x128@2x.png": 256,
    "icon_256x256.png": 256, "icon_256x256@2x.png": 512,
    "icon_512x512.png": 512, "icon_512x512@2x.png": 1024,
}
SS = 16  # supersample factor: render at 4096 px, downscale for exports


def _hex(rgb):
    return "#%02x%02x%02x" % rgb


def _gradient(size, top, bottom):
    """Vertical linear gradient image."""
    grad = Image.new("RGB", (1, size))
    for y in range(size):
        t = y / max(size - 1, 1)
        grad.putpixel((0, y), tuple(
            round(top[i] + (bottom[i] - top[i]) * t) for i in range(3)))
    return grad.resize((size, size))


def _s(v):
    return v * SS


def render_master():
    """Render the logo at CANVAS*SS px as an RGBA image."""
    size = CANVAS * SS
    x0, y0, x1, y1 = (_s(v) for v in BADGE)

    # Badge: gradient masked by the rounded rect, dark outline behind it.
    badge_mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(badge_mask).rounded_rectangle(
        [x0, y0, x1, y1], radius=_s(BADGE_RADIUS), fill=255)
    img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    img.paste(_gradient(size, BG_TOP, BG_BOTTOM), (0, 0), badge_mask)
    draw = ImageDraw.Draw(img)
    draw.rounded_rectangle([x0, y0, x1, y1], radius=_s(BADGE_RADIUS),
                           outline=BADGE_OUTLINE + "ff", width=_s(3))

    # Blueprint dot grid, clipped to the badge.
    dots = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    dd = ImageDraw.Draw(dots)
    r = _s(GRID_RADIUS)
    for gx in range(BADGE[0] + GRID_STEP, BADGE[2], GRID_STEP):
        for gy in range(BADGE[1] + GRID_STEP, BADGE[3], GRID_STEP):
            cx, cy = _s(gx), _s(gy)
            dd.ellipse([cx - r, cy - r, cx + r, cy + r],
                       fill=(255, 255, 255, GRID_ALPHA))
    dots.putalpha(ImageChops.multiply(dots.split()[3], badge_mask))
    img.alpha_composite(dots)

    # Block Z: amber gradient masked by the polygon.
    z_mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(z_mask).polygon(
        [(_s(px), _s(py)) for px, py in Z_POLYGON], fill=255)
    img.paste(_gradient(size, Z_TOP, Z_BOTTOM), (0, 0), z_mask)

    # Crosshair snap mark knocked out of the diagonal at the badge center.
    cx = cy = _s(CANVAS // 2)
    arm, thick = _s(CROSSHAIR_ARM), _s(CROSSHAIR_THICK) // 2
    draw = ImageDraw.Draw(img)
    draw.rectangle([cx - arm, cy - thick, cx + arm, cy + thick], fill=CROSSHAIR)
    draw.rectangle([cx - thick, cy - arm, cx + thick, cy + arm], fill=CROSSHAIR)
    return img


def build_svg():
    """Emit the SVG twin of the raster logo from the same constants."""
    x0, y0, x1, y1 = BADGE
    w, h = x1 - x0, y1 - y0
    dots = []
    for gx in range(x0 + GRID_STEP, x1, GRID_STEP):
        for gy in range(y0 + GRID_STEP, y1, GRID_STEP):
            dots.append(f'    <circle cx="{gx}" cy="{gy}" r="{GRID_RADIUS}"/>')
    z_path = " ".join(
        ("M" if i == 0 else "L") + f"{px} {py}"
        for i, (px, py) in enumerate(Z_POLYGON)) + " Z"
    c = CANVAS // 2
    a, t = CROSSHAIR_ARM, CROSSHAIR_THICK // 2
    lines = [
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {CANVAS} {CANVAS}">',
        "  <!-- Zephyr app icon. Generated by packaging/icons/generate_icons.py",
        "       from the same geometry as the PNG/ICO assets; edit there. -->",
        "  <defs>",
        '    <linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">',
        f'      <stop offset="0" stop-color="{_hex(BG_TOP)}"/>',
        f'      <stop offset="1" stop-color="{_hex(BG_BOTTOM)}"/>',
        "    </linearGradient>",
        '    <linearGradient id="z" x1="0" y1="0" x2="0" y2="1">',
        f'      <stop offset="0" stop-color="{_hex(Z_TOP)}"/>',
        f'      <stop offset="1" stop-color="{_hex(Z_BOTTOM)}"/>',
        "    </linearGradient>",
        '    <clipPath id="badge">',
        f'      <rect x="{x0}" y="{y0}" width="{w}" height="{h}" rx="{BADGE_RADIUS}"/>',
        "    </clipPath>",
        "  </defs>",
        f'  <rect x="{x0}" y="{y0}" width="{w}" height="{h}" rx="{BADGE_RADIUS}" fill="url(#bg)"/>',
        f'  <g clip-path="url(#badge)" fill="#ffffff" opacity="{GRID_ALPHA / 255:.3f}">',
        *dots,
        "  </g>",
        f'  <rect x="{x0}" y="{y0}" width="{w}" height="{h}" rx="{BADGE_RADIUS}"'
        f' fill="none" stroke="{BADGE_OUTLINE}" stroke-width="3"/>',
        f'  <path d="{z_path}" fill="url(#z)"/>',
        f'  <g fill="{CROSSHAIR}">',
        f'    <rect x="{c - a}" y="{c - t}" width="{2 * a}" height="{2 * t}"/>',
        f'    <rect x="{c - t}" y="{c - a}" width="{2 * t}" height="{2 * a}"/>',
        "  </g>",
        "</svg>",
        "",
    ]
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=None,
                        help="output dir (default: this script's directory; "
                             "also syncs snap/gui when writing to the default)")
    args = parser.parse_args()

    script_dir = Path(__file__).resolve().parent
    out = (args.out or script_dir).resolve()
    png_dir = out / "png"
    iconset_dir = out / "AppIcon.iconset"
    png_dir.mkdir(parents=True, exist_ok=True)
    iconset_dir.mkdir(parents=True, exist_ok=True)

    master = render_master()
    written = []

    def save_png(img_size, path):
        master.resize((img_size, img_size), Image.LANCZOS).save(path)
        written.append(path)

    for n in PNG_SIZES:
        save_png(n, png_dir / f"zephyr-{n}.png")
    save_png(512, out / "zephyr.png")
    for name, n in ICONSET.items():
        save_png(n, iconset_dir / name)

    ico_path = out / "zephyr.ico"
    master.resize((256, 256), Image.LANCZOS).save(
        ico_path, format="ICO", sizes=[(n, n) for n in ICO_SIZES])
    written.append(ico_path)

    svg_text = build_svg()
    svg_path = out / "zephyr.svg"
    svg_path.write_text(svg_text, encoding="utf-8")
    written.append(svg_path)

    if out == script_dir:
        snap_gui = script_dir.parents[1] / "snap" / "gui"
        if snap_gui.is_dir():
            save_png(256, snap_gui / "zephyr.png")
            (snap_gui / "zephyr.svg").write_text(svg_text, encoding="utf-8")
            written.append(snap_gui / "zephyr.svg")

        docs = script_dir.parents[1] / "docs"
        if docs.is_dir():
            (docs / "assets").mkdir(exist_ok=True)
            (docs / "assets" / "zephyr-logo.svg").write_text(
                svg_text, encoding="utf-8")
            written.append(docs / "assets" / "zephyr-logo.svg")
            save_png(512, docs / "assets" / "zephyr-logo-512.png")
            save_png(180, docs / "assets" / "apple-touch-icon.png")
            (docs / "favicon.ico").write_bytes(ico_path.read_bytes())
            written.append(docs / "favicon.ico")

    for path in written:
        print(f"  {path}")
    print(f"Wrote {len(written)} icon assets under {out}")


if __name__ == "__main__":
    main()
