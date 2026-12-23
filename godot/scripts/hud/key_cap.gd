extends Control

## A keyboard key. `cap_height` picks the mockup's two looks: the small one on
## buttons (21) and the large one on the controls screen (34 or 42).

const HudStyle := preload("res://scripts/hud/hud_style.gd")

const LIP := Color("5d7182")

## The key's name. Key names are not translated.
@export var text := "":
	set(value):
		if value != text:
			text = value
			_fit()
@export var cap_height := 21.0:
	set(value):
		if value != cap_height:
			cap_height = value
			_fit()
## 0 picks the mockup's: 21 for a small cap, 44 for a large one.
@export var min_width := 0.0:
	set(value):
		if value != min_width:
			min_width = value
			_fit()

func _init() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	_fit()

func _ready() -> void:
	_fit()

func _get_minimum_size() -> Vector2:
	var large := cap_height >= 30.0
	var least := min_width if min_width > 0.0 else (44.0 if large else cap_height)
	return Vector2(maxf(least, ceilf(HudStyle.text_width(text, _font_size())) + 10.0), cap_height)

func _draw() -> void:
	var item := get_canvas_item()
	var large := cap_height >= 30.0
	var radius := 8.0 if large else 5.0
	var lip := 4.0 if large else 2.0
	var face := Rect2(Vector2.ZERO, size)
	var under := Rect2(Vector2(0, lip), size)
	HudStyle.shadow(item, under, radius, 2.0 if large else 1.0, 8.0 if large else 5.0,
		Color(0, 0, 0, 0.66))
	HudStyle.plate(item, under, radius, LIP)
	var bottom := Color("b3c4d1") if large else Color("b9c9d5")
	HudStyle.plate(item, face, radius, bottom)
	HudStyle.fill_texture(item, HudStyle.rounded(face.grow(-0.5), radius), face,
		HudStyle.gradient(PackedColorArray([Color("f3f8fb"), bottom])))
	HudStyle.draw_text(item, face.get_center(), text, _font_size(), HudStyle.INK, false)

func _font_size() -> int:
	if cap_height < 30.0:
		return 14
	return 24 if text.length() < 4 else 19

func _fit() -> void:
	update_minimum_size()
	if is_inside_tree():
		reset_size()
	queue_redraw()
