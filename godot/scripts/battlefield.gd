extends Node3D

## Battlefield terrain: the ground box is built from the static map layout
## snapshot at ready so the Phase B dimension flip needs no scene edit. The
## snow material is duplicated instance-locally before its UV repeats are
## retuned — the shared scene material is never mutated, and the 48/24
## denominators are reference texture tuning, not runtime dimensions.

func _ready() -> void:
	var layout: Dictionary = GrusBridge.map_layout_snapshot()
	var width := float(layout.get("width", 0))
	var height := float(layout.get("height", 0))
	assert(width > 0.0 and height > 0.0,
		"map_layout_snapshot must carry positive dimensions")
	var ground := get_node_or_null("Ground") as MeshInstance3D
	assert(ground != null, "Battlefield has no Ground child")
	var mesh := BoxMesh.new()
	mesh.size = Vector3(width, 0.2, height)
	ground.mesh = mesh
	ground.position = Vector3(width * 0.5, -0.1, height * 0.5)
	var material := ground.material_override as StandardMaterial3D
	assert(material != null, "Ground has no StandardMaterial3D override")
	var local := material.duplicate() as StandardMaterial3D
	local.uv1_scale = Vector3(48.0 * width / 128.0, 24.0 * height / 96.0, 1.0)
	ground.material_override = local
