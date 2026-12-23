extends Control

## An icon + text pill. The text is a child Label, so it follows the language
## and the smokes can read and measure it. It sizes itself to its content.

const HudStyle := preload("res://scripts/hud/hud_style.gd")

enum Tone {
	NORMAL,
	## Cyan border: the research percentage.
	ACCENT,
	## Red number on the normal plate: a price you cannot pay yet.
	SHORT,
	## The order was refused.
	REFUSED,
	## Live aliens.
	HOSTILE,
	COLD,
	## Boss wave.
	AMBER,
}

## Background, border, border width, text colour.
const TONES := {
	Tone.NORMAL: [Color("0c131bf2"), HudStyle.BORDER, 1, HudStyle.TEXT],
	Tone.ACCENT: [Color("0c131bf2"), HudStyle.CYAN, 1, HudStyle.TEXT],
	Tone.SHORT: [Color("0c131bf2"), Color("b04a3a"), 1, HudStyle.TEXT_REFUSED],
	Tone.REFUSED: [Color("190b0af2"), Color("ff6a50"), 2, HudStyle.TEXT_REFUSED],
	Tone.HOSTILE: [Color("0c131bf2"), Color("ff6a50"), 1, Color("ffb3a3")],
	Tone.COLD: [Color("0c131bf2"), Color("6ec6f0"), 1, Color("a8e6ff")],
	Tone.AMBER: [Color("0c131bf2"), HudStyle.AMBER, 1, Color("ffd08a")],
}

@export var text := "":
	set(value):
		if value != text:
			text = value
			_label.text = value
			_layout()
## Any texture; it is trimmed to its opaque pixels.
@export var icon: Texture2D:
	set(value):
		if value != icon:
			icon = value
			_icon_art = HudStyle.art(value)
			_layout()
@export var tone := Tone.NORMAL:
	set(value):
		if value != tone:
			tone = value
			_label.add_theme_color_override("font_color", TONES[tone][3])
			queue_redraw()
## 24 in the HUD; the mockups also use 28, 32, 34, 40, 48 and 58 (the toast).
@export var chip_height := 24.0:
	set(value):
		if value != chip_height:
			chip_height = value
			_layout()
## Fixes the width of chips whose number changes, content centred.
@export var min_width := 0.0:
	set(value):
		if value != min_width:
			min_width = value
			_layout()
## 0 follows `chip_height`.
@export var font_size := 0:
	set(value):
		if value != font_size:
			font_size = value
			_layout()
## 0 follows `chip_height`.
@export var icon_size := 0.0:
	set(value):
		if value != icon_size:
			icon_size = value
			_layout()
## The toast's red halo.
@export var glow := false:
	set(value):
		if value != glow:
			glow = value
			queue_redraw()

var _label := Label.new()
var _icon_art: Texture2D
var _icon_rect := Rect2()
var _width := 0.0

func _init() -> void:
	theme = HudStyle.tooltip_theme()
	texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
	mouse_filter = Control.MOUSE_FILTER_PASS
	_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_label.add_theme_font_override("font", HudStyle.FONT)
	_label.add_theme_color_override("font_color", HudStyle.TEXT)
	_label.add_theme_color_override("font_shadow_color", Color(0, 0, 0, 0.9))
	_label.add_theme_color_override("font_outline_color", Color(0, 0, 0, 0.3))
	_label.add_theme_constant_override("shadow_offset_x", 0)
	_label.add_theme_constant_override("shadow_offset_y", 1)
	_label.add_theme_constant_override("outline_size", 4)
	add_child(_label)
	_layout()

## A translated hover name, also read by screen readers.
func set_hover_name(hover_name: String) -> void:
	if tooltip_text != hover_name:
		tooltip_text = hover_name
		accessibility_name = hover_name

## Godot only refreshes a minimum size inside the tree, so a chip set up before
## being added fits itself here.
func _ready() -> void:
	_layout()

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED:
		_layout.call_deferred()

func _get_minimum_size() -> Vector2:
	return Vector2(_width, chip_height)

func _layout() -> void:
	var huge := chip_height >= 50.0
	var big := chip_height >= 32.0
	var mid := chip_height >= 28.0
	var font_px := font_size if font_size > 0 else (27 if huge else 23 if big else 20 if mid else 18)
	var icon_px := icon_size if icon_size > 0.0 \
		else (42.0 if huge else 30.0 if big else 24.0 if mid else 20.0)
	var has_icon := _icon_art != null
	var left := (12.0 if huge else 8.0 if big else 5.0) if has_icon else (16.0 if big else 10.0)
	var right := (16.0 if huge else 14.0 if big else 9.0) if has_icon else (16.0 if big else 10.0)
	var gap := 7.0 if big else 3.0
	var text_px := ceilf(HudStyle.text_width(_label.atr(text), font_px)) if text != "" else 0.0
	var icon_room := icon_px + (gap if text != "" else 0.0) if has_icon else 0.0
	var content := left + icon_room + text_px + right
	_width = maxf(min_width, content)
	var x := (_width - content) * 0.5 + left
	_icon_rect = Rect2(x, (chip_height - icon_px) * 0.5, icon_px, icon_px)
	_label.add_theme_font_size_override("font_size", font_px)
	_label.position = Vector2(x + icon_room, 0)
	_label.size = Vector2(text_px, chip_height)
	update_minimum_size()
	if is_inside_tree():
		reset_size()
	queue_redraw()

func _draw() -> void:
	var item := get_canvas_item()
	var rect := Rect2(Vector2.ZERO, size)
	var radius := size.y * 0.5
	var look: Array = TONES[tone]
	if glow:
		HudStyle.halo(item, rect, radius, 16.0, Color(look[1] as Color, 0.55))
	HudStyle.shadow(item, rect, radius, 2.0, 5.0, Color(0, 0, 0, 0.6))
	HudStyle.plate(item, rect, radius, look[0], look[1], look[2])
	HudStyle.draw_art(item, _icon_art, _icon_rect, false, 0.0)
