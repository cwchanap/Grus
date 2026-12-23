extends Control

## The full-screen underground: the levels under the city, the room cards and
## the dig row. It shows the snapshots it is given and reports what the player
## asks for; commands stay with the controller. The top bar and the minimap are
## the HUD's and are drawn over it.

signal excavate_requested
## `level` is 1-based, `slot` 0-based.
signal room_requested(level: int, slot: int, kind: String)
## "" = disarmed.
signal room_armed(kind: String)
signal city_requested

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const PictureCard := preload("res://scripts/hud/picture_card.gd")
const LevelRow := preload("res://scripts/hud/underground_level_row.gd")
const Slot := preload("res://scripts/hud/underground_slot.gd")
const RoundButton := preload("res://scripts/hud/round_button.gd")
const Facts := preload("res://scripts/hud/underground_facts.gd")

## The dig row's height: with three levels above it, 720 is filled exactly.
const DIG_HEIGHT := 135.0

@onready var scroll: ScrollContainer = $Scroll
@onready var city_button: Button = $CityButton
@onready var dig_button: Button = $Scroll/Content/DigRow/DigButton
@onready var _backdrop: Control = $Backdrop
@onready var _content: Control = $Scroll/Content
@onready var _levels: Control = $Scroll/Content/Levels
@onready var _dig_row: Control = $Scroll/Content/DigRow
@onready var _climber: TextureRect = $Scroll/Content/Climber
@onready var _cards: Panel = $RoomCards
@onready var _hover: Control = $HoverCard

## Kind -> catalogue row.
var _rooms := {}
var _slot_count := 4
## Kind -> card.
var _room_cards := {}
var _rows: Array[LevelRow] = []
var _dig_medallion: RoundButton
var _armed := ""
var _snap := {}
var _economy := {}
var _playing := false
## Draw again even if the next snapshot is the same.
var _dirty := true
## Scroll to the dig row once the content has its new height.
var _to_bottom := false
var _hovered := ""

func _ready() -> void:
	_cards.add_theme_stylebox_override("panel", HudStyle.dock_box())
	city_button.art = HudStyle.kind_art("ResearchCenter")
	_climber.texture = HudStyle.kind_art("Worker")
	_dig_medallion = LevelRow.medallion(1, HudStyle.Family.OFF)
	_dig_row.add_child(_dig_medallion)
	var bar := scroll.get_v_scroll_bar()
	_style_scroll_bar(bar)
	bar.value_changed.connect(func(value: float) -> void: _backdrop.scrolled = value)
	bar.changed.connect(_scroll_to_dig_row)
	dig_button.pressed.connect(func() -> void: excavate_requested.emit())
	city_button.pressed.connect(func() -> void: city_requested.emit())
	_name_things()

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and is_node_ready():
		_name_things()
		if not _snap.is_empty():
			_render()
		if not _hovered.is_empty():
			_show_hover(_hovered)

## The catalogue's static room rows, once.
func setup(catalogue: Dictionary) -> void:
	var underground: Dictionary = catalogue.get("underground", {})
	_rooms = underground.get("rooms", {})
	_slot_count = int(underground.get("slots", 4))
	var kinds: Array = underground.get("room_kinds", [])
	for index in kinds.size():
		var kind := str(kinds[index])
		var card := PictureCard.new()
		card.name = "%sCard" % kind
		card.card_width = 70.0
		card.art_height = 98.0
		card.lift_selected = false
		card.family = HudStyle.family_for_kind(kind)
		card.art = HudStyle.kind_art(kind)
		@warning_ignore("integer_division")
		card.position = Vector2(9 + (index % 2) * 76, -6 + (index / 2) * 132)
		card.pressed.connect(func() -> void: arm("" if _armed == kind else kind))
		card.mouse_entered.connect(_show_hover.bind(kind))
		card.focus_entered.connect(_show_hover.bind(kind))
		card.mouse_exited.connect(_hide_hover.bind(kind))
		card.focus_exited.connect(_hide_hover.bind(kind))
		_cards.add_child(card)
		_room_cards[kind] = card
	_name_things()

## Call each frame while visible; it only redraws what changed.
func refresh(underground: Dictionary, economy: Dictionary, playing: bool) -> void:
	var stock := {}
	for resource: String in HudHelpers.CURRENCIES:
		stock[resource] = int(economy.get(resource, 0))
	if not _dirty and underground == _snap and stock == _economy and playing == _playing:
		return
	_snap = underground.duplicate(true)
	_economy = stock
	_playing = playing
	_render()

## Shows the view, at the bottom where the dig row is.
func open() -> void:
	visible = true
	_to_bottom = true
	_dirty = true

func close() -> void:
	disarm()
	_hovered = ""
	_hover.visible = false
	visible = false

## Picks the room the next slot click builds. A room that is still too shallow
## cannot be picked.
func arm(kind: String) -> void:
	if kind == _armed or (not kind.is_empty() and not _unlocked(kind)):
		return
	_armed = kind
	if not _snap.is_empty():
		_render()
	room_armed.emit(kind)

func disarm() -> void:
	arm("")

func armed_kind() -> String:
	return _armed

func room_card(kind: String) -> Button:
	return _room_cards.get(kind) as Button

## `level` is 1-based, `slot` 0-based; null if the level is not dug.
func slot_button(level: int, slot: int) -> Button:
	if level < 1 or level > _rows.size() or slot < 0 or slot >= _rows[level - 1].slots.size():
		return null
	return _rows[level - 1].slots[slot]

## The wheel scrolls the levels from anywhere on the screen.
func _gui_input(event: InputEvent) -> void:
	var steps := 0.0
	var button := event as InputEventMouseButton
	if button != null and button.pressed:
		if button.button_index == MOUSE_BUTTON_WHEEL_UP:
			steps = -1.0
		elif button.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			steps = 1.0
	elif event is InputEventPanGesture:
		steps = (event as InputEventPanGesture).delta.y
	if steps != 0.0:
		scroll.get_v_scroll_bar().value += steps * scroll.size.y / 8.0
		accept_event()

func _min_level(kind: String) -> int:
	return int(_rooms.get(kind, {}).get("min_level", 1))

func _unlocked(kind: String) -> bool:
	return _rooms.has(kind) and int(_snap.get("depth", 0)) >= _min_level(kind)

func _render() -> void:
	_dirty = false
	# A reseeded match can leave the armed room too deep again.
	if not _armed.is_empty() and not _unlocked(_armed):
		_armed = ""
		room_armed.emit("")
	var levels: Array = _snap.get("levels", [])
	_sync_rows(levels.size())
	for index in _rows.size():
		var level := index + 1
		var slots: Array = levels[index].get("slots", [])
		for i in mini(slots.size(), _rows[index].slots.size()):
			_show_slot(_rows[index].slots[i], level, slots[i])
	var target := int(_snap.get("target", 1))
	LevelRow.number(_dig_medallion, target)
	dig_button.show_dig(_snap, _economy, _playing)
	dig_button.set_hover_name(tr("Excavate L%d") % target)
	for kind: String in _room_cards:
		var card: PictureCard = _room_cards[kind]
		var locked := not _unlocked(kind)
		card.set_costs(_rooms[kind], _economy)
		card.state = PictureCard.State.LOCKED if locked else \
			PictureCard.State.SELECTED if kind == _armed else PictureCard.State.NORMAL
		card.badge_text = str(_min_level(kind))
		card.disabled = locked or not _playing
	_scroll_to_dig_row()

func _show_slot(button: Slot, level: int, slot: Dictionary) -> void:
	var kind := str(slot.get("kind", ""))
	var shallow := not _armed.is_empty() and level < _min_level(_armed)
	var eligible := kind.is_empty() and not _armed.is_empty() and not shallow and _playing
	button.show_slot(slot, eligible)
	button.disabled = not eligible
	if not kind.is_empty():
		button.set_hover_name(HudHelpers.local_name(kind))
	elif shallow:
		button.set_hover_name(
			tr("%s requires L%d") % [HudHelpers.local_name(_armed), _min_level(_armed)])
	else:
		button.set_hover_name(tr("Empty slot"))

## One row per excavated level. Rows are only added as digs finish, so a press
## on a slot is never lost; they shrink only when a match is reseeded.
func _sync_rows(count: int) -> void:
	var bar := scroll.get_v_scroll_bar()
	var dig_seen := bar.value + scroll.size.y > _dig_row.position.y + dig_button.position.y
	if count < _rows.size():
		for row in _rows:
			_levels.remove_child(row)
			row.queue_free()
		_rows.clear()
	for index in range(_rows.size(), count):
		var row := LevelRow.new(index + 1, _slot_count)
		for i in row.slots.size():
			row.slots[i].pressed.connect(_on_slot_pressed.bind(index + 1, i))
		_levels.add_child(row)
		_rows.append(row)
	var height := count * LevelRow.PITCH + DIG_HEIGHT
	if height != _content.custom_minimum_size.y:
		_content.custom_minimum_size.y = height
		_dig_row.position.y = count * LevelRow.PITCH
		_to_bottom = _to_bottom or dig_seen
	_climber.visible = count >= 2

func _scroll_to_dig_row() -> void:
	if not _to_bottom or _dirty:
		return
	var bar := scroll.get_v_scroll_bar()
	bar.value = bar.max_value
	# The bar learns a new height only after the container has sorted.
	if is_equal_approx(bar.max_value, _content.custom_minimum_size.y):
		_to_bottom = false

func _on_slot_pressed(level: int, slot: int) -> void:
	if not _armed.is_empty():
		room_requested.emit(level, slot, _armed)

func _name_things() -> void:
	city_button.set_hover_name(tr("City"))
	for kind: String in _room_cards:
		_room_cards[kind].set_hover_name(HudHelpers.local_name(kind), false)

func _show_hover(kind: String) -> void:
	var room: Dictionary = _rooms[kind]
	var output: Dictionary = room.get("output", {})
	var facts := [
		[HudStyle.icon("underground", "Excavate"), str(_min_level(kind))],
		[HudStyle.icon("status", "time"), str(int(room.get("seconds", 0)))],
	]
	if not output.is_empty():
		facts.append([Facts.output_icon(str(output.kind)), Facts.rate_text(output)])
	_hovered = kind
	_hover.show_room(HudHelpers.local_name(kind), HudStyle.icon("underground", kind), facts)
	var card: Control = _room_cards[kind]
	_hover.position = Vector2(_cards.position.x - _hover.size.x - 10.0,
		minf(_cards.position.y + card.position.y, size.y - _hover.size.y - 10.0))

func _hide_hover(kind: String) -> void:
	if _hovered == kind:
		_hovered = ""
		_hover.visible = false

func _style_scroll_bar(bar: VScrollBar) -> void:
	var track := StyleBoxFlat.new()
	track.bg_color = Color(0, 0, 0, 0.45)
	track.set_corner_radius_all(3)
	track.content_margin_left = 3
	track.content_margin_right = 3
	bar.add_theme_stylebox_override("scroll", track)
	var grabber := StyleBoxFlat.new()
	grabber.bg_color = Color("8ba2b5")
	grabber.set_corner_radius_all(3)
	for state in ["grabber", "grabber_highlight", "grabber_pressed"]:
		bar.add_theme_stylebox_override(state, grabber)
