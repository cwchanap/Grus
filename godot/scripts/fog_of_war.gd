extends Node3D

## Fog-of-war presentation: one map-sized plane whose small shader samples a
## corner-darkness texture. Polls the bridge's cheap visibility revision every
## frame and updates one kept Image/ImageTexture only when Team-1 packed
## visibility changes. No MultiMesh, no per-cell nodes.

const FOG_SHADER := preload("res://scripts/fog_of_war.gdshader")
const FOG_Y := 0.15

## One shared dark color for unexplored cells and the empty world behind the
## map edge. The default clear color is set from it to narrow the boundary to
## the unexplored fog and the Result dim; real-render gameplay captures still
## show a faint residual step, so this value alone does not prove a seamless
## edge.
const UNEXPLORED_COLOR := Color(0.02, 0.03, 0.05, 1.0)
## Explored darkness (45%): the Rust payload mirrors round(0.45 * 255) = 115
## so the smoke can recompute the expected corner bytes from this constant.
const EXPLORED_ALPHA := 0.45

var _revision := -1
var _plane: MeshInstance3D
var _image: Image
var _texture: ImageTexture
## Cached authored map shape from the static layout snapshot — snapshot
## payloads must match it before they are applied or acknowledged.
var _map_width := 0
var _map_height := 0
## The process-wide clear color is ours only while this node is in the tree;
## whatever was set before _enter_tree is restored on the way out so a later
## scene never inherits the fog dark, and re-entering re-applies the override.
var _previous_clear_color := Color.BLACK

func unexplored_color() -> Color:
	return UNEXPLORED_COLOR

func _enter_tree() -> void:
	_previous_clear_color = RenderingServer.get_default_clear_color()
	RenderingServer.set_default_clear_color(UNEXPLORED_COLOR)

func _ready() -> void:
	var layout: Dictionary = GrusBridge.map_layout_snapshot()
	_map_width = int(layout.get("width", 0))
	_map_height = int(layout.get("height", 0))
	assert(_map_width > 0 and _map_height > 0,
		"map_layout_snapshot must carry positive dimensions")
	_image = Image.create(_map_width + 1, _map_height + 1, false, Image.FORMAT_R8)
	_texture = ImageTexture.create_from_image(_image)
	var material := ShaderMaterial.new()
	material.shader = FOG_SHADER
	material.render_priority = 0
	material.set_shader_parameter("fog_color", UNEXPLORED_COLOR)
	material.set_shader_parameter("darkness", _texture)
	var plane_mesh := PlaneMesh.new()
	plane_mesh.size = Vector2(float(_map_width), float(_map_height))
	plane_mesh.orientation = PlaneMesh.FACE_Y
	_plane = MeshInstance3D.new()
	_plane.mesh = plane_mesh
	_plane.material_override = material
	_plane.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_plane.position = Vector3(float(_map_width) * 0.5, FOG_Y, float(_map_height) * 0.5)
	_plane.visible = false
	add_child(_plane)

func _exit_tree() -> void:
	RenderingServer.set_default_clear_color(_previous_clear_color)

func _process(_delta: float) -> void:
	var revision := int(GrusBridge.visibility_revision())
	if revision == _revision:
		return
	if revision < 0:
		# No visibility state (visibility-free benchmark): hide the fog.
		_plane.visible = false
		_revision = revision
		return
	var snap: Dictionary = GrusBridge.visibility_snapshot()
	var snap_revision := int(snap.get("revision", -1))
	var width := int(snap.get("width", -1))
	var height := int(snap.get("height", -1))
	var states: PackedInt32Array = snap.get("states", PackedInt32Array())
	var darkness: PackedByteArray = snap.get("fog_darkness", PackedByteArray())
	# Validate before updating or acknowledging: a stale or foreign snapshot
	# stays unconsumed so the next frame retries the live revision instead of
	# recording a revision whose payload never applied.
	if snap_revision != revision or width != _map_width or height != _map_height \
			or states.size() != _map_width * _map_height \
			or darkness.size() != (_map_width + 1) * (_map_height + 1):
		push_error("fog visibility payload mismatch: expected revision %d on a %dx%d map (%d states, %d darkness bytes); got revision %d on %dx%d (%d states, %d darkness bytes)" % [
			revision, _map_width, _map_height,
			_map_width * _map_height, (_map_width + 1) * (_map_height + 1),
			snap_revision, width, height, states.size(), darkness.size()])
		assert(false, "fog visibility payload does not match the cached map layout")
		return
	_paint_darkness(darkness)
	_revision = revision

func _paint_darkness(darkness: PackedByteArray) -> void:
	_image.set_data(_map_width + 1, _map_height + 1, false, Image.FORMAT_R8, darkness)
	_texture.update(_image)
	_plane.visible = true
