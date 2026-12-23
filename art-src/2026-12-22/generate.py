#!/usr/bin/env python3
"""HPA-752 raw art: underground cutaway pictures and button icons, generated with Codex.

Every candidate is one non-interactive Codex run using its built-in image generation:

    codex exec --model gpt-6-luna -c model_reasoning_effort=xhigh -s workspace-write \
        -C <repo> -i <reference.png>... -   (prompt on stdin)

Run from the repository root:

    python3 art-src/2026-12-22/generate.py <group or name ...> [--n 2]

Groups: cavern (room_empty), rooms (the six built rooms), backdrop (room_dig, rock_wall, shaft,
surface_strip), icons. `rooms` uses the empty cavern named in `picks.json` as its first reference, so
run `cavern` and pick one first. Raw candidates land in `raw/<name>_<k>.png` next to this file;
`process.py` turns the chosen ones into the runtime PNGs. An existing candidate is kept: delete it to
redo it. room_coal_vein_1 and _2 came from an earlier, weaker colour line ("pale sandy-brown lamp
light") and were replaced by _3 and _4.
"""

import json
import os
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
REL = HERE.relative_to(REPO)
RAW = HERE / "raw"
ICONS = "godot/assets/ui/icons"
ICON_SOURCES = "art-src/2026-11-09/icons"
CODEX = ["codex", "exec", "--model", "gpt-6-luna", "-c", "model_reasoning_effort=xhigh", "-s", "workspace-write"]
LOGS = Path(tempfile.gettempdir()) / "hpa752-codex-logs"

STYLE = (
    "Painted game art in the cohesive 'Frostline' winter-survival style of the reference pictures: cold "
    "blue-grey riveted steel, weathered timber, dark rock, packed snow and icicles, warm orange accents "
    "and lantern glows, teal crystal light. Soft painterly shading, crisp readable shapes, a slight dark "
    "outline. No text, letters, numbers, logos or signs anywhere."
)

ROOM_RULES = (
    "A cutaway interior of one underground cavern room of a frozen city, seen straight from the front like "
    "a cross-section (dollhouse view): a flat floor along the bottom, a rough dark rock ceiling and rock "
    "side walls framing the room. The cavern fills the whole picture edge to edge, fully opaque, with no "
    "border, no rounded frame and no transparency. The picture will be cropped to 1.84:1, so keep "
    "everything important in the central horizontal band. It is shown very small, about 200 x 110 pixels: "
    "ONE large, simple main shape, a little left of centre, filling most of the room's height, only a few "
    "big supporting props, and strong contrast between the shapes and the back wall. Keep the bottom right "
    "corner (the right quarter of the width, the bottom third of the height) calm, dim and empty, because "
    "the game draws a number there. No people and no creatures."
)

ICON_RULES = (
    "A single game button icon in the same painted style as the reference icons: one centred object, a "
    "chunky bold silhouette with a dark outline, lit from the upper left, a little snow on top and a few "
    "small icicles, on a fully transparent background (RGBA PNG). It is shown at 40 x 40 pixels on a dark "
    "round button, so use very few large shapes, no fine detail and strong contrast against dark navy. No "
    "background disc, no frame around it, no ground, no cast shadow."
)


def room(icon: str, colour: str, subject: str):
    return (
        "a wide landscape image",
        ["cavern", f"{ICONS}/underground/{icon}.png"],
        f"{ROOM_RULES} The first reference picture is the empty cavern: keep its camera, framing, floor "
        "height and rock style, and furnish it. The second reference is this room's icon: use the same "
        f"machines and props, seen inside the cavern. The whole room is bathed in {colour}, so it can be "
        f"told apart from the other rooms by colour alone. What is in the room: {subject}",
    )


def icon(subject: str):
    refs = [f"{ICON_SOURCES}/{n}.png" for n in ("pause", "rally", "locked")]
    return ("a square image", refs, f"{ICON_RULES} The icon: {subject}")


# name -> (aspect, references, prompt). The reference "cavern" is the empty cavern chosen in picks.json.
SPECS = {
    "room_empty": (
        "a wide landscape image",
        [f"{ICONS}/underground/excavate.png", f"{ICONS}/underground/deep_mine.png", "godot/assets/structures/painted/depot.png"],
        f"{ROOM_RULES} This room is empty: freshly dug out, bare rock with pick marks, a flat floor and a "
        "little rubble in the left corner. Dim, neutral, cold blue-grey light, dark and calm. Nothing else "
        "in it: no furniture, no machines, no lamps.",
    ),
    "room_shelter": room(
        "shelter", "warm orange light",
        "living quarters, with a big two-tier bunk bed piled with thick blankets and a round iron stove "
        "with a glowing fire and a chimney pipe.",
    ),
    "room_greenhouse": room(
        "greenhouse", "fresh leaf-green light",
        "rows of big leafy green plants in long planter troughs on racks under bright grow lamps.",
    ),
    "room_coal_vein": room(
        "coal_vein", "a strong golden ochre-yellow lamp light that clearly tints the rock walls and floor sandy brown",
        "a thick glossy black coal seam running across the back rock wall, two pickaxes, and a heaped coal "
        "cart on short rails.",
    ),
    "room_geothermal_tap": room(
        "geothermal_tap", "a deep red-orange magma glow",
        "a very large steel pipe with a big round valve wheel and a pressure gauge, rising out of a crack "
        "of glowing magma in the floor.",
    ),
    "room_lab": room(
        "lab", "teal light",
        "a laboratory with long benches, big glass flasks glowing teal and large screens on the back wall.",
    ),
    "room_deep_mine": room(
        "deep_mine", "cold violet-blue light",
        "a timber-framed mine tunnel with a scrap-metal hoist (a winch wheel and hook lifting a crate of "
        "rusty gears and metal plates) and rails running into the dark.",
    ),
    "room_dig": (
        "a very wide 3:1 panorama",
        [f"{ICONS}/underground/excavate.png", "cavern"],
        "One long, half-dug horizontal tunnel underground, seen straight from the front in cross-section, "
        "fully opaque and filling the picture edge to edge. LEFT half: a pickaxe, a heap of broken rubble "
        "and a work lamp throwing warm orange light on the rough tunnel face. RIGHT half: solid dark undug "
        "rock, plain and calm with almost no detail, because the game draws the dig progress there. The "
        "picture will be cropped to a long 3.26:1 band, so keep every prop inside the middle 45% of the "
        "height and make the props large. No people.",
    ),
    "rock_wall": (
        "a square image",
        [f"{ICONS}/underground/coal_vein.png", f"{ICONS}/underground/deep_mine.png"],
        "A seamless tileable texture of dark underground rock, the backdrop around the cavern rooms: cold "
        "charcoal blue-grey stone, irregular medium-sized rock facets and thin cracks, soft even lighting "
        "from the upper left, dark and low in contrast so that bright rooms drawn on top stand out. No "
        "focal point, no large unique features, no snow, no crystals, the same density and brightness "
        "everywhere, fully opaque, no vignette. It must repeat in both directions. Use the references only "
        "for how rock is painted.",
    ),
    "shaft": (
        "a tall portrait image",
        [f"{ICONS}/underground/deep_mine.png", "godot/assets/structures/painted/depot.png"],
        "A vertical mine lift shaft seen straight from the front, flat, with no perspective: a very dark "
        "shaft interior, two thick vertical riveted steel guide rails, a ladder with evenly spaced "
        "identical rungs between them and one lift cable. A perfectly repeating pattern from top to bottom: "
        "it runs off the top and bottom edges, with no platforms, no lamps and no unique features. The two "
        "rails stand inside the middle 60% of the width, near its edges, with plain dark rock outside them. "
        "Fully opaque.",
    ),
    "surface_strip": (
        "a very wide 3:1 panorama",
        ["godot/assets/structures/painted/depot.png", "godot/assets/structures/painted/bunkhouse.png"],
        "One long snowy ground line seen straight from the side, flat, with no perspective: soft rounded "
        "snow drifts with cool blue shadows, a few small icy rocks, and a thin band of dark frozen soil "
        "along its bottom. The strip runs along the very bottom of the picture, is only about one sixth of "
        "the picture height, keeps roughly the same height from left to right and runs off both the left "
        "and right edges. Everything above the snow is fully transparent (RGBA PNG): no sky, no buildings, "
        "no trees. Use the references only for how snow is painted.",
    ),
    "range": icon(
        "attack range. A small bold red and white round target (bullseye) in the middle, inside a thick "
        "DASHED ring made of separate bright steel segments with clear gaps between them, well apart from "
        "the target."
    ),
    "play": icon(
        "start or resume. One thick right-pointing triangle of riveted steel with a glowing orange face, "
        "built like the steel slabs of the pause icon."
    ),
    "restart": icon(
        "play again. One thick circular arrow, about three quarters of a circle with one large arrowhead, "
        "riveted steel with orange accents."
    ),
    "quit": icon(
        "quit the game. An open steel door in its frame with one big bold orange arrow pointing out of the "
        "doorway to the right."
    ),
    "story": icon(
        "watch the story. A thick open book seen from the front, with warm glowing pages and an orange "
        "ribbon bookmark."
    ),
    "confirm": icon("confirm. One very thick green check mark, riveted steel with bright green enamel."),
    "cancel": icon("cancel. One very thick red X cross, riveted steel with bright red enamel."),
}

GROUPS = {
    "cavern": ["room_empty"],
    "rooms": ["room_shelter", "room_greenhouse", "room_coal_vein", "room_geothermal_tap", "room_lab", "room_deep_mine"],
    "backdrop": ["room_dig", "rock_wall", "shaft", "surface_strip"],
    "icons": ["range", "play", "restart", "quit", "story", "confirm", "cancel"],
}


def reference_path(name: str) -> str:
    """Repo-relative path of one reference picture."""
    if name == "cavern":
        return str((RAW / json.loads((HERE / "picks.json").read_text())["room_empty"]).relative_to(REPO))
    return name


def job(name: str, k: int):
    aspect, refs, prompt = SPECS[name]
    out = REL / "raw" / f"{name}_{k}.png"
    paths = [reference_path(r) for r in refs]
    missing = [p for p in paths if not (REPO / p).exists()]
    if missing:
        sys.exit(f"missing reference pictures (restore them with dvc first): {missing}")
    lead = (
        "Use your built-in image generation tool to create ONE image, then save it. Do not write code to draw "
        "it; it must come from image generation.\n\n"
        f"Attached references (also on disk): {', '.join(paths)}. They show the painting style, light and "
        "palette of the game.\n\n"
        f"Image: {aspect}. {prompt}\n\nStyle: {STYLE}\n\n"
        f"Save the generated image, unmodified, as {out} (copy the original file the image tool produced; do "
        "not re-encode, resize or edit it). Then reply with the original generated file path, its pixel size "
        "and mode, and whether the background is transparent."
    )
    return out, paths, lead


def run(j) -> tuple[bool, str]:
    out, refs, prompt = j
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
    line = f"{'OK  ' if ok else 'FAIL'} {out} rc={rc} {time.time() - start:.0f}s log={log}"
    print(line, flush=True)
    return ok, line


def main(argv) -> int:
    n = 2
    if "--n" in argv:
        i = argv.index("--n")
        n = int(argv[i + 1])
        del argv[i : i + 2]
    names = list(dict.fromkeys(name for a in argv for name in GROUPS.get(a, [a])))  # once each
    if not names or any(name not in SPECS for name in names):
        sys.exit(__doc__)
    RAW.mkdir(exist_ok=True)
    LOGS.mkdir(parents=True, exist_ok=True)
    jobs = [job(name, k) for name in names for k in range(1, n + 1) if not (RAW / f"{name}_{k}.png").exists()]
    with ThreadPoolExecutor(max_workers=int(os.environ.get("JOBS", "6"))) as pool:
        results = list(pool.map(run, jobs))
    failed = sum(not ok for ok, _ in results)
    print(f"{len(results) - failed} of {len(results)} jobs made a picture", flush=True)
    return int(failed > 0)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
