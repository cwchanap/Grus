extends Control

## Beside the placement ghost: the mouse pill (left places, right cancels) and,
## over a spot that will not take it, a cross and why. Both stay inside the
## window and off the ghost's centre.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const Toast := preload("res://scripts/hud/refusal_toast.gd")

## The pill's room from the ghost, and everything's from the window's edge.
const GAP := 21.0
const MARGIN := 8.0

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
	var confirm := HudStyle.icon("actions", "Confirm")
	var cancel := HudStyle.icon("actions", "Cancel")
	pill.name = "MousePill"
	pill.size = Vector2(104, 54)
	pill.mouse_filter = Control.MOUSE_FILTER_IGNORE
	pill.texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
	pill.draw.connect(func() -> void:
		var item := pill.get_canvas_item()
		_box.draw(item, Rect2(Vector2.ZERO, pill.size))
		HudStyle.draw_art(item, left, Rect2(14, 6, 40, 40))
		HudStyle.draw_art(item, right, Rect2(58, 6, 40, 40))
		HudStyle.draw_art(item, confirm, Rect2(36, 28, 24, 22))
		HudStyle.draw_art(item, cancel, Rect2(81, 29, 20, 20)))
	add_child(pill)
	cross.name = "GhostCross"
	cross.size = Vector2(40, 40)
	cross.mouse_filter = Control.MOUSE_FILTER_IGNORE
	cross.texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
	cross.draw.connect(func() -> void:
		HudStyle.draw_art(cross.get_canvas_item(), cancel, Rect2(Vector2.ZERO, cross.size)))
	add_child(cross)
	reason.name = "GhostReason"
	reason.alignment = BoxContainer.ALIGNMENT_CENTER
	reason.mouse_filter = Control.MOUSE_FILTER_IGNORE
	reason.add_theme_constant_override("separation", 8)
	add_child(reason)

## `footprint` is the ghost's ground rect on screen; `parts` is why it cannot
## go there (RefusalToast.describe), empty when it can. `avoid` is HUD space
## the hint's pieces must not cover; a piece that still overlaps is hidden.
func show_at(footprint: Rect2, parts: Array[Dictionary], avoid: Array[Rect2]) -> void:
	visible = true
	var center := footprint.get_center()
	var room := get_viewport_rect().size - Vector2(MARGIN, MARGIN)
	var pill_y := clampf(center.y, MARGIN, room.y - pill.size.y)
	# Right of the ghost, or left of it against the window's right edge. Try
	# the same left side first when the right side would cover the HUD.
	var x := footprint.end.x + GAP
	if x + pill.size.x > room.x or _hits_avoid(Rect2(Vector2(x, pill_y), pill.size), avoid):
		x = footprint.position.x - GAP - pill.size.x
	pill.position = Vector2(clampf(x, MARGIN, room.x - pill.size.x), pill_y).round()
	pill.visible = not _hits_avoid(Rect2(pill.position, pill.size), avoid)
	cross.position = (center - cross.size * 0.5).round()
	cross.visible = not parts.is_empty() and not _hits_avoid(Rect2(cross.position, cross.size), avoid)
	if parts != _parts:
		_parts = parts.duplicate()
		Toast.fill(reason, parts, 34.0)
	reason.reset_size()
	# Under the footprint and clear of the pill, above both at the bottom edge
	# or when the lower spot would cover the HUD.
	var reason_x := clampf(center.x - reason.size.x * 0.5, MARGIN,
		room.x - reason.size.x)
	var top := maxf(footprint.end.y + 14.0, pill.position.y + pill.size.y + 6.0)
	if top + reason.size.y > room.y \
		or _hits_avoid(Rect2(Vector2(reason_x, top), reason.size), avoid):
		top = minf(footprint.position.y, pill.position.y) - 6.0 - reason.size.y
	reason.position = Vector2(reason_x, top).round()
	reason.visible = not parts.is_empty() and not _hits_avoid(Rect2(reason.position, reason.size), avoid)

func _hits_avoid(rect: Rect2, avoid: Array[Rect2]) -> bool:
	return avoid.any(func(blocked: Rect2) -> bool: return blocked.intersects(rect))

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
