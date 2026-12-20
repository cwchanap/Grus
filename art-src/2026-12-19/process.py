#!/usr/bin/env python3
"""HPA-1105: turn the chosen raw Codex candidates into the nine runtime sprites and prove they tile.

    python3 art-src/2026-12-19/process.py sheet            # contact sheets of every raw candidate
    python3 art-src/2026-12-19/process.py build [name ...] # picks.json -> godot/assets/structures/painted/
    python3 art-src/2026-12-19/process.py verify           # format + seam checks, writes contact_sheets/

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
from PIL import Image, ImageDraw

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
RAW = HERE / "raw"
SHEETS = HERE / "contact_sheets"
OUT = REPO / "godot/assets/structures/painted"

SIZE = 512
BOTTOM = 6  # transparent rows kept under the art
PITCH = math.radians(54.0)
PERIOD_V = round(SIZE * math.sin(PITCH))  # 414: next cell north, in sprite pixels
WALL_H_HEIGHT = 410  # wall silhouette height in the horizontal tile; leaves headroom for towers and gates
MAX_SQUASH = 0.8  # the wall may be squashed to this fraction of its natural height to hit the target
WALL_V_BAND = 290  # width of the vertical wall band
OVERLAP = 96  # cross-fade length that closes the wrap
EDGE = 56  # gate pieces blend this many px into the neighbouring wall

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
    src = src[:, max(0, centre - SIZE // 2) : centre + SIZE // 2]
    pad = SIZE - src.shape[1]
    if pad > 0:  # band near the source edge: pad with transparent columns
        src = np.pad(src, ((0, 0), (pad // 2, pad - pad // 2), (0, 0)))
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


def gatehouse_vertical(src: np.ndarray, wall: np.ndarray, rise: float = 1.15) -> np.ndarray:
    """Gatehouse for a north-south wall: cut the rows where the piece is wider than the wall band, fit it
    into the tile and lay it over the real vertical wall tile, so the band runs on above and below."""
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
    piece = src[max(y0, a - 2) : min(y1, b + 3)]
    px0, _, px1, _ = bbox(piece)
    piece = piece[:, px0:px1]
    # The next cell south starts PERIOD_V rows down and draws in front, so keep the whole gate above that line.
    f = min((PERIOD_V - 4) / piece.shape[0], (SIZE - 56) / piece.shape[1])
    piece = resize(piece, f)
    layer = canvas()
    paste_bottom(layer, piece, (SIZE - piece.shape[1]) // 2, PERIOD_V)
    return layer + (1 - layer[..., 3:4]) * wall


def fit_width(src: np.ndarray, height_cap: int = SIZE - BOTTOM) -> np.ndarray:
    """Tower or gate: content spans the full tile width, art sits on the bottom row."""
    x0, y0, x1, y1 = bbox(src)
    src = src[y0:y1, x0:x1]
    f = min(SIZE / src.shape[1], height_cap / src.shape[0])
    src = resize(src, f)
    out = canvas()
    paste_bottom(out, src, (SIZE - src.shape[1]) // 2, SIZE - BOTTOM)
    return out


def blend_into(piece: np.ndarray, wall: np.ndarray, axis: int) -> np.ndarray:
    """Cross-fade the first and last EDGE columns (axis 1) or rows (axis 0) of `piece` into `wall`."""
    w = np.zeros(SIZE, np.float32)
    ramp = 1 - smooth(EDGE)
    w[:EDGE], w[-EDGE:] = ramp, ramp[::-1]
    w = w[None, :, None] if axis == 1 else w[:, None, None]
    return w * wall + (1 - w) * piece


def prop(src: np.ndarray) -> np.ndarray:
    """Compact prop: crop to content, fit inside the tile with a margin, centred, on the bottom row."""
    x0, y0, x1, y1 = bbox(src)
    src = src[y0:y1, x0:x1]
    f = min((SIZE - 24) / src.shape[1], (SIZE - 16) / src.shape[0])
    src = resize(src, f)
    out = canvas()
    paste_bottom(out, src, (SIZE - src.shape[1]) // 2, SIZE - BOTTOM - 4)
    return out


# ---------------------------------------------------------------------------------------- commands

def picks() -> dict:
    return json.loads((HERE / "picks.json").read_text())


def build(names: list[str]) -> None:
    chosen = picks()
    for name in names or NAMES:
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
            out = gatehouse_vertical(src, load_final("wall_vertical"))
        elif name == "wall_corner":
            out = landmark_over_wall(src, load_final("wall_horizontal"))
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
        ok = img.size == (SIZE, SIZE) and img.mode == "RGBA" and a[0, 0, 3] == 0 and a[0, -1, 3] == 0 and a[-1, 0, 3] == 0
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


def main(argv: list[str]) -> int:
    if not argv or argv[0] not in ("sheet", "build", "verify"):
        sys.exit(__doc__)
    if argv[0] == "sheet":
        sheet()
    elif argv[0] == "build":
        build(argv[1:])
    else:
        return verify()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
