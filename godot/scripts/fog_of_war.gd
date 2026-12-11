extends Node3D

## Fog-of-war presentation: two primitive MultiMesh overlays over the
## terrain — Unexplored (opaque dark) and Explored (translucent dark);
## Visible cells get no instance. Polls the bridge's cheap visibility
## revision every frame and rebuilds the instance buffers only when Team-1
## packed visibility changes. No custom shader, no image assets, no per-cell nodes.

const FOG_Y := 0.15

## One shared dark color for unexplored cells and the empty world behind the
## map edge. The default clear color is set from it to narrow the boundary to
## the unexplored fog and the Result dim; real-render gameplay captures still
## show a faint residual step, so this value alone does not prove a seamless
## edge.
const UNEXPLORED_COLOR := Color(0.02, 0.03, 0.05, 1.0)
const EXPLORED_ALPHA := 0.45

var _revision := -1
var _unexplored: MultiMeshInstance3D
var _explored: MultiMeshInstance3D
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
	_unexplored = _make_layer(UNEXPLORED_COLOR)
	_explored = _make_layer(Color(UNEXPLORED_COLOR, EXPLORED_ALPHA))

func _exit_tree() -> void:
	RenderingServer.set_default_clear_color(_previous_clear_color)

func _process(_delta: float) -> void:
	var revision := int(GrusBridge.visibility_revision())
	if revision == _revision:
		return
	if revision < 0:
		# No visibility state (visibility-free benchmark): clear the fog.
		_unexplored.multimesh.instance_count = 0
		_explored.multimesh.instance_count = 0
		_unexplored.visible = false
		_explored.visible = false
		_revision = revision
		return
	var snap: Dictionary = GrusBridge.visibility_snapshot()
	var snap_revision := int(snap.get("revision", -1))
	var width := int(snap.get("width", -1))
	var height := int(snap.get("height", -1))
	var states: PackedInt32Array = snap.get("states", PackedInt32Array())
	var unexplored_buffer: PackedFloat32Array = snap.get("unexplored_transforms", PackedFloat32Array())
	var explored_buffer: PackedFloat32Array = snap.get("explored_transforms", PackedFloat32Array())
	# Validate before rebuilding or acknowledging: a stale or foreign
	# snapshot stays unconsumed so the next frame retries the live revision
	# instead of recording a revision whose payload never applied.
	if snap_revision != revision or width != _map_width or height != _map_height \
			or states.size() != _map_width * _map_height \
			or unexplored_buffer.size() % 12 != 0 or explored_buffer.size() % 12 != 0:
		push_error("fog visibility payload mismatch: expected revision %d on a %dx%d map (%d states); got revision %d on %dx%d (%d states)" % [
			revision, _map_width, _map_height, _map_width * _map_height,
			snap_revision, width, height, states.size()])
		assert(false, "fog visibility payload does not match the cached map layout")
		return
	_rebuild(snap)
	_revision = revision

func _make_layer(color: Color) -> MultiMeshInstance3D:
	var instance := MultiMeshInstance3D.new()
	# Discrete overlay, not moving objects: the rebuild compacts instance indices
	# as cells change state, so a slot is reassigned to an unrelated cell
	# rather than a mesh translating. The project enables physics
	# interpolation globally; opt each layer out per-node or every _process
	# rebuild reads as an outside-physics transform write (engine warning)
	# and lerps tiles between unrelated cells.
	instance.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	var quad := QuadMesh.new()
	quad.size = Vector2(1.0, 1.0)
	quad.orientation = PlaneMesh.FACE_Y
	var material := StandardMaterial3D.new()
	material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.albedo_color = color
	quad.material = material
	var multimesh := MultiMesh.new()
	multimesh.transform_format = MultiMesh.TRANSFORM_3D
	multimesh.mesh = quad
	multimesh.instance_count = 0
	instance.multimesh = multimesh
	instance.visible = false
	add_child(instance)
	return instance

func _rebuild(snap: Dictionary) -> void:
	_apply_buffer(_unexplored, snap.get("unexplored_transforms", PackedFloat32Array()))
	_apply_buffer(_explored, snap.get("explored_transforms", PackedFloat32Array()))

func _apply_buffer(layer: MultiMeshInstance3D, buffer: PackedFloat32Array) -> void:
	var count := buffer.size() / 12
	var multimesh := layer.multimesh
	# Resizing (re)allocates the instance buffer; the Rust payload already
	# carries the exact 12-float TRANSFORM_3D rows this one packed write installs.
	multimesh.instance_count = count
	multimesh.set_buffer(buffer)
	layer.visible = count > 0
