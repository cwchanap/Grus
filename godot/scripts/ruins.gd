extends Node3D

## The simulation owns the one `RUINS` table. Imported art has a unit-square
## base, scaled to each bridge-derived inclusive rectangle without overhang.
## Ruins are static terrain presentation only: no entities, no gameplay.

## Ruins in cells the player has never explored stay hidden: the fog overlay
## sits just above the ground, so a tall ruin would otherwise poke out of the
## dark and reveal terrain the player has not scouted.
var _ruin_rects: Array[Rect2i] = []
var _revision := -2
## Cached authored map shape from the static layout snapshot — snapshot
## payloads must match it before they are applied or acknowledged.
var _map_width := 0
var _map_height := 0

const MODELS := [
	preload("res://assets/winter/collapsed_building.glb"),
	preload("res://assets/winter/wrecked_vehicle.glb"),
	preload("res://assets/winter/frozen_debris.glb"),
]

func _ready() -> void:
	var layout: Dictionary = GrusBridge.map_layout_snapshot()
	_map_width = int(layout.get("width", 0))
	_map_height = int(layout.get("height", 0))
	assert(_map_width > 0 and _map_height > 0,
		"map_layout_snapshot must carry positive dimensions")
	var payload: PackedInt32Array = GrusBridge.obstacle_rects()
	assert(
		payload.size() % 4 == 0,
		"obstacle_rects must be flat inclusive min/max quads"
	)
	for index in range(0, payload.size(), 4):
		var min_cell := Vector2i(payload[index], payload[index + 1])
		var max_cell := Vector2i(payload[index + 2], payload[index + 3])
		var cells := max_cell - min_cell + Vector2i.ONE
		var ruin: Node3D = MODELS[(index / 4) % MODELS.size()].instantiate()
		ruin.name = "Ruin%d" % (index / 4)
		ruin.scale = Vector3(cells.x, 1.0, cells.y)
		ruin.position = Vector3(
			min_cell.x + cells.x * 0.5,
			0.0,
			min_cell.y + cells.y * 0.5
		)
		add_child(ruin)
		_ruin_rects.append(Rect2i(min_cell, cells))

func _process(_delta: float) -> void:
	var revision := int(GrusBridge.visibility_revision())
	if revision == _revision:
		return
	var states := PackedInt32Array()
	var width := 0
	if revision >= 0:
		var snap: Dictionary = GrusBridge.visibility_snapshot()
		width = int(snap.get("width", -1))
		var height := int(snap.get("height", -1))
		states = snap.get("states", PackedInt32Array())
		# Validate before applying or acknowledging: a stale or foreign
		# snapshot stays unconsumed so the next frame retries the live
		# revision instead of recording one whose payload never applied.
		if int(snap.get("revision", -1)) != revision \
				or width != _map_width or height != _map_height \
				or states.size() != _map_width * _map_height:
			push_error("ruins visibility payload mismatch: expected revision %d on a %dx%d map (%d states); got revision %d on %dx%d (%d states)" % [
				revision, _map_width, _map_height, _map_width * _map_height,
				int(snap.get("revision", -1)), width, height, states.size()])
			assert(false, "ruins visibility payload does not match the cached map layout")
			return
	for index in _ruin_rects.size():
		var ruin := get_child(index) as Node3D
		# No visibility state (visibility-free benchmark): everything shows.
		ruin.visible = revision < 0 or _any_explored(states, width, _ruin_rects[index])
	# Acknowledge only after every ruin visibility write landed: a failure
	# mid-loop must leave the revision unconsumed so the next frame retries
	# instead of marking stale visuals current.
	_revision = revision

func _any_explored(states: PackedInt32Array, width: int, rect: Rect2i) -> bool:
	for y in range(rect.position.y, rect.end.y):
		for x in range(rect.position.x, rect.end.x):
			var cell := y * width + x
			if cell >= 0 and cell < states.size() and states[cell] != 0:
				return true
	return false
