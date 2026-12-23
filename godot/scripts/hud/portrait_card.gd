extends Control

## The bottom bar's portrait: a lit frame, art that breaks out of its top, an
## HP bar and an optional count badge. `enemy` turns the frame and bar red.
## Size it 132x150 (a single selection) or 120x150 (a squad).

const HudStyle := preload("res://scripts/hud/hud_style.gd")

## Glow centre, glow rim, border.
const FRIENDLY := [Color("3c566b"), Color("101a23"), Color("7890a4")]
const ENEMY := [Color("5a1f16"), Color("1b0c0a"), HudStyle.RED]

## Any texture; it is trimmed to its opaque pixels.
@export var art: Texture2D:
	set(value):
		if value != art:
			art = value
			_art = HudStyle.art(value)
			queue_redraw()
## Share of full health; below 0 there is no bar.
@export var health := 1.0:
	set(value):
		value = -1.0 if value < 0.0 else snappedf(minf(value, 1.0), 0.005)
		if value != health:
			health = value
			queue_redraw()
@export var count_text := "":
	set(value):
		if value != count_text:
			count_text = value
			queue_redraw()
@export var enemy := false:
	set(value):
		if value != enemy:
			enemy = value
			queue_redraw()

var _art: Texture2D
var _trough := HudStyle.trough_box()
var _fill := HudStyle.fill_box(HudStyle.GREEN)

func _init() -> void:
	theme = HudStyle.tooltip_theme()
	texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
	custom_minimum_size = Vector2(120, 150)
	size = Vector2(132, 150)

## A translated hover name, also read by screen readers.
func set_hover_name(hover_name: String) -> void:
	if tooltip_text != hover_name:
		tooltip_text = hover_name
		accessibility_name = hover_name

func _draw() -> void:
	var item := get_canvas_item()
	var look: Array = ENEMY if enemy else FRIENDLY
	var frame := Rect2(0, 12, size.x, size.y - 14.0)
	HudStyle.shadow(item, frame, 10.0, 4.0, 12.0, Color(0, 0, 0, 0.72))
	HudStyle.fill_texture(item, HudStyle.rounded(frame, 10.0),
		HudStyle.circle_area(frame, Vector2(0.5, 0.3)),
		HudStyle.gradient(PackedColorArray([look[0], look[1]]), PackedFloat32Array(), true))
	HudStyle.inner_shade(item, frame, Vector4(10, 10, 10, 10), 22.0, Color(0, 0, 0, 0.55))
	HudStyle.plate(item, frame, 10.0, Color.TRANSPARENT, look[2], 3 if enemy else 2)
	HudStyle.draw_art(item, _art, Rect2(2, -20, size.x - 4.0, size.y + 2.0), true, 0.8, 4.0)
	if health >= 0.0:
		var bar := Rect2(8, size.y - 20.0, size.x - 16.0, 13.0)
		_trough.draw(item, bar)
		_fill.colors = PackedColorArray([HudStyle.RED if enemy else HudStyle.hp_color(health)])
		if health > 0.0:
			_fill.draw(item, Rect2(bar.position, Vector2(maxf(6.0, bar.size.x * health), bar.size.y)))
	if not count_text.is_empty():
		HudStyle.draw_badge(item, Vector2(size.x - 36.0, 0), count_text, HudStyle.CYAN, 30.0, 21,
			34.0)
