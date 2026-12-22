extends Node3D

## Destroyed completed Gates (HPA-1108): the sim owns the LostGates cell list
## and the bridge exposes it read-only. Each frame this node reconciles one
## painted gate_destroyed sprite per listed cell, so placement clearing a
## cell and any match reset need no Godot-side cleanup hook.
##
## Fog and occlusion stay normal during play: unexplored cells are hidden,
## explored/visible cells render depth-tested like the other world sprites.
## Only the Result phase lets a currently Visible destroyed Gate draw above
## world units (so the Defeat frame stays legible over the alien crowd);
## non-visible cells keep the fog gate even there.
const BuildingView := preload("res://scripts/building_view.gd")
const TEXTURE := preload("res://assets/structures/painted/gate_destroyed.png")

const MODE_HIDDEN := "hidden"
const MODE_NORMAL := "normal"
const MODE_OVERLAY := "overlay"
## Mild lift for the Result screen's dim wash; applied only to the visible
## overlay presentation so normal play keeps the authored colours.
const RESULT_LIFT := Color(1.45, 1.36, 1.22, 1.0)

var _holders: Dictionary = {}
var _visibility_revision := -2
var _states := PackedInt32Array()
var _width := 0
var _height := 0
var _map_width := 0
var _map_height := 0

func _ready() -> void:
	var layout: Dictionary = GrusBridge.map_layout_snapshot()
	_map_width = int(layout.get("width", 0))
	_map_height = int(layout.get("height", 0))
	assert(_map_width > 0 and _map_height > 0,
		"map_layout_snapshot must carry positive dimensions")

## Which presentation one lost-Gate cell gets from its fog state and the
## session phase: hidden under fog; depth-tested normal during play; the
## above-units overlay only in Result for a currently Visible cell.
static func presentation_for(state: int, result_phase: bool) -> String:
	if result_phase:
		return MODE_OVERLAY if state == 2 else MODE_HIDDEN
	return MODE_NORMAL if state > 0 else MODE_HIDDEN

static func apply_presentation(sprite: Sprite3D, mode: String) -> void:
	if sprite == null:
		return
	if mode == MODE_OVERLAY:
		sprite.alpha_cut = SpriteBase3D.ALPHA_CUT_DISABLED
		sprite.no_depth_test = true
		sprite.render_priority = 1
		sprite.modulate = RESULT_LIFT
	else:
		sprite.alpha_cut = SpriteBase3D.ALPHA_CUT_OPAQUE_PREPASS
		sprite.no_depth_test = false
		sprite.render_priority = 0
		sprite.modulate = Color.WHITE

static func apply_cell(holder: Node3D, sprite: Sprite3D, state: int, result_phase: bool) -> void:
	var mode := presentation_for(state, result_phase)
	holder.visible = mode != MODE_HIDDEN
	apply_presentation(sprite, mode)

func _process(_delta: float) -> void:
	var cells: PackedInt32Array = GrusBridge.lost_gate_cells()
	var wanted := {}
	for index in range(0, cells.size() - 1, 2):
		wanted[Vector2i(cells[index], cells[index + 1])] = true
	for cell in _holders.keys():
		if not wanted.has(cell):
			(_holders[cell] as Node).queue_free()
			_holders.erase(cell)
	if wanted.is_empty():
		return
	_refresh_visibility()
	var result_phase := str(GrusBridge.session_snapshot().get("phase", "")) == "Result"
	var pitch := BuildingView.sprite_pitch_degrees(get_viewport())
	for cell in wanted:
		var holder: Node3D
		var sprite: Sprite3D
		if _holders.has(cell):
			holder = _holders[cell] as Node3D
			sprite = holder.get_node("Sprite") as Sprite3D
		else:
			holder = Node3D.new()
			holder.name = "LostGate_%d_%d" % [cell.x, cell.y]
			holder.position = Vector3(float(cell.x) + 0.5, 0.0, float(cell.y) + 0.5)
			sprite = Sprite3D.new()
			sprite.name = "Sprite"
			sprite.texture = TEXTURE
			sprite.billboard = BaseMaterial3D.BILLBOARD_DISABLED
			sprite.shaded = false
			sprite.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			BuildingView.layout_painted_sprite(sprite, 1.0, 1.0, pitch)
			holder.add_child(sprite)
			add_child(holder)
			_holders[cell] = holder
		apply_cell(holder, sprite, _cell_state(cell), result_phase)

func _refresh_visibility() -> void:
	var revision := int(GrusBridge.visibility_revision())
	if revision == _visibility_revision:
		return
	if revision < 0:
		# Visibility-free world (e.g. benchmark): no fog to gate on.
		_visibility_revision = revision
		_states = PackedInt32Array()
		_width = 0
		_height = 0
		return
	var snap: Dictionary = GrusBridge.visibility_snapshot()
	var width := int(snap.get("width", -1))
	var height := int(snap.get("height", -1))
	var states: PackedInt32Array = snap.get("states", PackedInt32Array())
	if int(snap.get("revision", -1)) != revision \
			or width != _map_width or height != _map_height \
			or states.size() != _map_width * _map_height:
		push_error("lost gates visibility payload mismatch: expected revision %d on a %dx%d map (%d states); got revision %d on %dx%d (%d states)" % [
			revision, _map_width, _map_height, _map_width * _map_height,
			int(snap.get("revision", -1)), width, height, states.size()])
		return
	_visibility_revision = revision
	_states = states
	_width = width
	_height = height

func _cell_state(cell: Vector2i) -> int:
	if _visibility_revision == -1:
		return 2
	if _visibility_revision < 0 or _states.is_empty() \
			or cell.x < 0 or cell.y < 0 or cell.x >= _width or cell.y >= _height:
		return 0
	return _states[cell.y * _width + cell.x]
