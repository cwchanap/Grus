extends Control

## Beside the placement ghost: the mouse pill (left places, right cancels) and,
## over a spot that will not take it, a cross and why.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const Toast := preload("res://scripts/hud/refusal_toast.gd")

var pill := Control.new()
var cross := Control.new()
var reason := HBoxContainer.new()

var _box := HudStyle.dock_box()
var _parts: Array[Dictionary] = []

func _init() -> void:
	visible = false
	_box.radius = Vector4(27, 27, 27, 27)
	_box.inset_depth = 0.0
	var left := HudStyle.icon("status", "MouseLeft")
	var right := HudStyle.icon("status", "MouseRight")
	pill.name = "MousePill"
	pill.size = Vector2(104, 54)
	pill.mouse_filter = Control.MOUSE_FILTER_IGNORE
	pill.texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
	pill.draw.connect(func() -> void:
		var item := pill.get_canvas_item()
		_box.draw(item, Rect2(Vector2.ZERO, pill.size))
		HudStyle.draw_art(item, left, Rect2(14, 6, 40, 40))
		HudStyle.draw_art(item, right, Rect2(58, 6, 40, 40))
		pill.draw_polyline(PackedVector2Array(
			[Vector2(42, 37), Vector2(47, 43), Vector2(56, 32)]), HudStyle.GREEN, 4.0, true)
		pill.draw_line(Vector2(87, 34), Vector2(97, 44), Color("ff6a50"), 4.0, true)
		pill.draw_line(Vector2(97, 34), Vector2(87, 44), Color("ff6a50"), 4.0, true))
	add_child(pill)
	cross.name = "GhostCross"
	cross.size = Vector2(40, 40)
	cross.mouse_filter = Control.MOUSE_FILTER_IGNORE
	cross.draw.connect(func() -> void:
		for line in [[Vector2(5, 5), Vector2(35, 35)], [Vector2(35, 5), Vector2(5, 35)]]:
			cross.draw_line(line[0], line[1], Color("ff5a40"), 9.0, true))
	add_child(cross)
	reason.name = "GhostReason"
	reason.alignment = BoxContainer.ALIGNMENT_CENTER
	reason.mouse_filter = Control.MOUSE_FILTER_IGNORE
	reason.add_theme_constant_override("separation", 8)
	reason.size = Vector2(700, 34)
	add_child(reason)

## `footprint` is the ghost's ground rect on screen; `parts` is why it cannot
## go there (RefusalToast.describe), empty when it can.
func show_at(footprint: Rect2, parts: Array[Dictionary]) -> void:
	visible = true
	var center := footprint.get_center()
	pill.position = Vector2(footprint.end.x + 21.0, center.y).round()
	cross.visible = not parts.is_empty()
	cross.position = (center - cross.size * 0.5).round()
	if parts != _parts:
		_parts = parts.duplicate()
		Toast.fill(reason, parts, 34.0)
	reason.visible = not parts.is_empty()
	# Under the footprint, and clear of the mouse pill beside it.
	var top := maxf(footprint.end.y + 14.0, pill.position.y + pill.size.y + 6.0)
	reason.position = Vector2(center.x - reason.size.x * 0.5, top).round()

## Accessibility names for the two halves of the pill.
func name_pill(kind: String) -> void:
	pill.accessibility_name = tr("Build %s") % HudHelpers.local_name(kind)
	pill.accessibility_description = tr("Cancel")

func clear() -> void:
	visible = false

func _notification(what: int) -> void:
	# Rebuild the sentence in the new language on the next update.
	if what == NOTIFICATION_TRANSLATION_CHANGED:
		_parts = []
