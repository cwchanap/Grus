#!/usr/bin/env python3
"""HPA-1105: turn the chosen raw Codex candidates into the nine runtime sprites and prove they tile.

    python3 art-src/2026-12-19/process.py sheet            # contact sheets of every raw candidate
    python3 art-src/2026-12-19/process.py build [name ...] # picks.json -> godot/assets/structures/painted/ (a wall also rebuilds the corner and gates on it)
    python3 art-src/2026-12-19/process.py verify           # format + seam checks, writes contact_sheets/
    python3 art-src/2026-12-19/process.py mockup           # units standing behind and before the wall at 1080p

`picks.json` maps each output name to the raw file chosen for it, e.g. {"wall_horizontal": "wall_h_2.png"}.

Sprite geometry (see godot/scripts/building_view.gd): a painted sprite is `width` world units wide and
square, pitched to face the 54-degree camera, with its bottom edge on the cell's camera-side edge. So one
512-px sprite is one cell wide, and the next cell to the north sits sin(54deg) * 512 = 414 px higher on
screen. Horizontal pieces therefore tile with a 512-px period, vertical pieces with a 414-px period.
"""

import json
import math
import sys
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFont

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
RAW = HERE / "raw"
SHEETS = HERE / "contact_sheets"
OUT = REPO / "godot/assets/structures/painted"

SIZE = 512
BOTTOM = 6  # transparent rows kept under the art
PITCH = math.radians(54.0)
PERIOD_V = round(SIZE * math.sin(PITCH))  # 414: next cell north, in sprite pixels
WALL_H_HEIGHT = 490  # wall silhouette height in the horizontal tile; the rest of the 512 px is headroom for towers and gates
MAX_SQUASH = 0.8  # the wall may be squashed to this fraction of its natural height to hit the target
WALL_V_BAND = 290  # width of the vertical wall band
OVERLAP = 96  # cross-fade length that closes the wrap

NAMES = [
    "wall_horizontal", "wall_vertical", "wall_corner",
    "gate_horizontal", "gate_vertical", "gate_destroyed",
    "ruin_collapsed_building", "ruin_wrecked_vehicle", "ruin_frozen_debris",
]


# ---------------------------------------------------------------------------------------- pixels

def load(path: Path) -> np.ndarray:
    """RGBA float array in 0..1 with premultiplied colour; a flat #FF00FF background becomes alpha 0."""
    img = Image.open(path).convert("RGBA")
    a = np.asarray(img, dtype=np.float32) / 255.0
    rgb, alpha = a[..., :3], a[..., 3]
    if alpha.min() > 0.99:  # no real transparency: key out the magenta fallback
        dist = np.abs(rgb - np.array([1.0, 0.0, 1.0], dtype=np.float32)).max(axis=-1)
        alpha = np.clip((dist - 0.12) / 0.2, 0.0, 1.0)
    alpha = np.where(alpha < 0.03, 0.0, alpha)
    return np.dstack([rgb * alpha[..., None], alpha])


def save(arr: np.ndarray, path: Path) -> None:
    alpha = arr[..., 3:4]
    rgb = np.where(alpha > 1e-4, arr[..., :3] / np.maximum(alpha, 1e-4), 0.0)
    out = np.dstack([np.clip(rgb, 0, 1), np.clip(alpha, 0, 1)])
    Image.fromarray((out * 255 + 0.5).astype(np.uint8), "RGBA").save(path)


def resize(arr: np.ndarray, fx: float, fy: float | None = None) -> np.ndarray:
    h, w = arr.shape[:2]
    size = (max(1, round(w * fx)), max(1, round(h * (fx if fy is None else fy))))
    chans = [Image.fromarray(arr[..., c]).resize(size, Image.LANCZOS) for c in range(4)]
    return np.clip(np.dstack([np.asarray(c) for c in chans]), 0, 1)


def bbox(arr: np.ndarray, thresh: float = 0.5):
    ys, xs = np.where(arr[..., 3] > thresh)
    return xs.min(), ys.min(), xs.max() + 1, ys.max() + 1


def canvas() -> np.ndarray:
    return np.zeros((SIZE, SIZE, 4), np.float32)


def paste_bottom(dst: np.ndarray, src: np.ndarray, x: int, bottom_row: int) -> None:
    """Copy src into dst with src's last row on `bottom_row` and its left edge at column x."""
    h, w = src.shape[:2]
    y = bottom_row - h
    sy0, sx0 = max(0, -y), max(0, -x)
    sy1, sx1 = min(h, dst.shape[0] - y), min(w, dst.shape[1] - x)
    dst[y + sy0 : y + sy1, x + sx0 : x + sx1] = src[sy0:sy1, sx0:sx1]


def smooth(n: int) -> np.ndarray:
    t = np.linspace(0.0, 1.0, n, dtype=np.float32)
    return t * t * (3 - 2 * t)


def best_wrap(src: np.ndarray, period: int, axis: int, probe: int = 24) -> int:
    """Offset along `axis` where the picture nearly repeats after `period` pixels already."""
    n = src.shape[axis] - period - OVERLAP
    if n < 1:
        raise SystemExit("source too small for one tile period plus the cross-fade")
    s = np.moveaxis(src, axis, 0)
    best, best_err = 0, 1e9
    for off in range(0, n):
        err = float(np.abs(s[off : off + probe] - s[off + period : off + period + probe]).mean())
        if err < best_err:
            best, best_err = off, err
    return best


def periodic(src: np.ndarray, period: int, axis: int) -> np.ndarray:
    """One seamless period cut from a long run: the start is cross-faded with the picture one period on."""
    off = best_wrap(src, period, axis)
    s = np.moveaxis(src, axis, 0)
    tile = s[off : off + period].copy()
    wrap = s[off + period : off + period + OVERLAP]
    w = smooth(OVERLAP).reshape((-1,) + (1,) * (tile.ndim - 1))
    tile[:OVERLAP] = (1 - w) * wrap + w * tile[:OVERLAP]
    return np.moveaxis(tile, 0, axis)


# ---------------------------------------------------------------------------------------- pieces

def detect_period(crop: np.ndarray, axis: int, lo: int, hi: int) -> int:
    """Smallest shift (px, along axis) after which the masonry repeats; 1.25x slack on the best match."""
    s = np.moveaxis(crop[..., :3], axis, 0)
    errs = {}
    for lag in range(lo, min(hi, s.shape[0] - 64)):
        errs[lag] = float(np.abs(s[: s.shape[0] - lag] - s[lag:]).mean())
    best = min(errs.values())
    return min(lag for lag, e in errs.items() if e <= best * 1.25 + 1e-4)


def pick_scale(period: int, extent: int, tile: int, target: int) -> tuple[float, int]:
    """Scale that fits k whole masonry periods into one tile, with k chosen so `extent` lands near `target`."""
    best = None
    for k in (1, 2, 3, 4):
        f = tile / (k * period)
        score = abs(extent * f - target)
        if best is None or score < best[0]:
            best = (score, f, k)
    return best[1], best[2]


def wall_horizontal(src: np.ndarray) -> np.ndarray:
    mid = slice(src.shape[1] // 4, 3 * src.shape[1] // 4)
    _, y0, _, y1 = bbox(src[:, mid])
    period = detect_period(src[y0:y1], axis=1, lo=120, hi=src.shape[1] - 560)
    f, k = pick_scale(period, y1 - y0, SIZE, WALL_H_HEIGHT)
    fy = min(1.15 * f, max(MAX_SQUASH * f, WALL_H_HEIGHT / (y1 - y0)))
    print(f"  wall_horizontal: masonry period {period}px, {k} per tile, scale {f:.3f}x{fy:.3f}, height {(y1 - y0) * fy:.0f}px")
    src = resize(src, f, fy)
    _, y0, _, y1 = bbox(src[:, src.shape[1] // 4 : 3 * src.shape[1] // 4])
    tile = periodic(src[y0:y1], SIZE, axis=1)
    out = canvas()
    paste_bottom(out, tile, 0, SIZE - BOTTOM)
    return out


def wall_vertical(src: np.ndarray) -> np.ndarray:
    mid = slice(src.shape[0] // 4, 3 * src.shape[0] // 4)
    x0, _, x1, _ = bbox(src[mid])
    period = detect_period(src[:, x0:x1], axis=0, lo=120, hi=src.shape[0] - 400)
    f, k = pick_scale(period, x1 - x0, PERIOD_V, WALL_V_BAND)
    print(f"  wall_vertical: masonry period {period}px, {k} per tile, scale {f:.3f}, band {(x1 - x0) * f:.0f}px")
    src = resize(src, f)
    x0, _, x1, _ = bbox(src[src.shape[0] // 4 : 3 * src.shape[0] // 4])
    centre = (x0 + x1) // 2
    lo, hi = max(0, centre - SIZE // 2), min(src.shape[1], centre + SIZE // 2)
    # Band near the source edge: pad the clipped side with transparent columns so the band stays centred.
    src = np.pad(src[:, lo:hi], ((0, 0), (lo - (centre - SIZE // 2), (centre + SIZE // 2) - hi), (0, 0)))
    cycle = periodic(src, PERIOD_V, axis=0)
    out = canvas()
    for row in range(SIZE):
        out[row] = cycle[row % PERIOD_V]
    return out


def landmark_over_wall(src: np.ndarray, wall: np.ndarray, rise: float = 1.08) -> np.ndarray:
    """Corner tower or gatehouse: cut the part of a generated wall piece that stands above the wall stubs
    and lay it over the real wall tile, so both tile edges are the wall's own pixels."""
    x0, y0, x1, y1 = bbox(src)
    def tops(a: np.ndarray) -> np.ndarray:
        m = a[..., 3] > 0.5
        return np.where(m.any(axis=0), m.argmax(axis=0), 10**6)
    edge = max(8, int(0.07 * (x1 - x0)))
    h0 = y1 - tops(src)
    stub = float(np.median(np.concatenate([h0[x0 : x0 + edge], h0[x1 - edge : x1]])))
    wx0, wy0, wx1, wy1 = bbox(wall)
    wall_h = wy1 - wy0
    f = wall_h / stub
    # Keep the whole landmark inside the tile.
    f = min(f, (SIZE - BOTTOM - 4) / (y1 - y0))
    src = resize(src, f)
    x0, y0, x1, y1 = bbox(src)
    h = y1 - tops(src)
    h = np.where(np.arange(h.size) < x0, 0, h)
    h = np.where(np.arange(h.size) >= x1, 0, h)
    k = np.ones(9) / 9
    h = np.convolve(h, k, mode="same")
    tall = h > rise * stub * f
    centre = (x0 + x1) // 2
    if not tall[centre]:
        raise SystemExit("no landmark above the wall stubs in the middle of this picture")
    a = b = centre
    while a > x0 and tall[a - 1]:
        a -= 1
    while b < x1 - 1 and tall[b + 1]:
        b += 1
    a, b = max(x0, a - 2), min(x1, b + 3)
    piece = src[y0:y1, a:b]
    if piece.shape[1] > SIZE - 8:  # wider than the tile: shrink it, it stays on the wall's bottom line
        piece = resize(piece, (SIZE - 8) / piece.shape[1])
    out = wall.copy()
    layer = canvas()
    paste_bottom(layer, piece, (SIZE - piece.shape[1]) // 2, SIZE - BOTTOM)
    return layer + (1 - layer[..., 3:4]) * out


# Rows (top, bottom) of the chosen gate_v picture to keep: the top is the top of the roof lamp, the bottom is the
# foot of the doors. The generated gatehouse also has a lamp on a front porch below the doors; with both lamps it
# reads as two stacked towers, so the porch is dropped and the doors stand on the wall run.
GATE_V_ROWS = {"gate_v_3.png": (250, 816)}


def shifted(mask: np.ndarray, dy: int, dx: int) -> np.ndarray:
    """`mask` moved by (dy, dx) rows and columns, with zeros shifted in (np.roll would wrap round the edges)."""
    out = np.zeros_like(mask)
    h, w = mask.shape
    out[max(0, dy) : h + min(0, dy), max(0, dx) : w + min(0, dx)] = mask[max(0, -dy) : h - max(0, dy), max(0, -dx) : w - max(0, dx)]
    return out


def lamp_mask(src: np.ndarray, rows: tuple[int, int], centre: int, grow: int = 9) -> np.ndarray:
    """Soft mask (rows x all columns) of the glowing lamp near `centre` plus its metal cap and rim."""
    a = src[rows[0] : rows[1]]
    rgb = a[..., :3] / np.maximum(a[..., 3:4], 1e-4)
    glow = (rgb[..., 0] > 0.85) & (rgb[..., 1] > 0.45) & (rgb[..., 1] < 0.85) & (rgb[..., 2] < 0.3) & (a[..., 3] > 0.5)
    glow[:, : max(0, centre - 120)] = False
    glow[:, centre + 120 :] = False
    mask = glow.astype(np.float32)
    grown = mask.copy()
    for dy in range(-4 * grow, grow + 1):  # ellipse dilation by shifting (no scipy): the cap sits above the glow
        ry = 4 * grow if dy < 0 else grow
        for dx in range(-grow, grow + 1):
            if (dx / grow) ** 2 + (dy / ry) ** 2 <= 1.0:
                grown = np.maximum(grown, shifted(mask, dy, dx))
    k = np.ones(5, np.float32) / 5  # soften the edge
    for axis in (0, 1):
        grown = np.apply_along_axis(lambda v: np.convolve(v, k, mode="same"), axis, grown)
    return grown


def gatehouse_vertical(src: np.ndarray, wall: np.ndarray, rise: float = 1.15, rows: tuple[int, int] | None = None) -> np.ndarray:
    """Gatehouse for a north-south wall: cut the rows where the piece is wider than the wall band, fit it
    into the tile and lay it over the real vertical wall tile, so the band runs on above and below.
    `rows` keeps a larger part of the picture: the roof lamp that pokes above the roof edge (only the lamp, the
    band around it is the wall's) and everything down to the foot of the doors."""
    x0, y0, x1, y1 = bbox(src)
    m = src[..., 3] > 0.5
    cols = np.where(m.any(axis=1), m.shape[1] - 1 - m[:, ::-1].argmax(axis=1) - m.argmax(axis=1) + 1, 0).astype(float)
    cols = np.convolve(cols, np.ones(9) / 9, mode="same")
    edge = max(8, int(0.07 * (y1 - y0)))
    stub = float(np.median(np.concatenate([cols[y0 : y0 + edge], cols[y1 - edge : y1]])))
    tall = cols > rise * stub
    centre = (y0 + y1) // 2
    if not tall[centre]:
        raise SystemExit("no gatehouse wider than the wall band in the middle of this picture")
    a = b = centre
    while a > y0 and tall[a - 1]:
        a -= 1
    while b < y1 - 1 and tall[b + 1]:
        b += 1
    top, bottom = max(y0, a - 2), min(y1, b + 3)
    px0, _, px1, _ = bbox(src[top:bottom])
    if rows is not None:
        lamp_top, bottom = rows
        bottom = min(bottom, y1)
        piece = src[lamp_top:bottom, px0:px1].copy()
        cx = (px0 + px1) // 2
        keep = lamp_mask(src, (lamp_top, top), cx)[:, px0:px1]  # rows above the roof edge: the lamp only
        piece[: top - lamp_top] *= keep[..., None]
    else:
        piece = src[top:bottom, px0:px1]
    # The next cell south starts PERIOD_V rows down and draws in front, so keep the whole gate above that line.
    f = min((PERIOD_V - 4) / piece.shape[0], (SIZE - 56) / piece.shape[1])
    piece = resize(piece, f)
    layer = canvas()
    paste_bottom(layer, piece, (SIZE - piece.shape[1]) // 2, PERIOD_V)
    return layer + (1 - layer[..., 3:4]) * wall


def prop(src: np.ndarray, bottom: int = SIZE - BOTTOM - 4) -> np.ndarray:
    """Compact prop: crop to content, fit inside the tile with a margin, centred, its last row on `bottom`."""
    x0, y0, x1, y1 = bbox(src)
    src = src[y0:y1, x0:x1]
    f = min((SIZE - 24) / src.shape[1], min(SIZE - 16, bottom - 8) / src.shape[0])
    src = resize(src, f)
    out = canvas()
    paste_bottom(out, src, (SIZE - src.shape[1]) // 2, bottom)
    return out


# ---------------------------------------------------------------------------------------- commands

def picks() -> dict:
    return json.loads((HERE / "picks.json").read_text())


# Pieces laid over a wall tile: rebuilding the wall rebuilds them too, so the set never mixes two wall versions.
DEPENDANTS = {"wall_horizontal": ["wall_corner", "gate_horizontal"], "wall_vertical": ["gate_vertical"]}


def with_dependants(names: list[str]) -> list[str]:
    wanted = set(names or NAMES)
    for name in list(wanted):
        wanted.update(DEPENDANTS.get(name, []))
    return [n for n in NAMES if n in wanted]


def build(names: list[str]) -> None:
    chosen = picks()
    for name in with_dependants(names):
        if name not in chosen:
            print(f"skip {name}: no pick")
            continue
        src = load(RAW / chosen[name])
        if name == "wall_horizontal":
            out = wall_horizontal(src)
        elif name == "wall_vertical":
            out = wall_vertical(src)
        elif name == "gate_horizontal":
            out = landmark_over_wall(src, load_final("wall_horizontal"))
        elif name == "gate_vertical":
            out = gatehouse_vertical(src, load_final("wall_vertical"), rows=GATE_V_ROWS.get(chosen[name]))
        elif name == "wall_corner":
            out = landmark_over_wall(src, load_final("wall_horizontal"))
        elif name == "gate_destroyed":
            # In a north-south wall the next wall segment south draws over every row below PERIOD_V, so the heap
            # sits just under that line: it is hidden by at most its last rows there, and in an east-west wall it
            # still reads as a heap in the middle of the gap.
            out = prop(src, PERIOD_V + 26)
        else:
            out = prop(src)
        save(out, OUT / f"{name}.png")
        print(f"built {name} from {chosen[name]}")


def load_final(name: str) -> np.ndarray:
    return load(OUT / f"{name}.png")


def sheet() -> None:
    SHEETS.mkdir(exist_ok=True)
    groups: dict[str, list[Path]] = {}
    for p in sorted(RAW.glob("*.png")):
        groups.setdefault(p.stem.rsplit("_", 1)[0], []).append(p)
    for group, files in groups.items():
        cell = 360
        img = Image.new("RGB", (cell * len(files), cell + 22), (186, 198, 212))
        d = ImageDraw.Draw(img)
        for i, p in enumerate(files):
            tile = Image.open(p).convert("RGBA")
            tile.thumbnail((cell, cell))
            img.paste(tile, (i * cell + (cell - tile.width) // 2, 22 + (cell - tile.height) // 2), tile)
            d.text((i * cell + 4, 4), f"{p.name} {Image.open(p).size}", fill=(0, 0, 0))
        img.save(SHEETS / f"raw_{group}.png")
        print("wrote", SHEETS / f"raw_{group}.png")


def column_jump(a: np.ndarray, b: np.ndarray) -> float:
    return float(np.abs(a - b).mean())


def verify() -> int:
    bad = 0
    for name in NAMES:
        path = OUT / f"{name}.png"
        if not path.exists():
            print(f"MISSING {name}")
            bad += 1
            continue
        img = Image.open(path)
        a = np.asarray(img.convert("RGBA"), dtype=np.float32) / 255.0
        ok = img.size == (SIZE, SIZE) and img.mode == "RGBA" and a[0, 0, 3] == 0 and a[0, -1, 3] == 0 and a[-1, 0, 3] == 0 and a[-1, -1, 3] == 0
        ok = ok and 0.02 < (a[..., 3] > 0.5).mean() < 0.98
        print(f"{'ok  ' if ok else 'BAD '} {name} {img.size} {img.mode} opaque={(a[..., 3] > 0.5).mean():.2f}")
        bad += not ok
    # Seam: the jump across the tile join must be no bigger than the jump between two neighbouring columns/rows.
    if (OUT / "wall_horizontal.png").exists():
        w = load_final("wall_horizontal")
        join, inner = column_jump(w[:, -1], w[:, 0]), np.median([column_jump(w[:, i], w[:, i + 1]) for i in range(SIZE - 1)])
        print(f"wall_horizontal seam jump {join:.4f} vs typical {inner:.4f}")
        bad += join > 2.5 * inner + 0.01
    if (OUT / "wall_vertical.png").exists():
        v = load_final("wall_vertical")
        join = column_jump(v[PERIOD_V - 1], v[0])
        inner = np.median([column_jump(v[i], v[i + 1]) for i in range(PERIOD_V - 1)])
        overlap = float(np.abs(v[: SIZE - PERIOD_V] - v[PERIOD_V:]).max())
        print(f"wall_vertical seam jump {join:.4f} vs typical {inner:.4f}; overlap mismatch {overlap:.4f}")
        bad += join > 2.5 * inner + 0.01 or overlap > 0.01
    if all((OUT / f"{n}.png").exists() for n in NAMES):  # the test composites need every wall and gate sprite
        SHEETS.mkdir(exist_ok=True)
        strips()
    return int(bad > 0)


def bg(width: int, height: int) -> Image.Image:
    rng = np.random.default_rng(3)
    base = np.full((height, width, 3), (214, 222, 232), np.float32) + rng.normal(0, 3, (height, width, 1))
    return Image.fromarray(np.clip(base, 0, 255).astype(np.uint8), "RGB")


def sprite(name: str, px: int) -> Image.Image:
    return Image.open(OUT / f"{name}.png").convert("RGBA").resize((px, px), Image.LANCZOS)


def strips() -> None:
    """Test strips: 10 segments each way at 128 px/cell, and a small ring at 1080p and 128 px/cell."""
    s = 128
    h = bg(s * 10 + 40, s + 40)
    for i in range(10):
        h.paste(sprite("wall_horizontal", s), (20 + i * s, 20), sprite("wall_horizontal", s))
    h.save(SHEETS / "strip_horizontal.png")
    step = round(s * math.sin(PITCH))
    v = bg(s + 40, step * 9 + s + 40)
    for i in range(10):  # north end first, so nearer (southern) segments draw over their neighbours
        sp = sprite("wall_vertical", s)
        v.paste(sp, (20, 20 + i * step), sp)
    v.save(SHEETS / "strip_vertical.png")
    for px, tag in ((40, "1080p"), (128, "close")):
        ring(px).save(SHEETS / f"ring_{tag}.png")


def ring(px: int) -> Image.Image:
    """A 13x9-cell ring: corners, walls, N and S gates, W gate, E breach, drawn north to south."""
    cols, rows = 13, 9
    step = px * math.sin(PITCH)
    img = bg(round(cols * px + 2 * px), round(rows * step + 2.2 * px))
    kinds = {}
    for x in range(cols):
        kinds[(x, 0)] = "wall_horizontal"
        kinds[(x, rows - 1)] = "wall_horizontal"
    for y in range(rows):
        kinds[(0, y)] = "wall_vertical"
        kinds[(cols - 1, y)] = "wall_vertical"
    for c in ((0, 0), (cols - 1, 0), (0, rows - 1), (cols - 1, rows - 1)):
        kinds[c] = "wall_corner"
    kinds[(6, 0)] = kinds[(6, rows - 1)] = "gate_horizontal"
    kinds[(0, 4)] = "gate_vertical"
    kinds[(cols - 1, 4)] = "gate_destroyed"
    for (x, y), name in sorted(kinds.items(), key=lambda kv: (kv[0][1], kv[0][0])):
        sp = sprite(name, px)
        img.paste(sp, (round(px + x * px), round(px * 0.6 + (y + 1) * step - px)), sp)
    return img


UNITS = HERE.parent.parent / "godot/assets/units/painted"
FEET_FROM_BOTTOM = 24 / 512  # unit_view.gd: feet row above the bottom of a unit canvas
FIGURE_UNITS = {"worker": 1.9, "guard": 1.9, "rifleman": 1.9, "swarmer": 1.5, "spitter": 1.8, "brute": 2.5, "behemoth": 3.8}


def unit_sprite(kind: str, px_per_unit: float, flip: bool = False) -> tuple[Image.Image, int]:
    """A unit pose scaled as unit_view.gd scales it (figure height in world units), and its feet row."""
    img = Image.open(UNITS / f"{kind}.png").convert("RGBA")
    a = np.asarray(img)[..., 3] > 127
    feet = round(img.height * (1 - FEET_FROM_BOTTOM))
    top = int(np.where(a.any(axis=1))[0].min())
    f = FIGURE_UNITS[kind] * px_per_unit / (feet - top)
    img = img.resize((round(img.width * f), round(img.height * f)), Image.LANCZOS)
    if flip:
        img = img.transpose(Image.FLIP_LEFT_RIGHT)
    return img, round(feet * f)


def mockup(px: int = 40) -> dict:
    """The ticket asks the wall to partly hide units standing behind it. On screen a wall tile is `px` wide and
    its cell is px * sin(54 deg) deep. The sprite's bottom edge is the wall cell's south edge, so a unit's feet
    are `depth` above it with the unit on the next cell's south edge (edge contact) and `1.5 * depth` above it
    when the unit is centred in that cell, which is where the sim puts it (`Map::cell_center`).
    Units north of the wall are drawn first (behind it), units south of it after (in front)."""
    if not (UNITS / "swarmer.png").exists():
        print("mockup skipped: restore godot/assets/units/painted (dvc pull) first")
        return {}
    depth = px * math.sin(PITCH)
    wall = np.asarray(Image.open(OUT / "wall_horizontal.png").convert("RGBA"))[..., 3] > 127
    wall_px = (SIZE - int(np.where(wall.any(axis=1))[0].min())) / SIZE * px  # wall art height above the sprite bottom
    numbers = {"wall_px": wall_px, "edge_cover_px": wall_px - depth, "centre_clear_px": 1.5 * depth - wall_px,
               "centre_wall_px_needed": 1.5 * depth + 6}
    cols, margin = 9, 3 * px
    img = bg(cols * px + 2 * px, round(margin + 2.6 * px + 1.2 * px))
    base = margin + 1.3 * px  # screen row of the wall's camera-side edge
    kinds = ["wall_corner"] + ["wall_horizontal"] * 3 + ["gate_horizontal"] + ["wall_horizontal"] * 3 + ["wall_corner"]
    # (kind, column centre in cells, feet offset north of the wall's north edge in cells, flip)
    behind = [("swarmer", 1.5, 0.0, False), ("brute", 3.5, 0.0, True),
              ("worker", 5.5, 0.5, False), ("rifleman", 6.5, 0.5, False), ("spitter", 7.5, 0.5, True)]
    for kind, cx, off, flip in behind:
        spr, feet = unit_sprite(kind, px, flip)
        fy = base - depth * (1 + off)
        img.paste(spr, (round(px + cx * px - spr.width / 2), round(fy - feet)), spr)
    for i, name in enumerate(kinds):
        spr = sprite(name, px)
        img.paste(spr, (px + i * px, round(base - px)), spr)
    spr, feet = unit_sprite("guard", px)
    img.paste(spr, (round(px + 2.5 * px - spr.width / 2), round(base + 0.35 * px - feet + px * 0.1)), spr)
    img.save(SHEETS / "units_behind_wall.png")
    # Annotated 4x copy: guide lines across the scene, labels in a margin on the right.
    z, side = 4, 520
    big = Image.new("RGB", (img.width * z + side, img.height * z), (214, 222, 232))
    big.paste(img.resize((img.width * z, img.height * z), Image.NEAREST), (0, 0))
    d = ImageDraw.Draw(big)
    font = ImageFont.load_default(size=22)
    right = img.width * z
    for y1, colour, text in ((base - wall_px, (0, 0, 0), f"wall top, {wall_px:.1f} px"),
                             (base - depth, (200, 40, 40), "feet on the next cell's south edge"),
                             (base - 1.5 * depth, (30, 90, 200), "feet at the next cell's centre")):
        y = round(y1 * z)
        d.line([(0, y), (right, y)], fill=colour, width=2)
        d.text((right + 12, y - 12), text, fill=colour, font=font)
    d.text((12, 8), f"{px} px per cell (1080p). Left two units: edge contact. Right three: centred in the cell, where the sim puts them.", fill=(0, 0, 0), font=font)
    big.save(SHEETS / "units_behind_wall_4x.png")
    print(f"wall {numbers['wall_px']:.1f} px tall at {px} px/cell, cell depth {depth:.1f}: edge contact hides "
          f"{numbers['edge_cover_px']:.1f} px, a unit centred in the next cell clears the wall by {numbers['centre_clear_px']:.1f} px")
    print("wrote", SHEETS / "units_behind_wall.png")
    return numbers


def main(argv: list[str]) -> int:
    if not argv or argv[0] not in ("sheet", "build", "verify", "mockup"):
        sys.exit(__doc__)
    if argv[0] == "sheet":
        sheet()
    elif argv[0] == "mockup":
        SHEETS.mkdir(exist_ok=True)
        mockup()
    elif argv[0] == "build":
        build(argv[1:])
    else:
        return verify()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
