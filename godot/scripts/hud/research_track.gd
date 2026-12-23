extends Control

## The weapon track: Analyze, the research bar with its unlock markers, and the
## Research Center with its health ring.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const I18n := preload("res://scripts/i18n.gd")
const RoundButton := preload("res://scripts/hud/round_button.gd")
const Chip := preload("res://scripts/hud/chip.gd")
const Gauge := preload("res://scripts/hud/gauge.gd")
const IconView := preload("res://scripts/hud/icon_view.gd")

## The group's mockup position; children sit at mockup coordinates minus this.
const ORIGIN := Vector2(420, 8)
const TRACK := Rect2(476, 40, 470, 30)
## The part of the track the points fill; the Research Center covers the rest.
const SPAN := 440.0

var analyze_button := RoundButton.new()
var center_medal := RoundButton.new()
var bar := ProgressBar.new()
var price := Chip.new()
var percent := Chip.new()
## Unlock and wave-growth markers: {kind, points, grows, medal, lock}.
var markers: Array[Dictionary] = []

var _gauge := Gauge.new()
var _target := 0.0
var _cost := 0
## The points one Analyze banks.
var _gain := 0
var _points := 0.0
var _rate := 0.0
var _eta := -1.0
var _crystals := 0

func setup(catalogue: Dictionary) -> void:
	var research: Dictionary = catalogue.get("research", {})
	var buildings: Dictionary = catalogue.get("buildings", {})
	_target = maxf(float(research.get("target_points", 0)), 1.0)
	_cost = int((research.get("analyze_cost", {}) as Dictionary).get("crystals", 0))
	_gain = int(research.get("analyze_gain_points", 0))
	_build_gauge()
	for kind in ["FlameTower", "CrystalLance"]:
		var points := int((buildings.get(kind, {}) as Dictionary).get("unlock_points", 0))
		_add_marker(kind, points, false, HudStyle.kind_art(kind))
	_add_marker("Brute", int(research.get("wave_growth_points", 0)), true,
		HudStyle.icon("units", "Brute"))

	_add(analyze_button, "AnalyzeButton", Rect2(420, 20, 72, 72))
	analyze_button.diameter = 72.0
	analyze_button.art = HudHelpers.icon_for_kind("status", "ResearchRate")
	analyze_button.art_scale = 0.66
	analyze_button.make_tip = _make_analyze_tip

	price.name = "AnalyzeCost"
	price.icon = HudHelpers.icon_for_kind("resources", "crystals")
	price.text = str(_cost)
	price.min_width = 52.0
	price.position = Vector2(430, 86) - ORIGIN
	add_child(price)

	_add(center_medal, "ResearchCenterMedal", Rect2(898, 8, 96, 96))
	center_medal.passive = true
	center_medal.diameter = 96.0
	center_medal.art = HudStyle.kind_art("ResearchCenter")
	center_medal.art_scale = 0.74
	center_medal.family = HudStyle.Family.RC
	center_medal.ring_color = HudStyle.GREEN

	percent.name = "ResearchPercent"
	percent.tone = Chip.Tone.ACCENT
	percent.min_width = 56.0
	percent.font_size = 20
	percent.position = Vector2(918, 94) - ORIGIN
	add_child(percent)
	_retranslate()

func refresh(research: Dictionary, crystals: int, playing: bool, core_available: bool) -> void:
	_points = float(research.get("points", 0.0))
	_rate = float(research.get("rate_per_second", 0.0))
	_eta = float(research.get("eta_seconds", -1.0))
	_crystals = crystals
	bar.value = clampf(_points, 0.0, _target)
	# Floored, so a sub-total never reads as an early 100%.
	percent.text = "%d%%" % floori(clampf(_points / _target, 0.0, 1.0) * 100.0)
	var affordable := crystals >= _cost
	analyze_button.disabled = not (playing and core_available)
	# Still clickable when short: Rust refuses and the toast says what is missing.
	analyze_button.greyed = not affordable
	analyze_button.family = HudStyle.Family.TEAL if affordable else HudStyle.Family.OFF
	analyze_button.glow = RoundButton.Glow.CYAN if affordable else RoundButton.Glow.NONE
	price.tone = Chip.Tone.NORMAL if affordable else Chip.Tone.SHORT
	for marker in markers:
		var reached := _points >= float(marker["points"])
		var medal: RoundButton = marker["medal"]
		var grows: bool = marker["grows"]
		medal.family = HudStyle.Family.TEAL if reached \
				else HudStyle.Family.DANGER if grows else HudStyle.Family.OFF
		medal.glow = RoundButton.Glow.CYAN if reached else RoundButton.Glow.NONE
		medal.greyed = not reached and not grows
		if marker.has("lock"):
			(marker["lock"] as Control).visible = not reached

## `health_ratio` is below 0 when no Research Center is in view.
func refresh_core(health_ratio: float, under_attack: bool) -> void:
	center_medal.ring_ratio = maxf(health_ratio, 0.0)
	center_medal.ring_color = HudStyle.RED if under_attack else HudStyle.GREEN
	center_medal.family = HudStyle.Family.ALERT if under_attack else HudStyle.Family.RC
	center_medal.glow = RoundButton.Glow.EMBER if under_attack else RoundButton.Glow.NONE

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and not markers.is_empty():
		_retranslate()

func _retranslate() -> void:
	analyze_button.set_hover_name(tr("Analyze"))
	price.set_hover_name(tr("Crystals"))
	center_medal.set_hover_name(tr("Research Center"))
	percent.set_hover_name(tr("Research Progress"))
	_gauge.set_hover_name(tr("Research Progress"))
	for marker in markers:
		var named := tr("Wave growth") if marker["grows"] \
				else HudHelpers.local_name(marker["kind"])
		(marker["medal"] as RoundButton).set_hover_name(named)

func _add(control: Control, node_name: String, rect: Rect2) -> void:
	control.name = node_name
	control.position = rect.position - ORIGIN
	control.size = rect.size
	add_child(control)

func _build_gauge() -> void:
	_add(_gauge, "ResearchGauge", TRACK)
	_gauge.make_tip = _make_tip
	var track := Panel.new()
	track.name = "Track"
	track.size = TRACK.size
	track.mouse_filter = Control.MOUSE_FILTER_IGNORE
	track.add_theme_stylebox_override("panel", HudStyle.research_track_box())
	_gauge.add_child(track)
	bar.name = "ResearchBar"
	bar.size = Vector2(SPAN, TRACK.size.y)
	bar.max_value = _target
	bar.step = 0.0
	bar.show_percentage = false
	bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	bar.add_theme_stylebox_override("background", StyleBoxEmpty.new())
	bar.add_theme_stylebox_override("fill", HudStyle.research_fill_box())
	_gauge.add_child(bar)
	var ticks := Control.new()
	ticks.name = "Ticks"
	ticks.mouse_filter = Control.MOUSE_FILTER_IGNORE
	ticks.draw.connect(func() -> void:
		for i in range(1, 10):
			ticks.draw_rect(Rect2(SPAN * i * 0.1, 3, 1, TRACK.size.y - 6), Color("0a121a88")))
	_gauge.add_child(ticks)

## A marker sits where the fill reaches its point total.
func _add_marker(kind: String, points: int, grows: bool, art: Texture2D) -> void:
	if points <= 0:
		return
	var center_x := roundf(TRACK.position.x + SPAN * points / _target)
	var medal := RoundButton.new()
	_add(medal, kind + "Marker", Rect2(center_x - 29.0, 26, 58, 58))
	medal.passive = true
	medal.diameter = 58.0
	medal.frame = RoundButton.Frame.SOCKET
	medal.art = art
	medal.art_scale = 0.62
	var marker := {"kind": kind, "points": points, "grows": grows, "medal": medal}
	if grows:
		var warning := Control.new()
		warning.mouse_filter = Control.MOUSE_FILTER_IGNORE
		warning.draw.connect(func() -> void:
			warning.draw_colored_polygon(
				PackedVector2Array([Vector2(8, 0), Vector2(16, 14), Vector2(0, 14)]),
				Color("ff5a36")))
		_add(warning, "GrowthWarning", Rect2(center_x + 12.0, 62, 16, 14))
	else:
		var lock := IconView.new(HudHelpers.icon_for_kind("status", "Locked"))
		lock.mouse_filter = Control.MOUSE_FILTER_IGNORE
		_add(lock, kind + "Lock", Rect2(center_x + 8.0, 62, 22, 24))
		marker["lock"] = lock
	markers.append(marker)

## Analyze's popup: its name and the points it gives.
func _make_analyze_tip() -> Control:
	var column := VBoxContainer.new()
	var title := Gauge.line(18, Color("a9c3d5"))
	title.text = tr("Analyze")
	column.add_child(title)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 6)
	column.add_child(row)
	var flask := IconView.new(HudHelpers.icon_for_kind("status", "ResearchProgress"))
	flask.custom_minimum_size = Vector2(34, 34)
	row.add_child(flask)
	var gain := Gauge.line(30)
	gain.name = "Gain"
	gain.text = "+%d" % _gain
	row.add_child(gain)
	return column

## The hover popup: exact points, the rate and the time left.
func _make_tip() -> Control:
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 16)
	var flask := IconView.new(HudHelpers.icon_for_kind("status", "ResearchProgress"))
	flask.custom_minimum_size = Vector2(52, 60)
	row.add_child(flask)
	var column := VBoxContainer.new()
	column.add_theme_constant_override("separation", -2)
	row.add_child(column)
	var title := Gauge.line(18, Color("a9c3d5"))
	title.text = tr("Research Progress")
	column.add_child(title)
	var total := Gauge.line(30)
	total.name = "Points"
	total.text = "%s / %s" % [HudHelpers.format_int(floori(_points)),
		HudHelpers.format_int(int(_target))]
	column.add_child(total)
	var details := HBoxContainer.new()
	details.add_theme_constant_override("separation", 6)
	column.add_child(details)
	var rate := Gauge.line(22, Color("a8e6ff"))
	rate.name = "Rate"
	rate.text = I18n.t("+%s/s") % String.num(_rate, 1).pad_decimals(1)
	details.add_child(rate)
	if _eta >= 0.0:
		var glass := IconView.new(HudHelpers.icon_for_kind("status", "Time"))
		glass.custom_minimum_size = Vector2(34, 26)
		details.add_child(glass)
		var eta := Gauge.line(22, Color("a8e6ff"))
		eta.name = "Eta"
		eta.text = HudHelpers.clock(_eta)
		details.add_child(eta)
	return row
