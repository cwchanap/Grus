#!/usr/bin/env python3
"""HPA-1105 raw art: painted Walls, Gates and ruins, generated with Codex.

Every candidate is one non-interactive Codex run using its built-in image generation:

    codex exec --model gpt-6-luna -c model_reasoning_effort=xhigh -s workspace-write \
        -C <repo> -i <reference.png>... -   (prompt on stdin)

Run from the repository root:

    python3 art-src/2026-12-19/generate.py walls [name ...] [--n 3]   # wall_h, wall_v, wall_corner
    python3 art-src/2026-12-19/generate.py ruins [name ...] [--n 3]   # ruin_building, ruin_vehicle, ruin_debris
    python3 art-src/2026-12-19/generate.py gates [name ...] [--n 3]   # gate_h, gate_v, gate_destroyed

`gates` feeds the processed wall tiles (`painted/wall_horizontal.png`, `painted/wall_vertical.png`)
in as references, so run `process.py build` on the walls first. Raw candidates land in
`raw/<name>_<k>.png` next to this file (references in `raw/refs/`); `process.py` turns the chosen
ones into the runtime sprites.
"""

import os
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from PIL import Image

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
REL = HERE.relative_to(REPO)
RAW = HERE / "raw"
REFS = RAW / "refs"
PAINTED = "godot/assets/structures/painted"
KEY_ART = REPO / "godot/assets/ui/frostline/screens/start_key_art.png"
CODEX = ["codex", "exec", "--model", "gpt-6-luna", "-c", "model_reasoning_effort=xhigh", "-s", "workspace-write"]
LOGS = Path(tempfile.gettempdir()) / "hpa1105-codex-logs"

STYLE = (
    "Painted game art in the cohesive 'Frostline' winter-survival style of the reference pictures: chunky "
    "grey stone blocks and cold blue-grey riveted steel, packed snow and icicles, warm orange accents "
    "(hazard stripes, banners, a small lantern glow). Soft painterly shading, crisp readable shapes, a slight "
    "dark outline, lit from the upper left. High three-quarter view exactly like the attached building "
    "sprites (an orthographic camera tilted about 54 degrees down, looking north). The object is only about "
    "40 px wide in play, so keep the shapes big, simple and high-contrast. No text, letters or numbers. "
    "The subject alone on a fully transparent background (RGBA PNG): no ground, no cast shadow, no snow "
    "patch under it, no scenery. If transparency is impossible, use a flat solid #FF00FF background with "
    "nothing else on it, and say so."
)

WALL_RULES = (
    "Plain repeating masonry with no unique features: no gate, no tower, no pillar, no banner, no lantern, "
    "no pipes, so any slice of it looks like any other slice. Big grey stone blocks, a few orange "
    "hazard-striped steel bands that repeat evenly, snow capping the top with a few icicles."
)

# name -> (aspect, references, prompt). Reference names: 'rampart' (Start key-art crop), a painted
# building sprite, or a processed wall tile written by process.py.
SPECS = {
    "wall_h": (
        "a wide landscape image, 3:2",
        ["rampart", "gun_turret"],
        "One long straight stretch of the city's rampart wall, an east-west run: it crosses the whole image "
        "from the left edge to the right edge, cut off by both edges, with exactly the same height and "
        "thickness all along. We see the tall stone front face at the bottom (about 60% of the wall's visible "
        "height) and the flat snow-covered coping top above it (about 40%). The wall is tall and chunky and "
        "fills about 80% of the image height, its bottom edge close to the bottom of the image, empty "
        "transparent space above it. " + WALL_RULES + " Match the rampart in the first reference picture.",
    ),
    "wall_v": (
        "a tall portrait image, 2:3",
        ["rampart", "gun_turret"],
        "One long straight stretch of the same rampart wall, a north-south run: it crosses the whole image "
        "from the top edge to the bottom edge, cut off by both edges, with exactly the same width all along. "
        "Because we look down at it, we mostly see its flat snow-covered top as a vertical band (about 55% of "
        "the image width, centred horizontally) made of stone coping blocks, with only a narrow sliver of "
        "stone side face visible on the left and right edges of the band. " + WALL_RULES + " Match the "
        "rampart in the first reference picture.",
    ),
    "wall_corner": (
        "a square image",
        ["rampart", "gun_turret"],
        "A squat, chunky stone corner bastion of the city rampart, looking the same from all four ring "
        "corners: a square stone tower seen from the south, clearly taller than the wall (the wall is about "
        "60% of its height), its straight vertical sides touching the left and right edges of the image, "
        "front face at the bottom of the image. Big stone blocks with riveted steel corner bands and orange "
        "hazard stripes, a snow-covered flat top with a low parapet and one small glowing orange lantern. "
        "Symmetric left to right. Match the corner towers in the first reference picture, without any "
        "turret on top.",
    ),
    "gate_h": (
        "a square image",
        ["wall_h", "rampart", "gun_turret"],
        "A fortified city gate set into the middle of the rampart wall, an east-west run. On the far left and "
        "far right the wall continues to the image edges with exactly the same height, thickness and stone as "
        "the first reference picture (the wall tile), and the gate sits in the middle 60% of the width. The "
        "gate: two tall stone piers with snow caps flanking a heavy closed double steel gate with orange "
        "hazard stripes under a stone arched lintel, a small glowing orange lantern above. It is clearly a "
        "gate: taller than the wall, with a dark framed doorway. Bottom of the gate at the bottom of the "
        "image. Seen from the south at the three-quarter view.",
    ),
    "gate_v": (
        "a square image",
        ["wall_v", "rampart", "gun_turret"],
        "A fortified city gate set into a rampart wall that runs north-south (up and down the image). Above "
        "and below the gate the wall continues to the top and bottom edges as the same vertical band, with "
        "exactly the same width and stone as the first reference picture (the wall tile). Seen from above and "
        "from the south: the gatehouse in the middle is wider than the wall band, with two tall stone piers "
        "with snow caps at its north and south ends, a small glowing orange lantern on each pier, and between "
        "them the heavy closed steel double gate with orange hazard stripes, a stone lintel beam crossing "
        "from left to right. Clearly a gate, taller and wider than the wall.",
    ),
    "gate_destroyed": (
        "a square image",
        ["wall_h", "rampart", "gun_turret"],
        "The city gate of the rampart wall after it fell, a breach in the wall: the two flanking piers are shattered to "
        "low jagged stumps, a heap of broken stone blocks and snow lies low between them, the steel gate "
        "leaves are bent and lying broken in the rubble with twisted steel frame and orange hazard fragments "
        "sticking out. Everything is low, under 40% of the wall's height, so the open gap in the wall is "
        "obvious and units could walk over it; no standing wall. Dark scorched stone and ice. A scatter of "
        "rubble reaching the left and right edges. Bottom of the rubble at the bottom of the image, centred, "
        "readable when tiny. Seen from the south at the three-quarter view like the gate reference.",
    ),
    "ruin_building": (
        "a square image",
        ["barracks", "depot", "gun_turret"],
        "A ruined, collapsed building prop for the frozen wasteland: the shattered remains of a two-storey "
        "brick and concrete building, one corner of wall still standing with empty black window holes, the "
        "roof caved in, a heap of rubble, bent rebar and broken beams, everything half buried in snow with "
        "icicles. Dead and derelict: muted weathered grey-brown and charred stone, no lit windows, no "
        "orange glow, so it clearly differs from the lit, warm player buildings. One compact object centred "
        "in the image, filling about 85% of it, its base close to the bottom of the image.",
    ),
    "ruin_vehicle": (
        "a square image",
        ["barracks", "depot", "gun_turret"],
        "A wrecked, abandoned armoured cargo truck prop for the frozen wasteland: tipped a little on its "
        "side, burst tyres, doors hanging open, smashed windows, rust and peeling paint with a few faded "
        "orange patches, deep snow drifted on its roof and around its wheels, icicles. Dead and derelict: "
        "muted weathered colours, no lights. One compact object centred in the image, filling about 85% of "
        "it, its base close to the bottom of the image.",
    ),
    "ruin_debris": (
        "a square image",
        ["barracks", "depot", "gun_turret"],
        "A frozen debris pile prop for the frozen wasteland: a heap of broken concrete slabs, twisted steel "
        "girders, snapped lamp post, crushed shipping crates and barrels, all encased in ice and snow, "
        "icicles, a few ice crystals. Dead and derelict: muted weathered grey-brown and blue-grey, no "
        "lights. One compact mound centred in the image, filling about 85% of it, its base close to the "
        "bottom of the image.",
    ),
}


GROUPS = {
    "walls": ["wall_h", "wall_v", "wall_corner"],
    "ruins": ["ruin_building", "ruin_vehicle", "ruin_debris"],
    "gates": ["gate_h", "gate_v", "gate_destroyed"],
}

# Processed wall tiles live under their runtime names.
TILE_PATHS = {
    "wall_h": f"{PAINTED}/wall_horizontal.png",
    "wall_v": f"{PAINTED}/wall_vertical.png",
}


def reference_path(name: str) -> str:
    """Repo-relative path of one reference picture, written to raw/refs/ when it is derived."""
    if name == "rampart":  # the stone ramparts on the Start screen
        REFS.mkdir(parents=True, exist_ok=True)
        out = REFS / "rampart.png"
        if not out.exists():
            Image.open(KEY_ART).convert("RGB").crop((520, 500, 1120, 700)).resize((1200, 400)).save(out)
        return str(out.relative_to(REPO))
    return TILE_PATHS.get(name, f"{PAINTED}/{name}.png")


def job(name: str, k: int):
    aspect, refs, prompt = SPECS[name]
    out = REL / "raw" / f"{name}_{k}.png"
    paths = [reference_path(r) for r in refs]
    missing = [p for p in paths if not (REPO / p).exists()]
    if missing:
        sys.exit(f"missing reference pictures (restore them with dvc / run process.py first): {missing}")
    lead = (
        "Use your built-in image generation tool to create ONE image, then save it. Do not write code to draw "
        "it; it must come from image generation.\n\n"
        f"Attached references (also on disk): {', '.join(paths)}. The painted building sprites show the exact "
        "rendering style, camera angle, light and palette; the rampart picture shows the stone walls to match.\n\n"
        f"Image: {aspect}. {prompt}\n\nStyle: {STYLE}\n\n"
        f"Save the generated image, unmodified, as {out} (copy the original file the image tool produced; do "
        "not re-encode, resize or edit it). Then reply with the original generated file path, its pixel size "
        "and mode, and whether the background is transparent."
    )
    return out, paths, lead


def run(j) -> str:
    out, refs, prompt = j
    LOGS.mkdir(parents=True, exist_ok=True)
    log = LOGS / f"{out.stem}.log"
    cmd = CODEX + ["-C", str(REPO)]
    for r in refs:
        cmd += ["-i", r]
    cmd += ["-o", str(LOGS / f"{out.stem}.last.txt"), "-"]
    start = time.time()
    with open(log, "w") as fh:
        rc = subprocess.run(cmd, input=prompt, text=True, cwd=REPO, stdout=fh, stderr=subprocess.STDOUT).returncode
    path = REPO / out
    ok = rc == 0 and path.exists() and path.stat().st_mtime >= start
    return f"{'OK  ' if ok else 'FAIL'} {out} rc={rc} {time.time() - start:.0f}s log={log}"


def main(argv):
    if not argv or argv[0] not in GROUPS:
        sys.exit(__doc__)
    n = 3
    if "--n" in argv:
        i = argv.index("--n")
        n = int(argv[i + 1])
        del argv[i : i + 2]
    names = argv[1:] or GROUPS[argv[0]]
    (RAW).mkdir(exist_ok=True)
    jobs = [job(name, k) for name in names for k in range(1, n + 1)]
    print(jobs[0][2], "\n---", flush=True)
    with ThreadPoolExecutor(max_workers=int(os.environ.get("JOBS", "6"))) as pool:
        for line in pool.map(run, jobs):
            print(line, flush=True)


if __name__ == "__main__":
    main(sys.argv[1:])
