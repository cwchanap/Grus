extends Control

## A picture with the mockup's drop shadow and a hover name.

const HudStyle := preload("res://scripts/hud/hud_style.gd")

## Any texture; it is trimmed to its opaque pixels.
var art: Texture2D:
	set(value):
		if value != art:
			art = value
			_art = HudStyle.art(value)
			queue_redraw()

var _art: Texture2D

func _init(texture: Texture2D = null) -> void:
	theme = HudStyle.tooltip_theme()
	texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
	art = texture

## A translated hover name, also read by screen readers.
func set_hover_name(hover_name: String) -> void:
	if tooltip_text != hover_name:
		tooltip_text = hover_name
		accessibility_name = hover_name

func _draw() -> void:
	HudStyle.draw_art(get_canvas_item(), _art, Rect2(Vector2.ZERO, size), false, 0.73, 2.0)
