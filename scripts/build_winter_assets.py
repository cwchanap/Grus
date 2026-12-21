"""Blender source for the HPA-290 winter resource props (ration cache,
scrap ruin, coal seam). HPA-697 and HPA-1108 replaced every building,
Wall/Gate and ruin GLB with painted PNG sprites under
godot/assets/structures/painted/, so this generator no longer authors
them.
Run: blender --background --factory-startup --python-exit-code 1
--python scripts/build_winter_assets.py."""

import json
import math
from pathlib import Path
import random
import struct
import uuid

import bpy
from mathutils import Matrix, Vector
import io_scene_gltf2.blender.exp.material.image as gltf_image_export


OUT = Path(__file__).resolve().parents[1] / "godot/assets/winter"
RNG = random.Random(290)


# Blender 5.2.1's glTF exporter resolves images through the private
# io_scene_gltf2 symbol below; revalidate this patch on any Blender upgrade.
_gather_buffer_view = gltf_image_export.__gather_buffer_view


def _gather_buffer_view_uri_reference(export_image, mime_type, name, export_settings):
    if export_image.original is not None:
        return None, None
    return _gather_buffer_view(export_image, mime_type, name, export_settings)


gltf_image_export.__gather_buffer_view = _gather_buffer_view_uri_reference


def prop_material():
    """One shared material per prop: per-piece colors ride vertex colors so
    every exported model renders as a single surface/draw call."""
    mat = bpy.data.materials.new("Winter prop")
    mat.diffuse_color = (1.0, 1.0, 1.0, 1.0)
    mat.use_nodes = True
    shader = mat.node_tree.nodes.get("Principled BSDF")
    shader.inputs["Base Color"].default_value = (1.0, 1.0, 1.0, 1.0)
    shader.inputs["Roughness"].default_value = 0.92
    return mat


PROP = prop_material()


def tint(obj, hex_color):
    srgb = [int(hex_color[i:i + 2], 16) / 255 for i in (0, 2, 4)]
    linear = [v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4 for v in srgb]
    attribute = obj.data.color_attributes.new(
        name="Color", domain="CORNER", type="FLOAT_COLOR")
    for datum in attribute.data:
        datum.color = (*linear, 1.0)


def box(name, location, size, hex_color, rotation=0, material=None):
    bpy.ops.mesh.primitive_cube_add(size=1, location=location)
    obj = bpy.context.object
    obj.name = name
    obj.dimensions = size
    bpy.ops.object.transform_apply(location=False, rotation=False, scale=True)
    obj.rotation_euler.z = rotation
    obj.data.materials.append(material or PROP)
    tint(obj, hex_color)
    return obj


def rock(name, location, size, hex_color, material=None):
    bpy.ops.mesh.primitive_ico_sphere_add(subdivisions=1, radius=1, location=location)
    obj = bpy.context.object
    obj.name = name
    obj.scale = size
    obj.rotation_euler.z = RNG.uniform(-math.pi, math.pi)
    obj.data.materials.append(material or PROP)
    tint(obj, hex_color)
    return obj


def export(name, resource=False, out_dir=None, footprint=1.0, max_height=None):
    meshes = [obj for obj in bpy.context.scene.objects if obj.type == "MESH"]
    bpy.ops.object.select_all(action="SELECT")
    bpy.context.view_layer.objects.active = meshes[0]
    bpy.ops.object.join()
    obj = bpy.context.object
    obj.name = name
    bpy.context.scene.cursor.location = (0, 0, 0)
    bpy.ops.object.origin_set(type="ORIGIN_CURSOR")
    bpy.ops.object.transform_apply(location=True, rotation=True, scale=True)
    if footprint != 1.0:
        # Buildings are authored at their true catalogue footprint; the
        # view root scales the normalized ±0.5 cell up to it, so authored
        # X/Y shrink to that cell here. Blender Z is Godot Y — heights are
        # world units on both sides and are never touched. Applying the
        # shrink directly to mesh data after join avoids losing shear on
        # tilted parts rotated on X/Y.
        shrink = Matrix.Diagonal((1.0 / footprint, 1.0 / footprint, 1.0, 1.0))
        obj.data.transform(shrink)
    bpy.context.view_layer.update()
    points = [Vector(corner) for corner in obj.bound_box]
    # The runtime scales obstacle X/Z to the authoritative blocked rectangle.
    if not points or not all(abs(p.x) <= 0.5 and abs(p.y) <= 0.5 for p in points):
        raise ValueError(f"{name}: geometry exceeds the normalized footprint")
    if not resource:
        # Scaling assumes the footprint fills the unit square edge-to-edge;
        # under-covering a blocked rect renders walkable cells as open ground.
        if min(p.x for p in points) > -0.499 or max(p.x for p in points) < 0.499:
            raise ValueError(f"{name}: geometry does not cover the horizontal footprint")
        if min(p.y for p in points) > -0.499 or max(p.y for p in points) < 0.499:
            raise ValueError(f"{name}: geometry does not cover the vertical footprint")
    if min(p.z for p in points) < -0.00001:
        raise ValueError(f"{name}: geometry extends below ground")
    height_cap = max_height if max_height is not None else (1 if resource else 2)
    if max(p.z for p in points) > height_cap:
        raise ValueError(f"{name}: geometry exceeds its height limit")
    triangles = sum(len(face.vertices) - 2 for face in obj.data.polygons)
    if triangles >= 4000:
        raise ValueError(f"{name}: triangle budget exceeded ({triangles})")
    destination = (out_dir or OUT) / f"{name}.glb"
    staged = destination.with_name(f".{name}-{uuid.uuid4().hex}.glb")
    staged.touch(exist_ok=False)
    try:
        bpy.ops.export_scene.gltf(
            filepath=str(staged), export_format="GLB",
            use_selection=True, export_yup=True, export_apply=True,
            export_cameras=False, export_lights=False,
            # Keep the texture URI relative to the final output directory.
            export_keep_originals=True,
            export_vertex_color="ACTIVE",
        )
        glb_bytes = staged.read_bytes()
        json_length = struct.unpack_from("<I", glb_bytes, 12)[0]
        gltf = json.loads(glb_bytes[20:20 + json_length])
        images = gltf.get("images", [])
        for image in images:
            if "uri" not in image or "bufferView" in image:
                raise ValueError(f"{name}: texture is not an external URI: {image}")
        if destination.exists():
            staged.chmod(destination.stat().st_mode & 0o7777)
        staged.replace(destination)
    finally:
        staged.unlink(missing_ok=True)
    print(f"WINTER_ASSET_OK {name}: {triangles} triangles")
    bpy.ops.object.delete(use_global=False)


bpy.ops.object.select_all(action="SELECT")
bpy.ops.object.delete(use_global=False)
OUT.mkdir(parents=True, exist_ok=True)
SNOW = "e6eef1"
ICE = "8daebd"
CONCRETE = "727e88"
STEEL = "63594f"
RUST = "aa613e"
ORANGE = "d18a39"
IVORY = "eee3c7"
COAL = "22252d"
COAL_EDGE = "465260"

# Resource art stays in one gather cell, with deliberately different silhouettes.
box("Pallet", (0, 0, 0.065), (0.9, 0.79, 0.13), STEEL)
for x, y, z in [(-0.21, -0.1, 0.28), (0.21, -0.1, 0.28), (0, 0.15, 0.61)]:
    box("Ration case", (x, y, z), (0.38, 0.42, 0.3), ORANGE)
    box("Ivory strap", (x, y - 0.217, z), (0.075, 0.018, 0.29), IVORY)
    box("Snow on lid", (x, y + 0.06, z + 0.16), (0.37, 0.28, 0.03), SNOW)
export("ration_cache", resource=True)

box("Salvage slab", (0, 0, 0.06), (0.9, 0.86, 0.12), CONCRETE)
box("Metal panel", (-0.12, 0.08, 0.3), (0.52, 0.4, 0.18), RUST, 0.3)
box("Snow on panel", (-0.12, 0.08, 0.4), (0.49, 0.37, 0.03), SNOW, 0.3)
for x in (-0.28, 0.28):
    box("Salvage upright", (x, 0.24, 0.49), (0.09, 0.1, 0.74), RUST)
box("Bent lintel", (0, 0.24, 0.85), (0.73, 0.12, 0.12), STEEL, -0.08)
box("Loose girder", (0.07, -0.22, 0.22), (0.66, 0.11, 0.13), RUST, -0.35)
export("scrap_ruin", resource=True)

# The retired ruin props (collapsed building and frozen debris) consumed 11
# rock() rotations from this shared sequence before coal was authored. Keep
# those discarded draws so the remaining resource models keep their original
# orientations when the generator is rerun.
for _ in range(11):
    RNG.uniform(-math.pi, math.pi)

box("Icy seam", (0, 0, 0.06), (0.94, 0.88, 0.12), ICE)
for x, y, z, size in [(-0.22, 0.04, 0.32, 0.23), (0.08, 0.12, 0.43, 0.25),
                       (0.25, -0.18, 0.27, 0.19), (-0.12, -0.24, 0.22, 0.16)]:
    rock("Exposed coal", (x, y, z), (size, size * 0.8, size), COAL if x < 0.2 else COAL_EDGE)
rock("Frozen snow crest", (0.1, 0.16, 0.68), (0.22, 0.16, 0.07), SNOW)
export("coal_seam", resource=True)
