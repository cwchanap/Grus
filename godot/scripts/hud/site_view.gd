extends Control

## A construction site beside its portrait: builder sockets, progress and the
## time left, or "0/4" beside the idle picture while it waits.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudLayout := preload("res://scripts/hud/hud_layout.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const RoundButton := preload("res://scripts/hud/round_button.gd")
const Chip := preload("res://scripts/hud/chip.gd")

var builders: Array[RoundButton] = []
var bar := ProgressBar.new()
var time := Chip.new()
var waiting := RoundButton.new()
var waiting_count := Label.new()

var _max := 4
var _worker_art: Texture2D

func setup(max_builders: int) -> void:
	_max = max_builders
	_worker_art = HudStyle.icon("units", "Worker")
	for i in _max:
		var socket := RoundButton.new()
		socket.name = "Builder%d" % i
		socket.passive = true
		socket.diameter = 46.0
		socket.frame = RoundButton.Frame.SOCKET
		_pin(socket, Rect2(444 + i * 50, 576, 46, 46))
		builders.append(socket)
	bar.name = "SiteBar"
	bar.max_value = 1.0
	bar.step = 0.0
	HudStyle.style_bar(bar, HudStyle.AMBER, false)
	_pin(bar, Rect2(446, 640, 196, 16))
	time.name = "SiteTime"
	time.chip_height = 34.0
	time.icon = HudHelpers.icon_for_kind("status", "Time")
	_pin(time, Rect2(446, 666, 0, 34))
	waiting.name = "SiteWaiting"
	waiting.passive = true
	waiting.diameter = 50.0
	waiting.art = HudHelpers.icon_for_kind("status", "IdleWorkers")
	waiting.family = HudStyle.Family.IDLE
	waiting.glow = RoundButton.Glow.EMBER
	_pin(waiting, Rect2(446, 664, 50, 50))
	waiting_count.name = "SiteWaitingCount"
	waiting_count.add_theme_font_override("font", HudStyle.FONT)
	waiting_count.add_theme_font_size_override("font_size", 30)
	waiting_count.add_theme_color_override("font_color", HudStyle.GOLD)
	# A Label ignores the mouse by default; this one has a hover name.
	waiting_count.mouse_filter = Control.MOUSE_FILTER_STOP
	waiting_count.theme = HudStyle.tooltip_theme()
	_pin(waiting_count, Rect2(508, 670, 60, 38))
	_retranslate()

func show_site(building: Dictionary) -> void:
	visible = true
	var assigned := int(building.get("builder_count", 0))
	var working := int(building.get("working_builder_count", 0))
	for i in builders.size():
		var socket := builders[i]
		var filled := i < assigned
		socket.art = _worker_art if filled else null
		socket.set_hover_name(tr("Worker") if filled else tr("Empty slot"))
		socket.family = HudStyle.Family.BROWN if filled else HudStyle.Family.EMPTY
		# Still walking there.
		socket.greyed = filled and i >= working
	bar.value = float(building.get("construction_progress", 0.0))
	var remaining := int(building.get("construction_remaining_seconds", -1))
	time.visible = assigned > 0 and remaining > 0
	if time.visible:
		time.text = HudHelpers.clock(remaining)
	waiting.visible = assigned == 0
	waiting_count.visible = assigned == 0
	waiting_count.text = "0/%d" % _max

func _pin(control: Control, rect: Rect2) -> void:
	add_child(control)
	HudLayout.pin(control, HudLayout.BOTTOM_LEFT, rect)

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and not builders.is_empty():
		_retranslate()

func _retranslate() -> void:
	bar.tooltip_text = tr("Construction progress")
	bar.accessibility_name = bar.tooltip_text
	time.set_hover_name(tr("Time left"))
	waiting.set_hover_name(tr("Waiting for workers"))
	waiting_count.tooltip_text = waiting.tooltip_text
	waiting_count.accessibility_name = waiting.tooltip_text
