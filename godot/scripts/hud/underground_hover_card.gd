extends Control

## A room card's hover card: name, picture, the level it needs, its build time
## and what it gives.

const HudStyle := preload("res://scripts/hud/hud_style.gd")

const SIZE := Vector2(404, 166)
const ART_PANEL := Rect2(2, 2, 126, 162)
const FACTS_AT := Vector2(142, 52)

var title := ""
## [icon, text] pairs, two to a row.
var facts: Array = []
var _art: Texture2D

func _init() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
	size = SIZE
	visible = false

## Pass already translated strings.
func show_room(room_title: String, art: Texture2D, room_facts: Array) -> void:
	title = room_title
	_art = art
	facts = room_facts
	visible = true
	queue_redraw()

func _draw() -> void:
	var item := get_canvas_item()
	HudStyle.hover_box().draw(item, Rect2(Vector2.ZERO, SIZE))
	HudStyle.fill_texture(item, HudStyle.rounded_corners(ART_PANEL, Vector4(10, 0, 0, 10)),
		HudStyle.circle_area(ART_PANEL, Vector2(0.5, 0.45)),
		HudStyle.gradient(PackedColorArray([Color("1f7285"), Color("0b2029")]),
			PackedFloat32Array(), true))
	HudStyle.draw_art(item, _art, Rect2(2, 16, 124, 140), true, 0.66, 5.0)
	var font_px := 27
	while font_px > 18 and HudStyle.text_width(title, font_px) > SIZE.x - FACTS_AT.x - 12.0:
		font_px -= 1
	HudStyle.draw_text(item, Vector2(FACTS_AT.x + HudStyle.text_width(title, font_px) * 0.5, 27),
		title, font_px)
	for index in facts.size():
		@warning_ignore("integer_division")
		var at := FACTS_AT + Vector2((index % 2) * 74.0, (index / 2) * 34.0)
		HudStyle.draw_art(item, facts[index][0], Rect2(at + Vector2(0, 1), Vector2(30, 32)),
			false, 0.0)
		var text: String = facts[index][1]
		HudStyle.draw_text(item,
			at + Vector2(37.0 + HudStyle.text_width(text, 22) * 0.5, 17), text, 22)
