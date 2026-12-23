#!/usr/bin/env python3
"""HPA-752: turn the chosen raw Codex candidates into the 18 runtime PNGs and check them.

    python3 art-src/2026-12-22/process.py sheet    # every raw candidate, one sheet per asset
    python3 art-src/2026-12-22/process.py build    # picks.json -> godot/assets/ui/
    python3 art-src/2026-12-22/process.py verify   # sizes, alpha and seams; writes contact_sheets/

Needs Python 3.10 or newer with Pillow and numpy.

`picks.json` maps each output name to the raw file chosen for it. `surface_strip` takes a list: the
files are joined end to end.
"""

import importlib.util
import json
import sys
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
RAW = HERE / "raw"
SHEETS = HERE / "contact_sheets"
UI = REPO / "godot/assets/ui"

# Premultiplied load/save/resize/bbox and the one-axis seamless cut from the HPA-1105 art script.
_spec = importlib.util.spec_from_file_location("hpa1105", HERE.parent / "2026-12-19" / "process.py")
art = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(art)

ROOMS = [f"room_{n}" for n in ("shelter", "greenhouse", "coal_vein", "geothermal_tap", "lab", "deep_mine", "empty")]
ICONS = {"range": "status", **{n: "actions" for n in ("play", "restart", "quit", "story", "confirm", "cancel")}}
SIZES = {
    **{name: (736, 400) for name in ROOMS},
    "room_dig": (1200, 368),
    "rock_wall": (1024, 1024),
    "shaft": (128, 256),
    "surface_strip": (2560, 160),
    **{name: (128, 128) for name in ICONS},
}
ICON_FIT = 120  # longest side of the art inside the 128 px canvas, like the existing icons
ROCK_CONTRAST, ROCK_LIGHT = 0.8, 0.72  # keeps the backdrop quieter and darker than the rooms on it


def out_path(name: str) -> Path:
    if name in ICONS:
        return UI / "icons" / ICONS[name] / f"{name}.png"
    return UI / "underground" / f"{name}.png"


def picks() -> dict:
    return json.loads((HERE / "picks.json").read_text())


def cover(path: Path, size: tuple[int, int]) -> Image.Image:
    """Opaque picture cropped to the target's aspect ratio and resized to it."""
    img = Image.open(path).convert("RGB")
    w, h = size
    cw, ch = min(img.width, round(img.height * w / h)), min(img.height, round(img.width * h / w))
    left, top = (img.width - cw) // 2, (img.height - ch) // 2
    return img.crop((left, top, left + cw, top + ch)).resize(size, Image.LANCZOS)


def icon(path: Path) -> np.ndarray:
    src = art.load(path)
    x0, y0, x1, y1 = art.bbox(src, 0.06)
    src = src[y0:y1, x0:x1]
    src = art.resize(src, ICON_FIT / max(src.shape[:2]))
    out = np.zeros((128, 128, 4), np.float32)
    h, w = src.shape[:2]
    out[(128 - h) // 2 : (128 - h) // 2 + h, (128 - w) // 2 : (128 - w) // 2 + w] = src
    return out


def rock(path: Path) -> np.ndarray:
    """Even out the picture's large-scale light, then cut one period that repeats in both directions."""
    img = Image.open(path).convert("RGB")
    a = np.asarray(img, np.float32)
    low = np.asarray(img.filter(ImageFilter.GaussianBlur(img.width / 10)), np.float32)
    flat = Image.fromarray(np.clip(a - low + a.mean(axis=(0, 1)), 0, 255).astype(np.uint8))
    calm = np.asarray(flat, np.float32) / 255.0
    calm = (calm.mean(axis=(0, 1)) + ROCK_CONTRAST * (calm - calm.mean(axis=(0, 1)))) * ROCK_LIGHT
    src = np.dstack([calm, np.ones(a.shape[:2], np.float32)])
    art.OVERLAP = 160
    period = min(src.shape[:2]) - art.OVERLAP - 24
    tile = art.periodic(art.periodic(src, period, axis=0), period, axis=1)
    return art.resize(tile, 1024 / period)


# Columns of the chosen shaft picture (left edge, right edge, repeat in px). The ladder rungs repeat every
# 164 px and the rails' bands every 512 px, so each column is cut at its own repeat and then squeezed to the tile.
SHAFT_BANDS = {"shaft_1.png": [(182, 330, 2 * 512), (330, 694, 8 * 164), (694, 842, 2 * 512)]}


def shaft(path: Path) -> np.ndarray:
    """A 128x256 ladder-and-rails tile that repeats top to bottom."""
    rgb = np.asarray(Image.open(path).convert("RGB"), np.float32) / 255.0
    src = np.dstack([rgb, np.ones(rgb.shape[:2], np.float32)])  # opaque: no magenta key as for sprites
    art.OVERLAP = 96
    bands = SHAFT_BANDS[path.name]
    left, width = bands[0][0], bands[-1][1] - bands[0][0]
    edges = [round((x - left) * 128 / width) for x in [left] + [b[1] for b in bands]]
    out = []
    (l0, l1, rails_period), (m0, m1, ladder_period), (r0, r1, _) = bands
    # Both rails are cut in one go, so their brackets and stripes stay level with each other.
    rails = art.periodic(np.concatenate([src[:, l0:l1], src[:, r0:r1]], axis=1), rails_period, axis=0)
    tiles = [rails[:, : l1 - l0], art.periodic(src[:, m0:m1], ladder_period, axis=0), rails[:, l1 - l0 :]]
    for tile, (x0, x1, period), a, b in zip(tiles, bands, edges, edges[1:]):
        out.append(art.resize(tile, (b - a) / (x1 - x0), 256 / period))
    return np.concatenate(out, axis=1)


def surface_strip(paths: list[Path]) -> np.ndarray:
    """Join the snow lines end to end into one 2560x160 tile, soil on the bottom row, sky transparent."""
    width, height, fade = 2560, 160, 160
    assert width % len(paths) == 0, "the pieces must share the strip's width evenly"
    seg = width // len(paths)
    pieces = []
    for path in paths:
        src = art.load(path)
        _, y0, _, y1 = art.bbox(src, 0.5)
        src = src[y0:y1]
        f = (seg + fade) / src.shape[1]
        src = art.resize(src, f, min(1.5 * f, (height - 8) / src.shape[0]))  # a little chunkier than drawn
        piece = np.zeros((height, seg + fade, 4), np.float32)
        piece[height - src.shape[0] :, : src.shape[1]] = src[:, : seg + fade]
        pieces.append(piece)
    out = np.zeros((height, width, 4), np.float32)
    ramp = art.smooth(fade)[None, :, None]
    for i, piece in enumerate(pieces):  # each piece fades in over the tail of the one before it, wrapping round
        weight = np.ones((1, seg + fade, 1), np.float32)
        weight[:, :fade] = ramp
        weight[:, seg:] = 1 - ramp
        cols = (np.arange(seg + fade) + i * seg) % width
        np.add.at(out, (slice(None), cols), piece * weight)  # one pick wraps onto its own columns
    return np.clip(out, 0, 1)


def build() -> None:
    chosen = picks()
    for name in SIZES:
        if name not in chosen:
            print(f"skip {name}: no pick")
            continue
        out = out_path(name)
        out.parent.mkdir(parents=True, exist_ok=True)
        pick = chosen[name]
        if name in ICONS:
            art.save(icon(RAW / pick), out)
        elif name == "surface_strip":
            art.save(surface_strip([RAW / p for p in pick]), out)
        elif name in ("rock_wall", "shaft"):
            tile = rock(RAW / pick) if name == "rock_wall" else shaft(RAW / pick)
            art.save(tile, out)
            Image.open(out).convert("RGB").save(out, optimize=True)
        else:
            cover(RAW / pick, SIZES[name]).save(out, optimize=True)
        print(f"built {name} from {pick}")


def sheet() -> None:
    SHEETS.mkdir(exist_ok=True)
    for name in SIZES:
        files = sorted(RAW.glob(f"{name}_[0-9]*.png"))
        if not files:
            continue
        cw, ch = 520, 360
        img = Image.new("RGB", (cw * len(files), ch + 22), (26, 39, 52))
        d = ImageDraw.Draw(img)
        for i, p in enumerate(files):
            tile = Image.open(p).convert("RGBA")
            tile.thumbnail((cw, ch))
            img.paste(tile, (i * cw + (cw - tile.width) // 2, 22 + (ch - tile.height) // 2), tile)
            d.text((i * cw + 4, 4), f"{p.name} {Image.open(p).size}", fill=(255, 255, 255))
        img.save(SHEETS / f"raw_{name}.png")
    print("wrote raw sheets to", SHEETS)


def seam(a: np.ndarray, axis: int) -> tuple[float, float]:
    """Jump across the wrap, and the 99th percentile of the jumps between neighbouring rows or columns."""
    s = np.moveaxis(a, axis, 0)
    jumps = np.abs(np.diff(s, axis=0)).mean(axis=(1, 2))
    return float(np.abs(s[-1] - s[0]).mean()), float(np.percentile(jumps, 99))


def rgba(name: str) -> Image.Image:
    return Image.open(out_path(name)).convert("RGBA")


def paste(dst: Image.Image, src: Image.Image, xy: tuple[int, int]) -> None:
    dst.paste(src, xy, src)


def icons_and_rooms() -> Image.Image:
    """The ticket's readability sheet: rooms at 200x110 and icons at 40 px on a dark round button."""
    img = Image.new("RGB", (4 * 216 + 16, 3 * 126 + 100), (26, 39, 52))
    for i, name in enumerate(ROOMS):
        paste(img, rgba(name).resize((200, 110), Image.LANCZOS), (16 + (i % 4) * 216, 16 + (i // 4) * 126))
    paste(img, rgba("room_dig").resize((359, 110), Image.LANCZOS), (16, 16 + 2 * 126))
    d = ImageDraw.Draw(img)
    for i, name in enumerate(ICONS):
        x, y = 16 + i * 72, 3 * 126 + 24
        d.ellipse([x, y, x + 56, y + 56], fill=(13, 20, 28), outline=(106, 127, 145), width=2)
        paste(img, rgba(name).resize((40, 40), Image.LANCZOS), (x + 8, y + 8))
    return img


def tiles() -> Image.Image:
    """rock_wall 3x2, shaft stacked 4 high and two surface strips, at reduced size, to show the joins."""
    img = Image.new("RGB", (1280 + 3 * 16 + 96, 4 * 192 + 2 * 16), (26, 39, 52))
    wall = rgba("rock_wall").resize((320, 320), Image.LANCZOS)
    for x in range(3):
        for y in range(2):
            paste(img, wall, (16 + x * 320, 16 + y * 320))
    s = rgba("shaft").resize((96, 192), Image.LANCZOS)
    for y in range(4):
        paste(img, s, (1280 + 2 * 16, 16 + y * 192))
    strip = rgba("surface_strip").resize((640, 40), Image.LANCZOS)
    for x in range(2):
        paste(img, strip, (16 + x * 640, 640 + 32))
    return img


def preview() -> Image.Image:
    """The underground screen at 1080p, laid out like the approved mockup, with only the new art."""
    img = Image.new("RGB", (1920, 1080))
    d = ImageDraw.Draw(img)
    wall = rgba("rock_wall").resize((768, 768), Image.LANCZOS)
    for x in range(0, 1920, 768):
        for y in range(300, 1080, 768):
            paste(img, wall, (x, y))
    for y in range(330):
        t = y / 330
        d.line([(0, y), (1920, y)], fill=(round(13 + 26 * t), round(27 + 40 * t), round(43 + 49 * t)))
    paste(img, rgba("surface_strip").resize((1920, 120), Image.LANCZOS), (0, 228))
    s = rgba("shaft").resize((96, 192), Image.LANCZOS)
    for y in range(306, 1080, 192):
        paste(img, s, (268, y))
    grid = [
        ["room_shelter", "room_greenhouse", "room_shelter", "room_empty"],
        ["room_coal_vein", "room_empty", "room_empty", "room_empty"],
        ["room_lab", "room_geothermal_tap", "room_deep_mine", "room_empty"],
    ]
    for row, names in enumerate(grid):
        for col, name in enumerate(names):
            room = rgba(name).resize((294, 156), Image.LANCZOS)
            mask = Image.new("L", room.size, 0)
            ImageDraw.Draw(mask).rounded_rectangle([0, 0, 293, 155], radius=34, fill=255)
            img.paste(room, (393 + col * 318, 366 + row * 182), mask)
    dig = rgba("room_dig").resize((450, 138), Image.LANCZOS)
    mask = Image.new("L", dig.size, 0)
    ImageDraw.Draw(mask).rounded_rectangle([0, 0, 449, 137], radius=40, fill=255)
    img.paste(dig, (387, 912), mask)
    return img


def verify() -> int:
    bad = 0
    for name, size in SIZES.items():
        path = out_path(name)
        if not path.exists():
            print(f"MISSING {name}")
            bad += 1
            continue
        img = Image.open(path)
        ok = img.size == size
        if name in ICONS or name == "surface_strip":
            alpha = np.asarray(img.convert("RGBA"))[..., 3]
            ok = ok and img.mode == "RGBA" and alpha.min() == 0 and alpha.max() == 255
            corners = alpha[[0, 0] if name == "surface_strip" else [0, 0, -1, -1], [0, -1] if name == "surface_strip" else [0, -1, 0, -1]]
            ok = ok and not corners.any()
        else:
            ok = ok and img.mode == "RGB" and "transparency" not in img.info  # no alpha channel, no colour key
        print(f"{'ok  ' if ok else 'BAD '} {name} {img.size} {img.mode}")
        bad += not ok
    for name, axes in (("rock_wall", (0, 1)), ("shaft", (0,)), ("surface_strip", (1,))):
        if not out_path(name).exists():
            continue
        a = np.asarray(rgba(name), np.float32) / 255.0
        a[..., :3] *= a[..., 3:4]
        for axis in axes:
            join, inner = seam(a, axis)
            ok = join <= inner + 0.01
            print(f"{'ok  ' if ok else 'BAD '} {name} axis {axis}: join jump {join:.4f}, neighbour jumps (99th pct) {inner:.4f}")
            bad += not ok
    if not bad:
        SHEETS.mkdir(exist_ok=True)
        icons_and_rooms().save(SHEETS / "rooms_and_icons.png")
        tiles().save(SHEETS / "tiling.png")
        preview().save(SHEETS / "underground_1080p.png")
        print("wrote contact sheets to", SHEETS)
    return int(bad > 0)


def main(argv: list[str]) -> int:
    commands = {"sheet": sheet, "build": build, "verify": verify}
    if not argv or argv[0] not in commands:
        sys.exit(__doc__)
    return commands[argv[0]]() or 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
