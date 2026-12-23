extends Control

## A gauge whose hover popup shows its exact numbers.

const HudStyle := preload("res://scripts/hud/hud_style.gd")

## Returns the popup's content each time the popup opens.
var make_tip := Callable()

func _init() -> void:
	theme = HudStyle.tooltip_theme()

## A translated hover name, also read by screen readers.
func set_hover_name(hover_name: String) -> void:
	if tooltip_text != hover_name:
		tooltip_text = hover_name
		accessibility_name = hover_name

func _make_custom_tooltip(_for_text: String) -> Object:
	return make_tip.call() if make_tip.is_valid() else null

## One line of popup text.
static func line(size: int, color := HudStyle.TEXT) -> Label:
	var label := Label.new()
	label.add_theme_font_override("font", HudStyle.FONT)
	label.add_theme_font_size_override("font_size", size)
	label.add_theme_color_override("font_color", color)
	return label
