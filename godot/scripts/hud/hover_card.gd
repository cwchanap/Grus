extends Control

## The one rich hover card: a kind's name, picture and numbers, and what it is
## strong against. A room's numbers are its level, build time and output.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const Facts := preload("res://scripts/hud/underground_facts.gd")
const I18n := preload("res://scripts/i18n.gd")

const ART := Rect2(-10, -14, 146, 166)
## A room's picture is a square icon that stays inside its panel.
const ROOM_ART := Rect2(2, 16, 124, 140)
const COUNTER := Rect2(302, 52, 88, 96)
const STAT_AT := Vector2(142, 52)
const STAT_CELL := Vector2(74, 34)
## The drawn stat rows' font size and the icon-to-text gap: one source for
## `_draw` and the smokes' fit checks of custom-drawn text.
const STAT_FONT_SIZE := 22
const STAT_ROW_TEXT_INSET := 37.0
const DROPOFF_STAT_AT := Vector2(142, 54)
const DROPOFF_STAT_STEP := 82.0
## A reinforcement row, 48 px apart: the kind icon, a smaller health icon,
## then now — arrow — next (now alone after the last step). Their layout is
## calculated once in `row_layout`, used by `_draw` and the smokes' composed-
## row fit check alike.
const STAT_ROW_STEP := 48.0
const STAT_KIND_SIZE := 40.0
const STAT_HEALTH_SIZE := 22.0
const STAT_ARROW_SIZE := 16.0
const STAT_TEXT_GAP := 6.0

var title := Label.new()
## The kind shown, "" while hidden.
var kind := ""
## The numbers shown: {"health": "350", ...} in drawing order. A
## reinforcement page's rows are {"now": n, "next": n}, without "next" after
## the last step.
var stats := {}
## Accepted drop-off resource names for Depot/ResearchCenter cards.
var dropoff_resources: Array[String] = []
var counter := ""

## The controller's per-tick reinforcement read; it keeps the open page and
## the Wall/Gate cards honest, because the catalogue's health is step 0.
var _reinforcement := {}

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
			["heat", "resources", "Heat"], ["coal_burn", "resources", "Coal"],
			["gather", "actions", "Gather"], ["population", "status", "Population"],
			["level", "underground", "Excavate"]]:
		_icons[stat[0]] = HudStyle.icon(stat[1], stat[2])

func show_kind(shown: String) -> void:
	visible = shown != ""
	if shown == kind:
		return
	kind = shown
	if shown != "":
		_fill()

## The reinforcement read arrived: re-fill the page the pointer is resting on
## (it stays open through the purchase click) and any open Wall/Gate card.
## The controller sends the same dictionary every tick, so an unchanged read
## skips the refill; a language change (`NOTIFICATION_TRANSLATION_CHANGED`)
## and `show_kind` re-fill independently of it.
func refresh_reinforcement(reinforcement: Dictionary) -> void:
	if reinforcement == _reinforcement:
		return
	_reinforcement = reinforcement
	if kind == HudHelpers.REINFORCE_KIND or kind == "Wall" or kind == "Gate":
		_fill()

## A row's health span: {"now": n, "next": n} while a step remains, else
## {"now": n}.
func _health_row(entry: Dictionary) -> Dictionary:
	var row := {"now": int(entry.get("now", 0))}
	if entry.has("next"):
		row["next"] = int(entry["next"])
	return row

## One layout for a composed reinforcement row, shared by `_draw` and the
## smokes' fit check: every piece's rect from the row's left edge — the kind
## icon, the health icon, `now`, the arrow and `next` (arrow and next only
## while a step remains) — plus the rightmost edge as `extent`. The text
## starts where the icons and gaps end, so an icon-size regression moves the
## whole row and shows up in the fit check. The only copy of this arithmetic
## — anything drawn past the extent shows up in the fit check.
static func row_layout(now: String, next := "") -> Dictionary:
	var x := STAT_KIND_SIZE + STAT_TEXT_GAP
	var place := {
		"kind_icon": Rect2(Vector2(0.0, 4.0), Vector2(STAT_KIND_SIZE, STAT_KIND_SIZE)),
		"health_icon": Rect2(Vector2(x, 24.0 - STAT_HEALTH_SIZE * 0.5),
			Vector2(STAT_HEALTH_SIZE, STAT_HEALTH_SIZE)),
	}
	x += STAT_HEALTH_SIZE + STAT_TEXT_GAP
	var now_width := HudStyle.text_width(now, STAT_FONT_SIZE)
	place["now"] = Rect2(Vector2(x, 24.0 - STAT_FONT_SIZE * 0.5),
		Vector2(now_width, STAT_FONT_SIZE))
	var right := x + now_width
	if not next.is_empty():
		x += now_width + STAT_TEXT_GAP
		place["arrow"] = Rect2(Vector2(x, 24.0 - STAT_ARROW_SIZE * 0.5),
			Vector2(STAT_ARROW_SIZE, STAT_ARROW_SIZE))
		x += STAT_ARROW_SIZE + STAT_TEXT_GAP
		var next_width := HudStyle.text_width(next, STAT_FONT_SIZE)
		place["next"] = Rect2(Vector2(x, 24.0 - STAT_FONT_SIZE * 0.5),
			Vector2(next_width, STAT_FONT_SIZE))
		right = x + next_width
	place["extent"] = right
	return place

## A composed reinforcement row's full width from its left edge — the fit
## check's measure, taken from the same layout `_draw` uses.
static func row_extent(now: String, next := "") -> float:
	return row_layout(now, next)["extent"]

## A long name shrinks to fit beside the picture.
func _set_title(text: String) -> void:
	title.text = text
	var font_px := 27
	while font_px > 18 and HudStyle.text_width(title.text, font_px) > 250.0:
		font_px -= 1
	title.add_theme_font_size_override("font_size", font_px)
	title.size = Vector2(250, 36)

func _fill() -> void:
	dropoff_resources = []
	if kind == HudHelpers.REINFORCE_KIND:
		var health: Dictionary = _reinforcement.get("health", {})
		stats = {"Wall": _health_row(health.get("Wall", {})),
			"Gate": _health_row(health.get("Gate", {}))}
		_icons["Wall"] = HudStyle.kind_art("Wall")
		_icons["Gate"] = HudStyle.kind_art("Gate")
		_art = HudStyle.kind_art("Wall")
		_counter_art = null
		_set_title(tr("Reinforce Walls and Gates"))
		queue_redraw()
		return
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
		# The catalogue's health is step 0: a bought step has raised it.
		if kind == "Wall" or kind == "Gate":
			var live: Dictionary = (_reinforcement.get("health", {}) as Dictionary) \
					.get(kind, {})
			if live.has("now"):
				stats["health"] = str(int(live["now"]))
		if entry.has("damage"):
			stats["damage"] = str(int(entry["damage"]))
			stats["range"] = String.num(float(entry.get("range", 0.0)), 1).trim_suffix(".0")
		if int(entry.get("heat_demand", 0)) > 0:
			stats["heat"] = "−%d" % int(entry["heat_demand"])
		elif int(entry.get("heat_supply", 0)) > 0:
			stats["heat"] = "+%d" % int(entry["heat_supply"])
		if float(entry.get("coal_per_second", 0.0)) > 0.0:
			var burn := str(snappedf(float(entry["coal_per_second"]), 0.001)).trim_suffix(".0")
			stats["coal_burn"] = I18n.t("−%s/s") % burn
		if entry.has("dropoff_resources"):
			for resource in entry["dropoff_resources"]:
				dropoff_resources.append(str(resource))
		if int(entry.get("population", 0)) > 0:
			stats["population"] = "+%d" % int(entry["population"])
	counter = str(entry.get("counter_target", ""))
	_counter_art = HudStyle.kind_art(counter) if counter != "" else null
	_art = HudStyle.icon("underground", kind) if room else HudStyle.kind_art(kind)
	_set_title(HudHelpers.local_name(kind))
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
	if kind == HudHelpers.REINFORCE_KIND:
		# One stacked row per kind: the "now → next" span never fits the
		# two-column stat cells. Composed as the mockup's: kind icon, health
		# icon, now, a drawn green arrow, next in green; the arrow is a vector
		# shape because U+279C is missing from the HUD font and its fallbacks.
		var row := 0
		for stat: String in stats:
			var span: Dictionary = stats[stat]
			var at := STAT_AT + Vector2(0.0, row * STAT_ROW_STEP)
			var now := str(int(span["now"]))
			var place := row_layout(now,
				str(int(span["next"])) if span.has("next") else "")
			var kind_icon: Rect2 = place["kind_icon"]
			HudStyle.draw_art(item, _icons[stat],
				Rect2(at + kind_icon.position, kind_icon.size), false, 0.0)
			var health_icon: Rect2 = place["health_icon"]
			HudStyle.draw_art(item, _icons["health"],
				Rect2(at + health_icon.position, health_icon.size), false, 0.0)
			var now_rect: Rect2 = place["now"]
			HudStyle.draw_text(item, at + now_rect.get_center(), now, STAT_FONT_SIZE)
			if span.has("next"):
				var arrow: Rect2 = place["arrow"]
				_draw_row_arrow(at + arrow.get_center())
				var next_rect: Rect2 = place["next"]
				HudStyle.draw_text(item, at + next_rect.get_center(),
					str(int(span["next"])), STAT_FONT_SIZE, HudStyle.GREEN_NEXT)
			row += 1
		if (stats["Wall"] as Dictionary).has("next"):
			_draw_upgrade_arrow()
		return
	if not dropoff_resources.is_empty():
		var col := 0
		for stat: String in stats:
			var at := DROPOFF_STAT_AT + Vector2(col * DROPOFF_STAT_STEP, 0.0)
			HudStyle.draw_art(item, _icons[stat], Rect2(at + Vector2(0, 1), Vector2(30, 32)),
				false, 0.0)
			var value: String = stats[stat]
			HudStyle.draw_text(item,
				at + Vector2(34.0 + HudStyle.text_width(value, STAT_FONT_SIZE) * 0.5, 17), value,
				STAT_FONT_SIZE)
			col += 1
		HudStyle.draw_art(item, _icons["gather"], Rect2(142, 102, 34, 34), false, 0.0)
		var shift := Vector2(182, 109)
		var shape := PackedVector2Array([
			Vector2(2, 6) + shift, Vector2(11, 6) + shift, Vector2(11, 1) + shift,
			Vector2(20, 10) + shift, Vector2(11, 19) + shift, Vector2(11, 14) + shift,
			Vector2(2, 14) + shift,
		])
		draw_colored_polygon(shape, HudStyle.TEXT)
		shape.append(shape[0])
		draw_polyline(shape, Color("0a1016"), 1.5, true)
		for i in dropoff_resources.size():
			HudStyle.draw_art(item, Facts.output_icon(dropoff_resources[i]),
				Rect2(210 + i * 40, 102, 34, 34), false, 0.0)
	else:
		var index := 0
		for stat: String in stats:
			var at := STAT_AT + Vector2(index % 2, index / 2) * STAT_CELL
			if stat == "coal_burn" and index % 2 == 1:
				at.x += 8.0
			HudStyle.draw_art(item, _icons[stat], Rect2(at + Vector2(0, 1), Vector2(30, 32)), false,
				0.0)
			var value: String = stats[stat]
			HudStyle.draw_text(item,
				at + Vector2(STAT_ROW_TEXT_INSET + HudStyle.text_width(value, STAT_FONT_SIZE) * 0.5, 17),
				value, STAT_FONT_SIZE)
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

## A reinforcement row's small green arrow, drawn as a vector shape: the
## mockup's ➜ glyph (U+279C) is missing from the HUD font and its fallbacks.
func _draw_row_arrow(center: Vector2) -> void:
	var tip := STAT_ARROW_SIZE * 0.5
	var points := PackedVector2Array([center + Vector2(tip, 0), center + Vector2(1, -6),
		center + Vector2(1, -2.5), center + Vector2(-tip, -2.5), center + Vector2(-tip, 2.5),
		center + Vector2(1, 2.5), center + Vector2(1, 6)])
	draw_colored_polygon(points, HudStyle.GREEN)
	points.append(points[0])
	draw_polyline(points, Color("06140b"), 1.5, true)

## The mockup's large green upgrade arrow over the Wall picture; a bought last
## step removes it.
func _draw_upgrade_arrow() -> void:
	var tip := Vector2(112, 94)
	var points := PackedVector2Array([tip, tip + Vector2(15, 20), tip + Vector2(6, 20),
		tip + Vector2(6, 50), tip + Vector2(-6, 50), tip + Vector2(-6, 20), tip + Vector2(-15, 20)])
	draw_colored_polygon(points, HudStyle.GREEN)
	points.append(points[0])
	draw_polyline(points, Color("06140b"), 2.0, true)
