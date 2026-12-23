extends Control

## A producer's queue beside its portrait: the head in a countdown ring, four
## sockets behind it, and what stops it when the population is full.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudLayout := preload("res://scripts/hud/hud_layout.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const RoundButton := preload("res://scripts/hud/round_button.gd")
const Chip := preload("res://scripts/hud/chip.gd")

const SOCKETS := 5
## RejectReason declaration order: the two that block a queue.
const POPULATION_FULL := 12
const NO_SPAWN_SPACE := 13
const BLOCKED_SENTENCES := {
	POPULATION_FULL: "population is full — build a Bunkhouse or Shelter",
	NO_SPAWN_SPACE: "there's no room to spawn there",
}

var sockets: Array[RoundButton] = []
var time := Chip.new()
var cross := Control.new()
var blocked_row := HBoxContainer.new()
var population := Chip.new()
var bunkhouse := Chip.new()
var shelter := Chip.new()

func setup(catalogue: Dictionary) -> void:
	for i in SOCKETS:
		var socket := RoundButton.new()
		socket.name = "Queue%d" % i
		socket.passive = true
		socket.diameter = 76.0 if i == 0 else 50.0
		socket.art_scale = 0.74
		var x := 458.0 if i == 0 else 542.0 + (i - 1) * 54.0
		_pin(socket, Rect2(x, 598.0 if i == 0 else 618.0, socket.diameter, socket.diameter))
		sockets.append(socket)
	sockets[0].ring_color = HudStyle.CYAN
	time.name = "QueueTime"
	time.min_width = 48.0
	_pin(time, Rect2(472, 662, 48, 24))
	cross.name = "QueueBlocked"
	cross.mouse_filter = Control.MOUSE_FILTER_IGNORE
	cross.draw.connect(func() -> void:
		# The dark edge keeps it apart from the red ring behind it.
		for stroke: Array in [[HudStyle.INK, 12.0], [Color("ff5a40"), 6.0]]:
			for line in [[Vector2(4, 4), Vector2(26, 26)], [Vector2(26, 4), Vector2(4, 26)]]:
				cross.draw_line(line[0], line[1], stroke[0], stroke[1], true))
	_pin(cross, Rect2(508, 588, 30, 30))

	blocked_row.name = "BlockedRow"
	blocked_row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	blocked_row.add_theme_constant_override("separation", 8)
	_pin(blocked_row, Rect2(458, 678, 300, 32))
	var underground: Dictionary = catalogue.get("underground", {})
	var rooms: Dictionary = underground.get("rooms", {})
	var houses: Dictionary = (catalogue.get("buildings", {}) as Dictionary).get("Bunkhouse", {})
	population.name = "PopulationFull"
	population.tone = Chip.Tone.REFUSED
	population.icon = HudHelpers.icon_for_kind("status", "Population")
	bunkhouse.name = "BunkhouseRoom"
	bunkhouse.icon = HudStyle.kind_art("Bunkhouse")
	bunkhouse.text = "+%d" % int(houses.get("population", 0))
	shelter.name = "ShelterRoom"
	shelter.icon = HudStyle.kind_art("Shelter")
	shelter.text = "+%d" % int((rooms.get("Shelter", {}) as Dictionary).get("population", 0))
	for chip: Chip in [population, bunkhouse, shelter]:
		chip.chip_height = 32.0
		blocked_row.add_child(chip)

func show_queue(building: Dictionary, economy: Dictionary) -> void:
	visible = true
	var queue: Array = building.get("training_queue", [])
	var blocked := int(building.get("blocked_reason", 0)) if not queue.is_empty() else 0
	var remaining := float(building.get("queue_remaining", 0.0))
	for i in SOCKETS:
		var socket := sockets[i]
		var kind := str(queue[i]) if i < queue.size() else ""
		socket.art = HudStyle.icon("units", kind) if kind != "" else null
		socket.frame = RoundButton.Frame.SOCKET if kind == "" else RoundButton.Frame.ROUND
		socket.family = HudStyle.Family.EMPTY if kind == "" \
				else HudStyle.Family.SLATE if i > 0 \
				else HudStyle.Family.DANGER if blocked != 0 else HudStyle.Family.TEAL
		var named := tr("Empty slot")
		if kind != "" and i > 0:
			named = tr("Queued %s") % HudHelpers.local_name(kind)
		elif kind != "" and blocked != 0:
			named = "%s\n%s" % [tr("Training %s — stalled") % HudHelpers.local_name(kind),
				tr(BLOCKED_SENTENCES.get(blocked, ""))]
		elif kind != "" and remaining < 0.0:
			named = tr("Training %s — stalled") % HudHelpers.local_name(kind)
		elif kind != "":
			named = tr("Training %s — %ds remaining") % [
				HudHelpers.local_name(kind), maxi(ceili(remaining), 0)]
		socket.set_hover_name(named)
	var head := sockets[0]
	head.ring_ratio = -1.0 if queue.is_empty() \
			else 1.0 if blocked != 0 else float(building.get("queue_progress", 0.0))
	head.ring_color = HudStyle.RED if blocked != 0 else HudStyle.CYAN
	head.greyed = blocked != 0
	sockets[SOCKETS - 1].badge_text = "+%d" % (queue.size() - SOCKETS) \
			if queue.size() > SOCKETS else ""
	time.visible = not queue.is_empty() and blocked == 0 and remaining >= 0.0
	if time.visible:
		time.text = HudHelpers.clock(remaining)
	cross.visible = blocked != 0
	blocked_row.visible = blocked == POPULATION_FULL
	if blocked_row.visible:
		population.text = "%d/%d" % [int(economy.get("population_used", 0)),
			int(economy.get("population_cap", 0))]

func _pin(control: Control, rect: Rect2) -> void:
	add_child(control)
	HudLayout.pin(control, HudLayout.BOTTOM_LEFT, rect)

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and not sockets.is_empty():
		_retranslate()

func _retranslate() -> void:
	time.set_hover_name(tr("Time left"))
	population.set_hover_name(tr("Population"))
	bunkhouse.set_hover_name(tr("Bunkhouse"))
	shelter.set_hover_name(tr("Shelter"))

func _ready() -> void:
	_retranslate()
