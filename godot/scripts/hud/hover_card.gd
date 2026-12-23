extends Control

## The one rich hover card: a kind's name, picture and numbers, and what it is
## strong against. A room's numbers are its level, build time and output.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const Facts := preload("res://scripts/hud/underground_facts.gd")

const ART := Rect2(-10, -14, 146, 166)
## A room's picture is a square icon that stays inside its panel.
const ROOM_ART := Rect2(2, 16, 124, 140)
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
var _rooms: Dictionary = {}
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
	title.add_theme_font_override("font", HudStyle.FONT)
	title.add_theme_color_override("font_color", HudStyle.TEXT)
	title.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(title)
	visible = false

func setup(catalogue: Dictionary) -> void:
	_units = catalogue.get("units", {})
	_buildings = catalogue.get("buildings", {})
	_rooms = (catalogue.get("underground", {}) as Dictionary).get("rooms", {})
	for stat in [["health", "status", "Health"], ["time", "status", "Time"],
			["damage", "actions", "AttackMove"], ["range", "status", "Range"],
			["heat", "resources", "Heat"], ["population", "status", "Population"],
			["level", "underground", "Excavate"]]:
		_icons[stat[0]] = HudStyle.icon(stat[1], stat[2])

func show_kind(shown: String) -> void:
	visible = shown != ""
	if shown == kind:
		return
	kind = shown
	if shown != "":
		_fill()

func _fill() -> void:
	var room := _rooms.has(kind)
	var entry: Dictionary = _rooms[kind] if room else \
			_units[kind] if _units.has(kind) else _buildings.get(kind, {})
	if room:
		stats = {"level": str(int(entry.get("min_level", 1))),
			"time": str(int(entry.get("seconds", 0)))}
		var output: Dictionary = entry.get("output", {})
		if not output.is_empty():
			stats["output"] = Facts.rate_text(output)
			_icons["output"] = Facts.output_icon(str(output.kind))
	else:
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
	_art = HudStyle.icon("underground", kind) if room else HudStyle.kind_art(kind)
	title.text = HudHelpers.local_name(kind)
	# A long name shrinks to fit beside the picture.
	var font_px := 27
	while font_px > 18 and HudStyle.text_width(title.text, font_px) > 250.0:
		font_px -= 1
	title.add_theme_font_size_override("font_size", font_px)
	title.size = Vector2(250, 36)
	queue_redraw()

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and kind != "":
		_fill()

func _draw() -> void:
	var item := get_canvas_item()
	_box.draw(item, Rect2(Vector2.ZERO, size))
	var panel := Rect2(2, 2, 126, size.y - 4.0)
	HudStyle.fill_texture(item,
		HudStyle.rounded_corners(panel, Vector4(10, 0, 0, 10)),
		HudStyle.circle_area(panel, Vector2(0.5, 0.45)),
		HudStyle.gradient(PackedColorArray([Color("1f7285"), Color("0b2029")]),
			PackedFloat32Array(), true))
	var room := _rooms.has(kind)
	HudStyle.draw_art(item, _art, ROOM_ART if room else ART, true, 0.66 if room else 0.8, 5.0)
	var index := 0
	for stat: String in stats:
		var at := STAT_AT + Vector2(index % 2, index / 2) * STAT_CELL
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
