# Winter-city art — HPA-290

Three self-contained glTF 2.0 binary resource props with one shared material per prop — per-piece colors ride `COLOR_0` vertex colors, so every model renders as a single surface — plus the snow albedo used by `battlefield.tscn`. No external model downloads, plug-ins or runtime generation. Ruins and structures render painted PNG sprites from `godot/assets/structures/painted/` (HPA-1108).

| Asset | Triangles | Use |
| --- | ---: | --- |
| `ration_cache.glb` | 120 | Food: stacked orange ration cases with ivory straps |
| `scrap_ruin.glb` | 84 | Scrap: rusted metal salvage frame and loose girders |
| `coal_seam.glb` | 112 | Coal: angular charcoal outcrop with a snow crest |

Every resource fits one cell with a ground-level origin; gathering picks against the projected art bounds, so the whole silhouette stays clickable at any window size or zoom.

Node name/type suffixes and LOD generation are disabled in the `.glb.import` files (`-col`, `-rigid`, `-navmesh` style names can never add physics, navigation or occluders to static art), and `winter_glb_import.gd` enables vertex-color albedo on the imported material — Godot imports `COLOR_0` but does not honor it without that opt-in. The gameplay smoke still sweeps every imported prop for gameplay nodes. Resource roots retain the bridge's visibility, picking and depletion behavior.

Models were authored for this repository on 2026-10-28 using [the Blender source](../../../scripts/build_winter_assets.py), exported with Blender 5.2.1 LTS. To regenerate from the repository root:

```sh
blender --background --factory-startup --python-exit-code 1 --python scripts/build_winter_assets.py
```

`--python-exit-code 1` makes a failed export assert fail the whole command instead of leaving a mixed stale/fresh GLB set under a success status. The exporter asserts bounds and triangle budgets. Commit the `.glb.import` and PNG `.import` settings; Godot recreates the ignored `.godot/` cache.

`snow_albedo.png` is an Imagegen-generated texture, created 2026-10-28 at 1254² and shipped at 1024² VRAM-compressed. Prompt: seamless top-down compacted off-white snow, subtle pale blue-grey windswept ice patches, sparse shallow fissures, low-contrast broad polygonal painterly shapes, neutral diffuse lighting; no objects, directional shadows, landmarks or text. The ground material uses one planar sample at one tile per eight world units — `battlefield.gd` derives the ground `BoxMesh` and its `uv1_scale` from `map_layout_snapshot()` ((96, 48, 1) on the 256×192 face, i.e. 32×24 effective top-face repeats through the BoxMesh UV atlas, the same per-world-unit density as the old 128×96 face) — a flat plane needs no triplanar triple-sample. No hand-painted road or terrain features imply additional gameplay geometry.
