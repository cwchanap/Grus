extends Control

## A top bar number on its plate, the resource's picture over its left end.

const HudStyle := preload("res://scripts/hud/hud_style.gd")

var label := Label.new()

var _box := HudStyle.pill_box()
var _art: Texture2D
var _icon_size := 46.0
var _plate := 0.0

func _init() -> void:
	theme = HudStyle.tooltip_theme()
	texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
	label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	label.add_theme_font_override("font", HudStyle.FONT)
	label.add_theme_font_size_override("font_size", 23)
	label.add_theme_color_override("font_color", HudStyle.TEXT)
	label.add_theme_color_override("font_shadow_color", Color(0, 0, 0, 0.9))
	label.add_theme_constant_override("shadow_offset_x", 0)
	label.add_theme_constant_override("shadow_offset_y", 1)
	add_child(label)

## The control is 20 px wider than the plate, which starts under the picture.
func setup(texture: Texture2D, plate_width: float, icon_size := 46.0) -> void:
	_art = HudStyle.art(texture)
	_icon_size = icon_size
	_plate = plate_width
	custom_minimum_size = Vector2(20.0 + plate_width, icon_size)
	label.position = Vector2(20.0, 7.0)
	label.size = Vector2(plate_width - 13.0, 32.0)

## `fill` 0..1 paints that share of the plate (population); below 0 none.
func set_amount(text: String, fill := -1.0) -> void:
	if label.text != text:
		label.text = text
		_fit()
	if not is_equal_approx(_box.ratio, fill):
		_box.ratio = fill
		queue_redraw()

## A long number gets smaller type and a longer plate, so that the picture
## never covers its first digit.
func _fit() -> void:
	var font_size := 23
	var needed := _plate_for(font_size)
	if needed > _plate:
		font_size = 20
		needed = _plate_for(font_size)
	label.add_theme_font_size_override("font_size", font_size)
	var plate := maxf(_plate, needed)
	custom_minimum_size.x = 20.0 + plate
	label.size.x = plate - 13.0

func _plate_for(font_size: int) -> float:
	return ceilf(HudStyle.FONT.get_string_size(
		label.text, HORIZONTAL_ALIGNMENT_LEFT, -1, font_size).x) + 38.0

func set_hover_name(hover_name: String) -> void:
	if tooltip_text != hover_name:
		tooltip_text = hover_name
		accessibility_name = hover_name

func _draw() -> void:
	var item := get_canvas_item()
	_box.draw(item, Rect2(20.0, 7.0, size.x - 20.0, 32.0))
	HudStyle.draw_art(item, _art, Rect2(0, 0, _icon_size, _icon_size), false, 0.73, 2.0)
