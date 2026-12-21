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
		sprite.alpha_cut = SpriteBase3D.ALPHA_CUT_OPAQUE_PREPASS
		sprite.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		BuildingView.layout_painted_sprite(sprite, 1.0, 1.0, pitch)
		holder.add_child(sprite)
		add_child(holder)
		_holders[cell] = holder
