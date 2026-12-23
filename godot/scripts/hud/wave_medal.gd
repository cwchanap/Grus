extends Control

## The next wave: its number, its strongest alien inside the countdown ring,
## the sides it comes from and who comes.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const RoundButton := preload("res://scripts/hud/round_button.gd")
const Chip := preload("res://scripts/hud/chip.gd")

## The group's mockup position; children sit at mockup coordinates minus this.
const ORIGIN := Vector2(1043, 2)
## Direction: mockup rect of its arrow and the turn that points it outward.
const ARROWS := {
	"North": [Rect2(1144, 2, 16, 14), 0.0],
	"East": [Rect2(1211, 67, 14, 16), PI * 0.5],
	"South": [Rect2(1144, 149, 16, 14), PI],
	"West": [Rect2(1078, 67, 14, 16), PI * 1.5],
}

var medal := RoundButton.new()
var time := Chip.new()
var arrows := {}
var roster: Array[RosterBox] = []

var _art_kind := "<unset>"
var _next_wave := 1

func _init() -> void:
	for direction in ARROWS:
		var arrow := Arrow.new()
		arrow.name = "%sArrow" % direction
		var rect: Rect2 = ARROWS[direction][0]
		arrow.position = rect.position - ORIGIN
		arrow.size = rect.size
		arrow.turn = ARROWS[direction][1]
		arrow.direction = direction
		add_child(arrow)
		arrows[direction] = arrow
	medal.name = "WaveMedal"
	medal.passive = true
	medal.diameter = 104.0
	medal.art_scale = 0.7
	medal.badge_left = true
	medal.position = Vector2(1100, 22) - ORIGIN
	add_child(medal)
	time.name = "WaveTime"
	time.chip_height = 28.0
	time.font_size = 23
	time.min_width = 60.0
	time.position = Vector2(1122, 120) - ORIGIN
	add_child(time)
	for i in 4:
		var box := RosterBox.new()
		box.name = "Roster%d" % i
		box.size = Vector2(52, 40)
		box.visible = false
		add_child(box)
		roster.append(box)
	_retranslate()

func refresh(wave: Dictionary) -> void:
	var remaining := maxf(float(wave.get("seconds_remaining", 0.0)), 0.0)
	var total := maxf(float(wave.get("timer_total_seconds", 0.0)), 1.0)
	var zones: Array = wave.get("incoming_zones", [])
	# The sim names the zones only in the last 30 seconds.
	var hot := not zones.is_empty()
	var accent := HudStyle.AMBER if hot else HudStyle.CYAN
	medal.ring_ratio = remaining / total
	medal.ring_color = accent
	medal.family = HudStyle.Family.HOT if hot else HudStyle.Family.WAVE
	medal.glow = RoundButton.Glow.EMBER if hot else RoundButton.Glow.NONE
	medal.badge_color = accent
	time.text = HudHelpers.clock(remaining)
	time.tone = Chip.Tone.AMBER if hot else Chip.Tone.NORMAL
	var next_wave := int(wave.get("next_wave", 1))
	medal.badge_text = str(next_wave)
	if next_wave != _next_wave:
		_next_wave = next_wave
		medal.set_hover_name(tr("Wave %d") % next_wave)
	var coming: Array = wave.get("next_roster", [])
	_show_roster(coming)
	# The roster is weakest first.
	var strongest := str(coming.back().get("kind", "")) if not coming.is_empty() else ""
	if strongest != _art_kind:
		_art_kind = strongest
		medal.art = HudStyle.kind_art(strongest) if strongest != "" \
				else HudHelpers.icon_for_kind("status", "WaveCountdown")
	var lit := zones.map(func(zone: Dictionary) -> String: return str(zone.get("name", "")))
	for direction in arrows:
		(arrows[direction] as Arrow).set_lit(lit.has(direction))

func _show_roster(coming: Array) -> void:
	var count := mini(coming.size(), roster.size())
	var left := 1100.0 - 10.0 - floorf(54.0 * (count - 1) / 2.0) + 34.0
	for i in roster.size():
		var box := roster[i]
		box.visible = i < count
		if i >= count:
			continue
		box.position = Vector2(left + i * 54.0, 166) - ORIGIN
		box.show_kind(str(coming[i].get("kind", "")), int(coming[i].get("count", 0)))

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED:
		_retranslate()

func _retranslate() -> void:
	medal.set_hover_name(tr("Wave %d") % _next_wave)
	time.set_hover_name(tr("Wave Countdown"))
	for direction in arrows:
		(arrows[direction] as Arrow).retranslate()
	for box in roster:
		box.retranslate()

class Arrow extends Control:
	var turn := 0.0
	var direction := ""
	var lit := false

	func _init() -> void:
		theme = HudStyle.tooltip_theme()
		mouse_filter = Control.MOUSE_FILTER_IGNORE

	func set_lit(value: bool) -> void:
		if value != lit:
			lit = value
			retranslate()
			queue_redraw()

	## Only a lit arrow names a side as incoming; an unlit one takes no mouse.
	func retranslate() -> void:
		tooltip_text = "%s: %s" % [tr("Incoming Zone"), tr(direction)] if lit else ""
		accessibility_name = tooltip_text
		mouse_filter = Control.MOUSE_FILTER_STOP if lit else Control.MOUSE_FILTER_IGNORE

	func _draw() -> void:
		draw_set_transform(size * 0.5, turn)
		var points := PackedVector2Array(
			[Vector2(0, -7), Vector2(8, 7), Vector2(0, 3.5), Vector2(-8, 7)])
		draw_colored_polygon(points, Color("ff8a1f") if lit else Color("3a4855"))
		points.append(points[0])
		draw_polyline(points, Color("0a1016"), 1.0, true)

## One kind of the next wave: its picture and how many.
class RosterBox extends Control:
	var kind := ""
	var count := 0
	var _art: Texture2D

	func _init() -> void:
		theme = HudStyle.tooltip_theme()
		texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS

	func show_kind(shown: String, shown_count: int) -> void:
		if shown == kind and shown_count == count:
			return
		if shown != kind:
			kind = shown
			_art = HudStyle.icon("units", shown)
			retranslate()
		count = shown_count
		queue_redraw()

	func retranslate() -> void:
		if kind != "":
			tooltip_text = HudHelpers.local_name(kind)
			accessibility_name = tooltip_text

	func _draw() -> void:
		var item := get_canvas_item()
		HudStyle.plate(item, Rect2(Vector2.ZERO, size), 8.0, Color("0b1118d9"), Color("4d6172"))
		HudStyle.draw_art(item, _art, Rect2(3, 1, 34, 36), false, 0.6)
		var shown := str(count)
		HudStyle.draw_text(item,
			Vector2(size.x - 4.0 - HudStyle.text_width(shown, 17) * 0.5, size.y - 10.0), shown, 17)
