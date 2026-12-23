extends Control

## The one rich hover card: a kind's name, picture and numbers, and what it is
## strong against.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")

const ART := Rect2(-10, -14, 146, 166)
const COUNTER := Rect2(302, 52, 88, 96)
const STAT_AT := Vector2(142, 52)
const STAT_CELL := Vector2(74, 34)

var title := Label.new()
## The kind shown, "" while hidden.
var kind := ""
## The numbers shown: {"health": "350", ...} in drawing order.
var stats := {}
var counter := ""

var _units: Dictionary = {}
var _buildings: Dictionary = {}
var _box := HudStyle.hover_box()
var _counter_box := HudStyle.counter_box()
var _art: Texture2D
var _counter_art: Texture2D
var _icons := {}

func _init() -> void:
	texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	title.name = "Title"
	title.position = Vector2(142, 10)
	title.size = Vector2(250, 36)
	title.add_theme_font_override("font", HudStyle.FONT)
	title.add_theme_font_size_override("font_size", 27)
	title.add_theme_color_override("font_color", HudStyle.TEXT)
	title.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(title)
	visible = false

func setup(catalogue: Dictionary) -> void:
	_units = catalogue.get("units", {})
	_buildings = catalogue.get("buildings", {})
	for stat in [["health", "status", "Health"], ["time", "status", "Time"],
			["damage", "actions", "AttackMove"], ["heat", "resources", "Heat"],
			["population", "status", "Population"]]:
		_icons[stat[0]] = HudStyle.icon(stat[1], stat[2])

func show_kind(shown: String) -> void:
	visible = shown != ""
	if shown == kind:
		return
	kind = shown
	if shown == "":
		return
	var entry: Dictionary = _units[shown] if _units.has(shown) else _buildings.get(shown, {})
	stats = {"health": str(int(entry.get("max_health", 0))),
		"time": str(int(entry.get("seconds", 0)))}
	if entry.has("damage"):
		stats["damage"] = str(int(entry["damage"]))
		stats["range"] = String.num(float(entry.get("range", 0.0)), 1).trim_suffix(".0")
	if int(entry.get("heat_demand", 0)) > 0:
		stats["heat"] = "−%d" % int(entry["heat_demand"])
	elif int(entry.get("heat_supply", 0)) > 0:
		stats["heat"] = "+%d" % int(entry["heat_supply"])
	if int(entry.get("population", 0)) > 0:
		stats["population"] = "+%d" % int(entry["population"])
	counter = str(entry.get("counter_target", ""))
	_counter_art = HudStyle.kind_art(counter) if counter != "" else null
	_art = HudStyle.kind_art(shown)
	title.text = HudHelpers.local_name(shown)
	queue_redraw()

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and kind != "":
		title.text = HudHelpers.local_name(kind)

func _draw() -> void:
	var item := get_canvas_item()
	_box.draw(item, Rect2(Vector2.ZERO, size))
	var panel := Rect2(2, 2, 126, size.y - 4.0)
	HudStyle.fill_texture(item,
		HudStyle.rounded_corners(panel, Vector4(10, 0, 0, 10)),
		HudStyle.circle_area(panel, Vector2(0.5, 0.45)),
		HudStyle.gradient(PackedColorArray([Color("1f7285"), Color("0b2029")]),
			PackedFloat32Array(), true))
	HudStyle.draw_art(item, _art, ART, true, 0.8, 5.0)
	var index := 0
	for stat: String in stats:
		var at := STAT_AT + Vector2(index % 2, index / 2) * STAT_CELL
		if stat == "range":
			_draw_range_icon(at)
		else:
			HudStyle.draw_art(item, _icons[stat], Rect2(at + Vector2(0, 1), Vector2(30, 32)), false,
				0.0)
		var value: String = stats[stat]
		HudStyle.draw_text(item,
			at + Vector2(37.0 + HudStyle.text_width(value, 22) * 0.5, 17), value, 22)
		index += 1
	if _counter_art == null:
		return
	_counter_box.draw(item, COUNTER)
	HudStyle.draw_art(item, _counter_art, Rect2(COUNTER.position + Vector2(6, 4), Vector2(76, 68)),
		false, 0.0)
	# The green "beats it" arrow.
	var tip := COUNTER.position + Vector2(42, 70)
	var arrow := PackedVector2Array([tip, tip + Vector2(12, 11), tip + Vector2(5, 11),
		tip + Vector2(5, 20), tip + Vector2(-5, 20), tip + Vector2(-5, 11), tip + Vector2(-12, 11)])
	draw_colored_polygon(arrow, HudStyle.GREEN)
	arrow.append(tip)
	draw_polyline(arrow, Color("06140b"), 1.5, true)

## Range has no icon file: a dashed ellipse round a gold dot.
func _draw_range_icon(at: Vector2) -> void:
	var center := at + Vector2(15, 17)
	var points := PackedVector2Array()
	for i in 25:
		var angle := TAU * i / 24.0
		points.append(center + Vector2(cos(angle) * 13.0, sin(angle) * 10.5))
	draw_colored_polygon(points.slice(0, 24), Color("0d3b47"))
	for i in range(0, 24, 3):
		draw_polyline(points.slice(i, i + 3), HudStyle.CYAN_BRIGHT, 2.5, true)
	draw_circle(center, 3.5, HudStyle.GOLD)
