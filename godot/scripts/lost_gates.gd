extends Node3D

## Destroyed completed Gates (HPA-1108): the sim owns the LostGates cell list
## and the bridge exposes it read-only. Each frame this node reconciles one
## painted gate_destroyed sprite per listed cell, so placement clearing a
## cell and any match reset need no Godot-side cleanup hook.
const BuildingView := preload("res://scripts/building_view.gd")
const TEXTURE := preload("res://assets/structures/painted/gate_destroyed.png")

var _holders: Dictionary = {}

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
	var pitch := BuildingView.sprite_pitch_degrees(get_viewport())
	for cell in wanted:
		if _holders.has(cell):
			continue
		var holder := Node3D.new()
		holder.name = "LostGate_%d_%d" % [cell.x, cell.y]
		holder.position = Vector3(float(cell.x) + 0.5, 0.0, float(cell.y) + 0.5)
		var sprite := Sprite3D.new()
		sprite.name = "Sprite"
		sprite.texture = TEXTURE
		sprite.billboard = BaseMaterial3D.BILLBOARD_DISABLED
		sprite.shaded = false
		# Drawn above world units so aliens on the fallen Gate cell cannot bury
		# it; transparent blending honours render_priority (alpha-cut ignores
		# it in Godot 4.7). The mild lift keeps the rubble legible through the
		# Result screen's dim wash.
		sprite.alpha_cut = SpriteBase3D.ALPHA_CUT_DISABLED
		sprite.no_depth_test = true
		sprite.render_priority = 1
		sprite.modulate = Color(1.45, 1.36, 1.22, 1.0)
		sprite.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		BuildingView.layout_painted_sprite(sprite, 1.0, 1.0, pitch)
		holder.add_child(sprite)
		add_child(holder)
		_holders[cell] = holder
